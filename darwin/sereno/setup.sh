# shellcheck shell=bash
#
# sereno-setup — script every remaining setup step (that has an API) for
# sereno, the read-only ops agent declared in darwin/sereno.nix. sereno
# investigates and proposes fixes as PRs, but never changes a live system;
# today Paseo Hub starts it when an alert fires.
# Packaged with writeShellApplication (set -euo pipefail, shellcheck at build).
# Run it as mattias (the admin), NOT as root and NOT as sereno.
#
# Secret handling: nothing here echoes a secret. Secrets travel via stdin or
# environment variables (never argv where avoidable). Agent-side commands run
# with `sudo -u sereno -H`, and on macOS any same-uid process can read
# another's environment (ps -E), so the ONLY secret ever handed to an
# agent-owned process is the single-purpose Hub enroll_key (daemons:enroll),
# once, for `hub connect`. admin_key / the dispatch key / the atni read-only
# token are used by mattias-side processes only and are never written to
# sereno's files.
#
# 1Password contract — three vaults:
#   vault sereno (the Mac's service account reads ONLY this; exactly what
#   darwin/sereno/*.tpl renders):
#     ssh-key     private_key      -> ~/.ssh/id_ed25519
#     github-bot  username, email  -> git identity (the commits' author)
#     claude      oauth_token      -> CLAUDE_CODE_OAUTH_TOKEN
#     kubeconfig  kubeconfig       -> ~/.kube/config
#   vault sereno-admin (script only; the service account has NO access):
#     hub                 admin_key (configuration:install + :validate; mattias only),
#                         enroll_key (daemons:enroll only; sereno sees it once)
#     hetzner             atni_readonly_token (atni (Hetzner VM) -> GitHub secret)
#     op-service-account  token (backup of /etc/op/token)
#   vault vega (the cluster's External Secrets store; the Mac's service account
#   has NO access — this script only writes to it, as mattias):
#     paseo-hub-api-key   Secure Note, notesPlain = the Hub dispatch key
#                         (runs:dispatch only) -> Secret paseo/paseo-hub-api-key
#
# GitHub: no token is stored anywhere. sereno gets 1-hour, single-repo
# tokens from Octo STS (sereno-github-token in darwin/sereno.nix), bounded by
# each repo's .github/chainguard/sereno.sts.yaml on its default branch. The
# bot account (github-bot/username) needs no repo access; `github` sets up
# the repos' rulesets, as mattias with his own gh login.

umask 077

VAULT=sereno
ADMIN_VAULT=sereno-admin
CLUSTER_VAULT=vega
HUB_KEY_ITEM=paseo-hub-api-key
AGENT=sereno
AGENT_HOME=/Users/sereno
AGENT_BIN=/etc/profiles/per-user/sereno/bin
AGENT_PATH="$AGENT_BIN:/run/current-system/sw/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
ADMIN_HOME=/Users/mattias
HUB=https://paseo.k8s.mattiasgees.be
PASEO=/Applications/Paseo.app/Contents/Resources/bin/paseo
GH_OWNER=MattiasGees
EXPECTED_FP='SHA256:mkLMyBqIppY4PsJhLnBLpwFDdHiD4ZeJp7ipkGQXE+E'
DEFAULT_SSH_KEY=/Users/mattias/.claude/projects/-Users-mattias-Documents-git-k8s-config/sdd-paseo/agent-key/id_ed25519
# mattias's admin context for vega (k3s API on the LAN, client cert).
ADMIN_CONTEXT=${SERENO_ADMIN_CONTEXT:-vega}
K8S_SERVER=https://192.168.1.85:6443
# The Tailscale operator's API proxy for vega (identity mode). Never the
# agent's endpoint; `verify` checks it can't hand the agent Secrets.
TS_API_PROXY=https://vega-k8s.orca-lionfish.ts.net
AM_URL=https://alertmanager.k8s.mattiasgees.be
TOKEN_FILE=/etc/op/token
FLEET_HOSTS=(vega polaris pi1 atni seedbox)
# sereno's repos (sereno-github-token and the gh wrapper carry the same list).
GH_REPOS=(k8s-config nixos-config ansible infrastructure)
# Repository role 5 = admin: Mattias, the only admin on personal repos.
ADMIN_BYPASS='{"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "always"}'
# What the agent's Octo STS token may do; nothing else.
STS_ISSUER=https://oidc-vega.s3.amazonaws.com
STS_SUBJECT=system:serviceaccount:sereno:sereno-github
STS_PERMISSIONS='{"contents": "write", "pull_requests": "write", "checks": "read", "statuses": "read"}'

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
say() { printf 'sereno-setup: %s\n' "$*"; }
skip() { printf 'sereno-setup: skip: %s\n' "$*"; }
die() {
  printf 'sereno-setup: ERROR: %s\n' "$*" >&2
  exit 1
}

# Absolute path of a command (sudo may not search our PATH).
bin() { command -v "$1" || die "$1 not found on PATH"; }

# clean STRING -> one printable line (≤200 chars) for echoing output produced
# by agent-side commands or bot-writable content: newlines become " | " and
# every other control character (ESC, CR, …) becomes "?", so it can't drive
# the terminal.
clean() {
  local s=$1
  s="${s//$'\n'/ | }"
  s="${s//[[:cntrl:]]/?}"
  printf '%s' "${s:0:200}"
}

# scrub — the same for a stream (keeps tabs/newlines, control chars -> "?").
scrub() { LC_ALL=C tr '\000-\010\013-\037\177' '?'; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# agent [-e VAR]... CMD [ARG]...
# Run CMD (an absolute path) as the agent with HOME=its home and a fixed PATH.
# -e preserves VAR, which the caller has set via a command prefix, e.g.
#   PASEO_HUB_API_KEY="$enroll_key" agent -e PASEO_HUB_API_KEY /path/to/paseo ...
# (env, not argv). The agent can read that environment while CMD runs, so
# only ever pass it the enroll_key — never admin_key or the dispatch key.
agent() {
  local keep=""
  while [ $# -gt 0 ]; do
    case $1 in
      -e) keep="${keep:+$keep,}$2"; shift 2 ;;
      *) break ;;
    esac
  done
  local opts=(-u "$AGENT" -H)
  if [ -n "$keep" ]; then
    opts=(--preserve-env="$keep" "${opts[@]}")
  fi
  (cd / && sudo "${opts[@]}" /usr/bin/env PATH="$AGENT_PATH" "$@")
}

require_not_root() {
  [ "$(id -u)" -ne 0 ] || die "run as your admin user (mattias), not root"
}

require_op() {
  command -v op >/dev/null 2>&1 ||
    die "1Password CLI 'op' not on PATH (Homebrew cask 1password-cli; enable Settings > Developer > Integrate with 1Password CLI)"
  if ! op whoami >/dev/null 2>&1; then
    # With the desktop-app integration this triggers the unlock prompt.
    op signin >/dev/null || true
    op whoami >/dev/null 2>&1 ||
      die "'op whoami' failed: unlock the 1Password app (Settings > Developer > Integrate with 1Password CLI) or run: eval \"\$(op signin)\""
  fi
}

# Item titles per vault (not secret), loaded once per vault by load_items.
declare -A OP_ITEMS=()
load_items() { # VAULT
  OP_ITEMS[$1]="$(op item list --vault "$1" --format json | jq -r '.[].title')" ||
    die "could not list items in vault $1"
}

item_exists() { # VAULT ITEM
  case $'\n'"${OP_ITEMS[$1]:-}"$'\n' in
    *$'\n'"$2"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

ensure_vault() { # VAULT
  if op vault get "$1" >/dev/null 2>&1; then
    skip "vault $1 exists"
  else
    op vault create "$1" >/dev/null || die "could not create vault $1"
    say "1Password: created vault $1"
  fi
}

# field_set VAULT ITEM FIELD -> success if FIELD exists on ITEM with a non-empty value.
field_set() {
  item_exists "$1" "$2" || return 1
  local out
  out="$(op item get "$2" --vault "$1" --format json --reveal |
    jq -r --arg f "$3" 'if any(.fields[]?; .label == $f and ((.value // "") != "")) then "yes" else "no" end')" ||
    die "could not read item $2 from vault $1"
  [ "$out" = yes ]
}

# op_put VAULT ITEM FIELD TYPE — make FIELD on ITEM hold $OP_VALUE, creating
# ITEM (a Secure Note) if needed. The caller sets OP_VALUE via a command prefix
# (OP_VALUE="" with OP_ALLOW_EMPTY=1 blanks the field); it is fed to op as a
# JSON item template on stdin, so multi-line values survive intact and nothing
# secret is on argv. Failures die explicitly (callers may run it in an `if`).
# FIELD=notesPlain (TYPE STRING) is the item's notes, as External Secrets
# reads Secure Notes (purpose NOTES).
op_put() {
  local vault=$1 item=$2 field=$3 type=$4
  if [ -z "${OP_VALUE:-}" ] && [ -z "${OP_ALLOW_EMPTY:-}" ]; then
    die "internal: empty value for $vault/$item/$field"
  fi
  if item_exists "$vault" "$item"; then
    op item get "$item" --vault "$vault" --format json --reveal |
      jq --arg f "$field" --arg t "$type" '
        if any(.fields[]?; .label == $f)
        then .fields |= map(if .label == $f then (.value = $ENV.OP_VALUE | .type = $t) else . end)
        else .fields += [{id: $f, label: $f, type: $t, value: $ENV.OP_VALUE}
                         + (if $f == "notesPlain" then {purpose: "NOTES"} else {} end)]
        end' |
      op item edit "$item" --vault "$vault" >/dev/null ||
      die "1Password: could not update $vault/$item/$field"
    say "1Password: updated $vault/$item/$field"
  else
    jq -n --arg title "$item" --arg f "$field" --arg t "$type" \
      '{title: $title, category: "SECURE_NOTE",
        fields: [{id: $f, label: $f, type: $t, value: $ENV.OP_VALUE}
                 + (if $f == "notesPlain" then {purpose: "NOTES"} else {} end)]}' |
      op item create - --vault "$vault" >/dev/null ||
      die "1Password: could not create $vault/$item"
    OP_ITEMS[$vault]="${OP_ITEMS[$vault]:+${OP_ITEMS[$vault]}$'\n'}$item"
    say "1Password: created $vault/$item with field $field"
  fi
}

# op_get VAULT/ITEM/FIELD -> the value on stdout (callers capture it; never printed).
op_get() {
  local v
  v="$(op read --no-newline "op://$1" 2>/dev/null)" ||
    die "1Password: op://$1 is missing or unreadable (run: sereno-setup init)"
  [ -n "$v" ] || die "1Password: op://$1 is empty (run: sereno-setup init)"
  printf '%s' "$v"
}

# prompt_field VAULT ITEM FIELD TYPE HINT — ask for a missing value (empty = skip).
# Input is hidden for CONCEALED fields and for notesPlain (only used for keys).
prompt_field() {
  local vault=$1 item=$2 field=$3 type=$4 hint=$5 val=""
  if field_set "$vault" "$item" "$field"; then
    skip "$vault/$item/$field already in 1Password"
    return 0
  fi
  # (`|| val=""`: EOF on stdin counts as "skip", not a set -e abort.)
  if [ "$type" = CONCEALED ] || [ "$field" = notesPlain ]; then
    read -rsp "$vault/$item/$field ($hint). Paste it, hidden; empty = skip for now: " val || val=""
    printf '\n' >&2
  else
    read -rp "$vault/$item/$field ($hint); empty = skip for now: " val || val=""
  fi
  if [ -z "$val" ]; then
    skip "$vault/$item/$field left empty for now"
    return 0
  fi
  OP_VALUE="$val" op_put "$vault" "$item" "$field" "$type"
}

# yes_no PROMPT -> success only on an explicit y/yes (EOF = no).
yes_no() {
  local ans=""
  read -rp "$1 [y/N] " ans || ans=""
  case $ans in
    [yY] | [yY][eE][sS]) return 0 ;;
    *) return 1 ;;
  esac
}

# fp_of_private FILE -> SHA256 fingerprint of its public half.
fp_of_private() {
  ssh-keygen -y -P '' -f "$1" >"$WORK/pub" 2>/dev/null || return 1
  ssh-keygen -l -f "$WORK/pub" | cut -d' ' -f2
}

# ---------------------------------------------------------------------------
# init
# ---------------------------------------------------------------------------
init_ssh_key() {
  local src=$1 key fp
  if field_set "$VAULT" ssh-key private_key; then
    skip "$VAULT/ssh-key/private_key already in 1Password"
  else
    [ -r "$src" ] || die "ssh-key: private key $src not readable (pass --ssh-key PATH)"
    key="$(cat "$src")"
    printf '%s\n' "$key" >"$WORK/key"
    fp="$(fp_of_private "$WORK/key")" || die "ssh-key: $src is not an unencrypted OpenSSH private key"
    [ "$fp" = "$EXPECTED_FP" ] || die "ssh-key: $src has fingerprint $fp, expected $EXPECTED_FP"
    say "ssh-key: $src matches $EXPECTED_FP"
    OP_VALUE="$key" op_put "$VAULT" ssh-key private_key CONCEALED
    key=""
  fi

  # Round-trip: what op-secrets will render must be the expected key.
  rm -f "$WORK/key" "$WORK/pub"
  op read "op://$VAULT/ssh-key/private_key" >"$WORK/key" ||
    die "ssh-key: could not read op://$VAULT/ssh-key/private_key back"
  fp="$(fp_of_private "$WORK/key")" ||
    die "ssh-key: the value in 1Password is not a valid private key — fix the item before rendering"
  [ "$fp" = "$EXPECTED_FP" ] ||
    die "ssh-key: 1Password holds fingerprint $fp, expected $EXPECTED_FP"
  rm -f "$WORK/key"
  say "ssh-key: round-trip from 1Password OK ($fp)"

  if [ -e "$src" ]; then
    if yes_no "Delete the scratch private key $src now (rm -P)?"; then
      /bin/rm -P "$src"
      say "removed $src"
    else
      skip "kept $src (delete it yourself once you're happy)"
    fi
  fi
}

# The Mac's service account reads ONLY $VAULT. Its token is backed up in
# $ADMIN_VAULT/op-service-account/token, so a lost /etc/op/token is restored
# from there instead of minting a second service account.
init_service_account() {
  local tok inst backed_up=1
  if sudo /bin/test -e "$TOKEN_FILE"; then
    skip "$TOKEN_FILE already present"
    return 0
  fi
  inst="$(bin install)"
  if item_exists "$ADMIN_VAULT" op-service-account; then
    # A backup item exists: never mint a second service account.
    field_set "$ADMIN_VAULT" op-service-account token ||
      die "$ADMIN_VAULT/op-service-account exists but its token field is empty — fix it (paste the sereno-mac token) or delete the item in 1Password, then re-run init"
    tok="$(op_get "$ADMIN_VAULT/op-service-account/token")"
    say "reusing the service-account token backed up in $ADMIN_VAULT/op-service-account (no new service account)"
  else
    tok="$(op service-account create sereno-mac --vault "$VAULT:read_items" --raw)" ||
      die "could not create service account sereno-mac"
    [ -n "$tok" ] || die "op service-account create returned no token"
    say "created service account sereno-mac (read_items on $VAULT only; no access to $ADMIN_VAULT)"
    # Back it up IMMEDIATELY. If that fails, still write /etc/op/token below so
    # the one-time token isn't lost, then stop loudly.
    if ! (OP_VALUE="$tok" op_put "$ADMIN_VAULT" op-service-account token CONCEALED); then
      backed_up=0
    fi
  fi
  if ! sudo /bin/test -d /etc/op; then
    sudo "$inst" -d -m 0700 -o root -g wheel /etc/op
    say "created /etc/op (root 0700)"
  fi
  printf '%s' "$tok" | sudo "$inst" -m 0600 -o root -g wheel /dev/stdin "$TOKEN_FILE"
  tok=""
  say "wrote $TOKEN_FILE (root 0600)"
  [ "$backed_up" = 1 ] ||
    die "backing the new token up to $ADMIN_VAULT/op-service-account/token FAILED; it exists only in $TOKEN_FILE — store it in 1Password by hand before anything else"
}

cmd_init() {
  local ssh_key=$DEFAULT_SSH_KEY
  while [ $# -gt 0 ]; do
    case $1 in
      --ssh-key)
        [ $# -ge 2 ] || die "--ssh-key needs a PATH"
        ssh_key=$2
        shift 2
        ;;
      *) die "init: unknown argument $1" ;;
    esac
  done
  require_op

  ensure_vault "$VAULT"
  ensure_vault "$ADMIN_VAULT"
  # The cluster's vault already exists (External Secrets reads it); never create it.
  op vault get "$CLUSTER_VAULT" >/dev/null 2>&1 ||
    die "1Password vault $CLUSTER_VAULT not found or not accessible (the cluster's External Secrets vault; this script doesn't create it)"
  load_items "$VAULT"
  load_items "$ADMIN_VAULT"
  load_items "$CLUSTER_VAULT"

  # Rendered onto the Mac (vault the service account reads).
  init_ssh_key "$ssh_key"
  prompt_field "$VAULT" github-bot username STRING "the bot's GitHub login"
  prompt_field "$VAULT" github-bot email STRING "the bot's commit email (its GitHub noreply address is fine)"
  prompt_field "$VAULT" claude oauth_token CONCEALED "\`claude setup-token\` output (run it as any user, paste the token)"
  if field_set "$VAULT" kubeconfig kubeconfig; then
    skip "$VAULT/kubeconfig/kubeconfig already in 1Password"
  else
    say "$VAULT/kubeconfig/kubeconfig missing: run 'sereno-setup kubeconfig' (builds it from the cluster's Secret sereno/sereno-sa-token)"
  fi

  # Script-only (admin vault; never rendered, the service account can't read it).
  prompt_field "$ADMIN_VAULT" hetzner atni_readonly_token CONCEALED "atni (Hetzner VM): Hetzner Cloud console > atni project > Security > API tokens, Read-only"
  prompt_field "$ADMIN_VAULT" hub admin_key CONCEALED "Hub > Settings > API keys: a key with ONLY configuration:install + configuration:validate ticked (mattias-side deploy/listing only)"
  prompt_field "$ADMIN_VAULT" hub enroll_key CONCEALED "Hub > Settings > API keys: a key with ONLY daemons:enroll ticked (handed to the agent once by hub-connect; revoke it afterwards)"

  # The cluster's vault (External Secrets; the Mac's service account can't read it).
  prompt_field "$CLUSTER_VAULT" "$HUB_KEY_ITEM" notesPlain STRING "Hub > Settings > API keys: a key with ONLY runs:dispatch ticked. External Secrets syncs this into the cluster as Secret paseo/paseo-hub-api-key"

  init_service_account
  say "next: make switch NIXNAME=macbook-m1   # renders the agent's secrets from 1Password"
}

# ---------------------------------------------------------------------------
# github — as mattias, with his own gh login. The agent's access is Octo STS
# (no collaborator, no token); this sets up the repo side around it.
# ---------------------------------------------------------------------------
# default_branch REPO -> its default branch, from the API.
default_branch() {
  local b
  b="$(gh api "repos/$GH_OWNER/$1" --jq .default_branch)" && [ -n "$b" ] ||
    die "could not read the default branch of $GH_OWNER/$1"
  printf '%s' "$b"
}

# protect_ruleset BRANCH -> the protect-BRANCH ruleset we want: changes only
# through a PR approved by someone other than its author and its last pusher
# (so a bot can't merge its own PRs), no deletion, no force-push. Admins
# (Mattias) bypass it.
protect_ruleset() {
  jq -n --arg b "$1" --argjson bypass "$ADMIN_BYPASS" '{
      name: "protect-\($b)",
      target: "branch",
      enforcement: "active",
      conditions: {ref_name: {include: ["refs/heads/\($b)"], exclude: []}},
      rules: [
        {type: "deletion"},
        {type: "non_fast_forward"},
        {type: "pull_request", parameters: {
          required_approving_review_count: 1,
          dismiss_stale_reviews_on_push: true,
          require_code_owner_review: false,
          require_last_push_approval: true,
          required_review_thread_resolution: false}}
      ],
      bypass_actors: [$bypass]
    }'
}

# jq: the parts of a ruleset protect_ruleset sets, normalised for comparing
# (GitHub adds parameters of its own to the pull_request rule).
RULESET_VIEW='{
    target, enforcement,
    include: (.conditions.ref_name.include // [] | sort),
    exclude: (.conditions.ref_name.exclude // [] | sort),
    rules: ([.rules[]? | {type} + (if .type == "pull_request" then {parameters: (.parameters // {} | {
        required_approving_review_count, dismiss_stale_reviews_on_push, require_code_owner_review,
        require_last_push_approval, required_review_thread_resolution})} else {} end)] | sort_by(.type)),
    bypass_actors: ([.bypass_actors[]? | {actor_id, actor_type, bypass_mode}] | sort_by(.actor_type, .actor_id))
  }'

# ruleset_id REPO NAME -> the id of the repo's own ruleset called NAME, if any.
ruleset_id() {
  local list
  list="$(gh api "repos/$GH_OWNER/$1/rulesets" --paginate)" ||
    die "could not list rulesets on $GH_OWNER/$1"
  jq -r --arg n "$2" '.[] | select(.name == $n and .source_type == "Repository") | .id' <<<"$list" | head -n 1
}

# ensure_protect REPO BRANCH — create protect-BRANCH, or check the existing
# one. One that differs is shown and left alone: this never overwrites it.
ensure_protect() {
  local repo=$1 branch=$2 name="protect-$2" id want have
  want="$(protect_ruleset "$branch")"
  id="$(ruleset_id "$repo" "$name")" || exit 1
  if [ -z "$id" ]; then
    printf '%s' "$want" | gh api -X POST "repos/$GH_OWNER/$repo/rulesets" --input - --silent ||
      die "creating ruleset $name on $GH_OWNER/$repo failed"
    say "created ruleset $name on $GH_OWNER/$repo (refs/heads/$branch: PR approved by someone other than its author and last pusher; no deletion, no force-push; admins bypass)"
    return 0
  fi
  have="$(gh api "repos/$GH_OWNER/$repo/rulesets/$id")" ||
    die "could not read ruleset $name (id $id) on $GH_OWNER/$repo"
  if [ "$(jq -S "$RULESET_VIEW" <<<"$have")" = "$(jq -S "$RULESET_VIEW" <<<"$want")" ]; then
    skip "ruleset $name on $GH_OWNER/$repo is as expected (id $id)"
    return 0
  fi
  say "ruleset $name on $GH_OWNER/$repo (id $id) differs from the expected one:"
  diff -u --label "current (GitHub)" --label expected \
    <(jq -S "$RULESET_VIEW" <<<"$have") <(jq -S "$RULESET_VIEW" <<<"$want") | scrub || true
  die "left $name on $GH_OWNER/$repo unchanged; fix it under Settings > Rules > Rulesets (or delete it to have it recreated), then re-run"
}

# missing_bypass REPO BRANCH -> "ID<TAB>NAME" for each active branch ruleset
# whose conditions name BRANCH (refs/heads/BRANCH or ~DEFAULT_BRANCH, taken
# literally) and that lacks the admin bypass.
missing_bypass() {
  local repo=$1 branch=$2 list id rs
  list="$(gh api "repos/$GH_OWNER/$repo/rulesets" --paginate)" ||
    die "could not list rulesets on $GH_OWNER/$repo"
  for id in $(jq -r '.[] | select(.source_type == "Repository") | .id' <<<"$list"); do
    rs="$(gh api "repos/$GH_OWNER/$repo/rulesets/$id")" ||
      die "could not read ruleset $id on $GH_OWNER/$repo"
    jq -r --arg b "$branch" --argjson bypass "$ADMIN_BYPASS" '
        select(.target == "branch" and .enforcement == "active"
          and any(.conditions.ref_name.include[]?; . == "refs/heads/\($b)" or . == "~DEFAULT_BRANCH")
          and (any(.bypass_actors[]?; {actor_id, actor_type, bypass_mode} == $bypass) | not))
        | "\(.id)\t\(.name)"' <<<"$rs"
  done
}

# add_bypass REPO ID — PUT the ruleset back with its own name, target,
# enforcement, conditions and rules, and the admin bypass added to its bypass
# actors (replacing any other bypass mode for that role). Then re-read it to
# confirm only the bypass changed.
add_bypass() {
  local repo=$1 id=$2 before after keep='{name, target, enforcement, conditions, rules}'
  before="$(gh api "repos/$GH_OWNER/$repo/rulesets/$id")" ||
    die "could not read ruleset $id on $GH_OWNER/$repo"
  jq --argjson bypass "$ADMIN_BYPASS" '{name, target, enforcement, conditions, rules,
      bypass_actors: ([.bypass_actors[]?
        | select((.actor_type == $bypass.actor_type and .actor_id == $bypass.actor_id) | not)
        | {actor_id, actor_type, bypass_mode}] + [$bypass])}' <<<"$before" |
    gh api -X PUT "repos/$GH_OWNER/$repo/rulesets/$id" --input - --silent ||
    die "updating ruleset $id on $GH_OWNER/$repo failed"
  after="$(gh api "repos/$GH_OWNER/$repo/rulesets/$id")" ||
    die "could not re-read ruleset $id on $GH_OWNER/$repo"
  [ "$(jq -S "$keep" <<<"$before")" = "$(jq -S "$keep" <<<"$after")" ] ||
    die "ruleset $id on $GH_OWNER/$repo changed more than its bypass list — check it under Settings > Rules > Rulesets"
}

cmd_github() {
  [ $# -eq 0 ] || die "github: unknown argument $1"
  require_op
  load_items "$VAULT"
  local r branch id name bot logins missing pending=() found=() line
  local -A branches=()

  # 1. protect-<default branch> on every repo.
  for r in "${GH_REPOS[@]}"; do
    branch="$(default_branch "$r")" || exit 1
    branches[$r]=$branch
    ensure_protect "$r" "$branch"
  done

  # 2. Mattias bypasses every ruleset on the default branches (e.g. the
  # required status checks), so he can still push or merge without waiting.
  for r in "${GH_REPOS[@]}"; do
    missing="$(missing_bypass "$r" "${branches[$r]}")" || exit 1
    while IFS=$'\t' read -r id name; do
      [ -n "$id" ] || continue
      pending+=("$r $id $name")
    done <<<"$missing"
  done
  if [ "${#pending[@]}" -eq 0 ]; then
    skip "every active ruleset on the default branches already lets admins bypass it"
  else
    say "these active rulesets on the default branches have no admin bypass:"
    for line in "${pending[@]}"; do
      read -r r id name <<<"$line"
      printf '    %s: %s (id %s) on %s\n' "$GH_OWNER/$r" "$(clean "$name")" "$id" "${branches[$r]}"
    done
    if yes_no "Add the admin bypass (repository admin role, always) to them, changing nothing else?"; then
      for line in "${pending[@]}"; do
        read -r r id name <<<"$line"
        add_bypass "$r" "$id"
        say "added the admin bypass to $(clean "$name") (id $id) on $GH_OWNER/$r"
      done
    else
      skip "left those rulesets unchanged"
    fi
  fi

  # 3. The bot account needs no repo access any more.
  bot="$(op read --no-newline "op://$VAULT/github-bot/username" 2>/dev/null || true)"
  if [ -z "$bot" ]; then
    skip "no $VAULT/github-bot/username in 1Password; not checking collaborators"
  elif ! [[ $bot =~ ^[A-Za-z0-9-]+$ ]]; then
    die "$VAULT/github-bot/username is not a GitHub login"
  else
    for r in "${GH_REPOS[@]}"; do
      logins="$(gh api "repos/$GH_OWNER/$r/collaborators" --paginate --jq '.[].login')" ||
        die "could not list collaborators on $GH_OWNER/$r"
      if grep -Fxqi -- "$bot" <<<"$logins"; then found+=("$r"); fi
    done
    if [ "${#found[@]}" -eq 0 ]; then
      skip "$bot is not a collaborator on any of ${GH_REPOS[*]}"
    else
      say "$bot is a collaborator on: ${found[*]}. With Octo STS it doesn't need access (its commits only carry its name)."
      if yes_no "Remove $bot from ${found[*]}?"; then
        for r in "${found[@]}"; do
          gh api -X DELETE "repos/$GH_OWNER/$r/collaborators/$bot" --silent ||
            die "removing $bot from $GH_OWNER/$r failed"
          say "removed $bot from $GH_OWNER/$r"
        done
      else
        skip "left $bot's access as is"
      fi
    fi
    say "if you created a personal access token for $bot, delete it: log in as the bot -> Settings -> Developer settings"
  fi
  if field_set "$VAULT" github-bot token; then
    say "1Password $VAULT/github-bot still has a token field; nothing uses it any more, delete it"
  fi

  # 4. Octo STS itself.
  say "install the Octo STS GitHub App on ${GH_REPOS[*]} only (not \"All repositories\"):"
  say "    https://github.com/apps/octo-sts/installations/new"
  say "it issues tokens only once each repo's .github/chainguard/sereno.sts.yaml is on its default branch"
  say "(merge those PRs); test it with 'sereno-setup verify' once sereno's kubeconfig exists"
}

# ---------------------------------------------------------------------------
# secrets
# ---------------------------------------------------------------------------
# (a) atni (Hetzner VM) read-only token -> GitHub Actions secret, via stdin.
# (b) The Hub dispatch key reaches the cluster through External Secrets (vault
#     $CLUSTER_VAULT, item $HUB_KEY_ITEM); nothing to copy, so just force a
#     re-sync as mattias and report the result. Only status is read, never
#     the Secret.
cmd_secrets() {
  require_op
  local v es before after cond ready detail
  v="$(op_get "$ADMIN_VAULT/hetzner/atni_readonly_token")"
  printf '%s' "$v" | gh secret set HCLOUD_TOKEN_ATNI_READONLY -R "$GH_OWNER/infrastructure"
  v=""
  say "GitHub: set HCLOUD_TOKEN_ATNI_READONLY on $GH_OWNER/infrastructure (always re-set: Actions secrets can't be read back to compare)"

  es="$(kubectl --context "$ADMIN_CONTEXT" -n paseo get externalsecret "$HUB_KEY_ITEM" \
    --ignore-not-found -o name 2>/dev/null)" ||
    die "could not query ExternalSecret paseo/$HUB_KEY_ITEM via context $ADMIN_CONTEXT (cluster unreachable, or External Secrets not installed yet?)"
  if [ -z "$es" ]; then
    skip "no ExternalSecret paseo/$HUB_KEY_ITEM on $ADMIN_CONTEXT yet (merge the k8s-config paseo PR, then 'sereno-setup reconcile')"
    return 0
  fi
  before="$(kubectl --context "$ADMIN_CONTEXT" -n paseo get externalsecret "$HUB_KEY_ITEM" \
    -o jsonpath='{.status.refreshTime}' 2>/dev/null || true)"
  kubectl --context "$ADMIN_CONTEXT" -n paseo annotate externalsecret "$HUB_KEY_ITEM" force-sync="$(date +%s)" --overwrite >/dev/null ||
    die "could not annotate ExternalSecret paseo/$HUB_KEY_ITEM via context $ADMIN_CONTEXT"
  say "forced a refresh of ExternalSecret paseo/$HUB_KEY_ITEM; waiting up to 30s"
  after=$before
  for _ in $(seq 15); do
    sleep 2
    after="$(kubectl --context "$ADMIN_CONTEXT" -n paseo get externalsecret "$HUB_KEY_ITEM" \
      -o jsonpath='{.status.refreshTime}' 2>/dev/null || true)"
    if [ -n "$after" ] && [ "$after" != "$before" ]; then break; fi
  done
  [ "$after" != "$before" ] ||
    say "WARNING: no new sync recorded within 30s; the Ready condition below may predate the refresh"
  # The ExternalSecret object holds a 1Password reference and status, no value.
  cond="$(kubectl --context "$ADMIN_CONTEXT" -n paseo get externalsecret "$HUB_KEY_ITEM" -o json 2>/dev/null |
    jq -c '[.status.conditions[]? | select(.type == "Ready")][0] // {}' 2>/dev/null || true)"
  [ -n "$cond" ] || cond='{}'
  ready="$(clean "$(jq -r '.status // "unknown"' <<<"$cond")")"
  detail="$(clean "$(jq -r '"\(.reason // "?"): \(.message // "")"' <<<"$cond")")"
  if [ "$ready" = True ]; then
    say "ExternalSecret paseo/$HUB_KEY_ITEM Ready=True ($detail)"
  else
    die "ExternalSecret paseo/$HUB_KEY_ITEM Ready=$ready ($detail) — is $CLUSTER_VAULT/$HUB_KEY_ITEM (notesPlain) set? (sereno-setup init)"
  fi
}

# ---------------------------------------------------------------------------
# reconcile
# ---------------------------------------------------------------------------
cmd_reconcile() {
  flux --context "$ADMIN_CONTEXT" reconcile kustomization flux-system --with-source
  flux --context "$ADMIN_CONTEXT" reconcile kustomization paseo
  flux --context "$ADMIN_CONTEXT" reconcile kustomization sereno
  flux --context "$ADMIN_CONTEXT" reconcile kustomization prometheus-csp --with-source
  flux --context "$ADMIN_CONTEXT" reconcile helmrelease prometheus -n monitoring
  kubectl --context "$ADMIN_CONTEXT" -n paseo get pods
}

# ---------------------------------------------------------------------------
# kubeconfig
# ---------------------------------------------------------------------------
# sereno talks to vega's k3s API directly on the LAN ($K8S_SERVER) with its
# own read-only ServiceAccount token (sereno/sereno). NEVER point it at the
# Tailscale operator's API proxy (vega-k8s): that proxy runs in identity mode
# and would authenticate sereno as this device's tailnet identity, not as its
# own ServiceAccount.
cmd_kubeconfig() {
  require_op
  load_items "$VAULT"
  local token ca cfg cur want got admin_server
  # The CA comes from the admin context, so it must be for the same endpoint.
  admin_server="$(kubectl config view --minify --context "$ADMIN_CONTEXT" \
    -o jsonpath='{.clusters[0].cluster.server}')" ||
    die "no kube context $ADMIN_CONTEXT (set SERENO_ADMIN_CONTEXT)"
  [ "$admin_server" = "$K8S_SERVER" ] ||
    die "context $ADMIN_CONTEXT points at $admin_server, expected $K8S_SERVER (the k3s API on vega's LAN address)"
  token="$(kubectl --context "$ADMIN_CONTEXT" -n sereno get secret sereno-sa-token \
    -o jsonpath='{.data.token}' | base64 -d)" ||
    die "could not read Secret sereno/sereno-sa-token via context $ADMIN_CONTEXT"
  [ -n "$token" ] || die "Secret sereno/sereno-sa-token has no token yet"
  ca="$(kubectl config view --raw --minify --flatten --context "$ADMIN_CONTEXT" \
    -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
  if [ -z "$ca" ]; then
    ca="$(kubectl --context "$ADMIN_CONTEXT" -n sereno get secret sereno-sa-token \
      -o jsonpath='{.data.ca\.crt}')"
  fi
  [ -n "$ca" ] || die "could not determine the cluster CA for context $ADMIN_CONTEXT"

  cfg="$(printf '%s\n' \
    'apiVersion: v1' \
    'kind: Config' \
    'clusters:' \
    '- name: vega' \
    '  cluster:' \
    "    server: $K8S_SERVER" \
    "    certificate-authority-data: $ca" \
    'contexts:' \
    '- name: vega' \
    '  context:' \
    '    cluster: vega' \
    "    user: $AGENT" \
    'current-context: vega' \
    'users:' \
    "- name: $AGENT" \
    '  user:' \
    "    token: $token")"
  token=""

  cur=""
  if field_set "$VAULT" kubeconfig kubeconfig; then
    cur="$(op_get "$VAULT/kubeconfig/kubeconfig")"
  fi
  if [ "$cur" = "$cfg" ]; then
    skip "1Password $VAULT/kubeconfig/kubeconfig is already current"
  else
    OP_VALUE="$cfg" op_put "$VAULT" kubeconfig kubeconfig CONCEALED
    # Round-trip: what op-secrets will render must be byte-for-byte what we built.
    want="$(printf '%s' "$cfg" | sha256sum | cut -d' ' -f1)"
    got="$(op read --no-newline "op://$VAULT/kubeconfig/kubeconfig" | sha256sum | cut -d' ' -f1)" ||
      die "kubeconfig: could not read op://$VAULT/kubeconfig/kubeconfig back"
    [ "$want" = "$got" ] ||
      die "kubeconfig: 1Password round-trip MISMATCH (sha256 built $want, stored $got) — fix the item before rendering"
    say "kubeconfig: round-trip from 1Password OK (sha256 $want)"
    say "next: make switch NIXNAME=macbook-m1   # renders it to $AGENT_HOME/.kube/config"
  fi
  cfg=""
  cur=""
}

# ---------------------------------------------------------------------------
# hub-connect
# ---------------------------------------------------------------------------
# hub_state FIELD — read the agent daemon's Hub status AS THE AGENT, no key.
# Agent-produced, so cleaned before anyone prints it.
hub_state() {
  local v
  v="$(agent "$PASEO" hub status --json --home "$AGENT_HOME/.paseo" 2>/dev/null |
    jq -r "(if type == \"array\" then .[0] else . end) | .$1 // empty" 2>/dev/null || true)"
  clean "$v"
}

cmd_hub_connect() {
  require_op
  load_items "$ADMIN_VAULT"
  local enroll_key admin_key state daemon_id slug
  state="$(hub_state state)"
  case $state in
    connected | connecting | reconnecting)
      skip "agent daemon already enrolled with the Hub (state: $state)"
      ;;
    *)
      # The agent-owned process can read its own environment, so it gets the
      # single-purpose daemons:enroll key and nothing else.
      enroll_key="$(op_get "$ADMIN_VAULT/hub/enroll_key")"
      PASEO_HUB_API_KEY="$enroll_key" agent -e PASEO_HUB_API_KEY \
        "$PASEO" hub connect "$HUB" --permission hub.execute --home "$AGENT_HOME/.paseo"
      enroll_key=""
      say "enrolled the agent daemon with $HUB (permission hub.execute)"
      say "REMINDER: revoke the enroll key now — Hub > Settings > API keys (it was exposed to the agent's process)"
      if yes_no "Blank $ADMIN_VAULT/hub/enroll_key in 1Password now?"; then
        OP_VALUE="" OP_ALLOW_EMPTY=1 op_put "$ADMIN_VAULT" hub enroll_key CONCEALED
      else
        skip "left $ADMIN_VAULT/hub/enroll_key as is"
      fi
      ;;
  esac

  # Daemon listing runs as mattias with the admin key (never in an agent process).
  daemon_id="$(hub_state daemonId)"
  if [ -z "$daemon_id" ]; then
    say "WARNING: 'paseo hub status' reports no daemonId yet; re-run hub-connect in a moment for the slug"
  else
    admin_key="$(op_get "$ADMIN_VAULT/hub/admin_key")"
    slug="$(printf 'Authorization: Bearer %s\n' "$admin_key" |
      curl -fsS -H @- "$HUB/api/v1/configuration-resources" |
      jq -r --arg id "$daemon_id" '.daemons[]? | select(.id == $id) | .slug')" ||
      die "could not list Hub configuration resources"
    admin_key=""
    if [ -n "$slug" ]; then
      say "Hub daemon slug for the agent: $slug (id $daemon_id)"
    else
      say "WARNING: daemon $daemon_id not found in the Hub's configuration resources"
    fi
  fi
  say "Pair your phone: sudo -iu sereno /Applications/Paseo.app/Contents/Resources/bin/paseo pair"
}

# ---------------------------------------------------------------------------
# deploy-trigger — entirely as mattias, from a fresh clone of origin/main
# (never the agent's checkout: the agent controls its working tree and refs).
# ---------------------------------------------------------------------------
cmd_deploy_trigger() {
  local assume_yes=""
  while [ $# -gt 0 ]; do
    case $1 in
      --yes) assume_yes=1; shift ;;
      *) die "deploy-trigger: unknown argument $1" ;;
    esac
  done
  require_op
  local src="$WORK/k8s-config" sha admin_key
  gh repo clone "$GH_OWNER/k8s-config" "$src" -- --depth 1 --branch main --quiet ||
    die "could not clone $GH_OWNER/k8s-config@main with your gh auth"
  sha="$(git -C "$src" rev-parse HEAD)"
  say "cloned $GH_OWNER/k8s-config@main ($sha) into a private temp dir"
  [ -d "$src/.paseo/triggers" ] ||
    die "$GH_OWNER/k8s-config@main has no .paseo/triggers/ yet — merge the k8s-config trigger PR first"

  # The bot can push to k8s-config main (GitHub Free, accepted risk), so show
  # exactly what would be deployed — cleaned, it's bot-writable text.
  say "commit: $(clean "$(git -C "$src" log -1 --format='%h %an %ad %s')")"
  say "trigger files:"
  git -C "$src" ls-files -- .paseo/triggers | scrub | sed 's/^/    /'

  admin_key="$(op_get "$ADMIN_VAULT/hub/admin_key")"
  (cd "$src" && PASEO_HUB_API_KEY="$admin_key" "$PASEO" hub deploy --hub "$HUB" --dry-run) 2>&1 | scrub
  say "dry-run OK"
  if [ -z "$assume_yes" ] && ! yes_no "Deploy this to Hub?"; then
    admin_key=""
    skip "not deployed (answer was not y)"
    return 0
  fi
  (cd "$src" && PASEO_HUB_API_KEY="$admin_key" "$PASEO" hub deploy --hub "$HUB") 2>&1 | scrub
  admin_key=""
  say "deployed $GH_OWNER/k8s-config@$sha (.paseo/triggers) to $HUB"
}

# ---------------------------------------------------------------------------
# verify
# ---------------------------------------------------------------------------
VERIFY_ROWS=()
VERIFY_FAILS=0
record() { # PASS|FAIL|SKIP DESCRIPTION (SKIP doesn't count as a failure)
  VERIFY_ROWS+=("$(printf '%-4s  %s' "$1" "$2")")
  if [ "$1" = FAIL ]; then
    VERIFY_FAILS=$((VERIFY_FAILS + 1))
  fi
}

# can_i_row WANT LABEL CMD... — PASS if CMD (a `kubectl auth can-i`) answers
# WANT. The answer may come from the agent's side, so it's cleaned.
can_i_row() {
  local want=$1 label=$2 out
  shift 2
  out="$("$@" 2>/dev/null </dev/null || true)"
  case $want:$out in
    yes:yes | no:no | no:"no "*) record PASS "$label = $want" ;;
    *) record FAIL "$label = '$(clean "${out:-error}")' (want $want)" ;;
  esac
}

# err_line FILE -> the sereno-github-token error line in FILE if there is one,
# else its last non-blank line; cleaned (agent-side output).
err_line() {
  local l
  l="$(grep -m 1 'sereno-github-token:' "$1" 2>/dev/null || true)"
  [ -n "$l" ] || l="$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1 || true)"
  clean "${l:-no output}"
}

cmd_verify() {
  local kubectl_bin ssh_bin timeout_bin mode out err rc h kcfg r branch id have missing policy json files bot logins
  kubectl_bin="$(bin kubectl)"
  ssh_bin="$(bin ssh)"
  timeout_bin="$(bin timeout)"
  kcfg="KUBECONFIG=$AGENT_HOME/.kube/config"
  agent /usr/bin/true || die "cannot run commands as $AGENT via sudo"

  # (a) admin home is private
  mode="$(stat -c %a "$ADMIN_HOME")"
  if [ "$mode" = 700 ]; then
    record PASS "$ADMIN_HOME is mode 700"
  else
    record FAIL "$ADMIN_HOME is mode $mode (want 700)"
  fi

  # (b) the agent can't read the admin kubeconfig (only meaningful if it exists)
  if [ ! -e "$ADMIN_HOME/.kube/config" ]; then
    record SKIP "$ADMIN_HOME/.kube/config does not exist; can't test that the agent is denied"
  elif agent /bin/cat "$ADMIN_HOME/.kube/config" >/dev/null 2>&1; then
    record FAIL "agent CAN read $ADMIN_HOME/.kube/config"
  else
    record PASS "agent cannot read $ADMIN_HOME/.kube/config"
  fi

  # (c) the agent's kubeconfig targets vega's API directly (never the
  # Tailscale operator proxy) and is read-only
  out="$(agent /usr/bin/env "$kcfg" "$kubectl_bin" config view --minify \
    -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null || true)"
  if [ "$out" = "$K8S_SERVER" ]; then
    record PASS "agent: kubeconfig server is $K8S_SERVER"
  else
    record FAIL "agent: kubeconfig server is '$(clean "${out:-error}")' (want $K8S_SERVER)"
  fi
  if agent /usr/bin/env "$kcfg" "$kubectl_bin" get nodes >/dev/null 2>&1; then
    record PASS "agent: kubectl get nodes works"
  else
    record FAIL "agent: kubectl get nodes failed"
  fi
  out="$(agent /usr/bin/env "$kcfg" "$kubectl_bin" auth can-i get secrets -A 2>/dev/null || true)"
  if [ "$out" = no ]; then
    record PASS "agent: kubectl auth can-i get secrets -A = no"
  else
    record FAIL "agent: kubectl auth can-i get secrets -A = '$(clean "${out:-error}")' (want no)"
  fi
  out="$(agent /usr/bin/env "$kcfg" "$kubectl_bin" auth can-i create pods --subresource=exec -A 2>/dev/null || true)"
  if [ "$out" = no ]; then
    record PASS "agent: kubectl auth can-i create pods/exec -A = no"
  else
    record FAIL "agent: kubectl auth can-i create pods/exec -A = '$(clean "${out:-error}")' (want no)"
  fi
  # The Tailscale operator's API proxy authorizes by the caller's tailnet
  # identity, which the agent shares with this Mac. Ask it as the agent with no
  # kubeconfig at all (KUBECONFIG=/dev/null: system CAs, no client credentials;
  # the token is a placeholder). It must be unreachable or answer no. stdout
  # carries only kubectl's yes/no answer; errors go to stderr.
  out="$(agent /usr/bin/env KUBECONFIG=/dev/null "$timeout_bin" 20 "$kubectl_bin" \
    --server "$TS_API_PROXY" --token unused --request-timeout=15s \
    auth can-i get secrets -A 2>"$WORK/proxy.err" </dev/null || true)"
  err="$(tail -n 1 "$WORK/proxy.err" 2>/dev/null || true)"
  case $out in
    no*) record PASS "agent via $TS_API_PROXY: kubectl auth can-i get secrets -A = no" ;;
    yes*) record FAIL "agent via $TS_API_PROXY: kubectl auth can-i get secrets -A = yes — the tailnet grant for this Mac maps to cluster admin (the agent shares the device's tailnet identity)" ;;
    '') record PASS "agent via $TS_API_PROXY: unreachable or rejected ('$(clean "${err:-no output}")')" ;;
    *) record FAIL "agent via $TS_API_PROXY: unexpected answer '$(clean "$out")'" ;;
  esac

  # The one write sereno has on vega: creating tokens for sereno/sereno-github
  # (for Octo STS), and for no other ServiceAccount. A name plus
  # --subresource is the form that asks about one named subresource
  # (resource=serviceaccounts, subresource=token, name=sereno-github);
  # `serviceaccounts/token` would ask about a ServiceAccount named "token".
  can_i_row yes "agent: kubectl auth can-i create serviceaccounts/sereno-github --subresource=token -n sereno" \
    agent /usr/bin/env "$kcfg" "$kubectl_bin" auth can-i create serviceaccounts/sereno-github --subresource=token -n sereno
  can_i_row no "agent: kubectl auth can-i create serviceaccounts/sereno --subresource=token -n sereno" \
    agent /usr/bin/env "$kcfg" "$kubectl_bin" auth can-i create serviceaccounts/sereno --subresource=token -n sereno
  can_i_row no "agent: kubectl auth can-i create serviceaccounts --subresource=token -n flux-system" \
    agent /usr/bin/env "$kcfg" "$kubectl_bin" auth can-i create serviceaccounts --subresource=token -n flux-system
  # sereno-github itself has no rights in the cluster (asked as you,
  # impersonating it).
  can_i_row no "sereno-github: kubectl auth can-i get pods -A" \
    kubectl --context "$ADMIN_CONTEXT" auth can-i get pods -A --as=system:serviceaccount:sereno:sereno-github
  can_i_row no "sereno-github: kubectl auth can-i get secrets -n sereno" \
    kubectl --context "$ADMIN_CONTEXT" auth can-i get secrets -n sereno --as=system:serviceaccount:sereno:sereno-github

  # (d) fleet logins: logs readable, no sudo, no forwarding
  for h in "${FLEET_HOSTS[@]}"; do
    if agent "$ssh_bin" -o ConnectTimeout=10 "$h" journalctl -n 1 -q >/dev/null 2>&1; then
      record PASS "$h: agent can read the journal"
    else
      record FAIL "$h: agent ssh journalctl failed"
    fi
    # 255 = ssh itself failed (no connection), which proves nothing about sudo.
    rc=0
    agent "$ssh_bin" -o ConnectTimeout=10 "$h" sudo -n true >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 255 ]; then
      record PASS "$h: sudo -n true refused (exit $rc)"
    elif [ "$rc" -eq 0 ]; then
      record FAIL "$h: agent has passwordless sudo"
    else
      record FAIL "$h: could not connect to test sudo"
    fi
    # -W opens a direct-tcpip channel immediately, so the server's forwarding
    # policy is really exercised (-L only binds a local port and never asks the
    # server until something connects). PASS only on sshd's policy refusal,
    # "administratively prohibited". Anything else — a remote banner (forwarding
    # works), "connect failed"/"Connection refused" (forwarding was allowed,
    # the target just wasn't listening), no connection — is FAIL, raw output shown.
    out="$(agent "$timeout_bin" 20 "$ssh_bin" -o ConnectTimeout=10 -o ExitOnForwardFailure=yes \
      -W localhost:22 "$h" </dev/null 2>&1 | head -c 4096 || true)"
    if [[ $out == *"administratively prohibited"* ]]; then
      record PASS "$h: TCP forwarding refused (administratively prohibited)"
    else
      out="${out//$'\r'/}"
      out="${out//$'\n'/ | }"
      out="${out//[[:cntrl:]]/?}"
      record FAIL "$h: TCP forwarding NOT refused by policy; ssh said: '${out:0:200}'"
    fi
    # On the NixOS hosts sereno's sessions have no network at all
    # (IPAddressDeny=any on user-2001.slice, modules/server/sereno-login.nix).
    # Prove it from inside the session: a TCP connect to the host's own sshd must
    # fail with EPERM. This also confirms the ssh login itself survived the deny.
    case $h in
      vega | polaris)
        out="$(agent "$timeout_bin" 20 "$ssh_bin" -o ConnectTimeout=10 "$h" \
          "bash -c 'exec 3<>/dev/tcp/127.0.0.1/22 && echo CONNECTED'" </dev/null 2>&1 | head -c 4096 || true)"
        if [[ $out == *"Operation not permitted"* ]]; then
          record PASS "$h: agent's shell has no network (connect refused: Operation not permitted)"
        elif [[ $out == *CONNECTED* ]]; then
          record FAIL "$h: agent's shell can open TCP connections — the user-2001.slice IPAddressDeny isn't in effect"
        else
          record FAIL "$h: could not test the agent's network block; ssh said: '$(clean "$out")'"
        fi
        ;;
    esac
  done

  # (e) sereno's Paseo daemon is running
  out="$(/bin/launchctl print system/dev.sereno.paseo 2>/dev/null ||
    sudo /bin/launchctl print system/dev.sereno.paseo 2>/dev/null || true)"
  if [[ $out == *"state = running"* ]]; then
    record PASS "launchd system/dev.sereno.paseo is running"
  else
    record FAIL "launchd system/dev.sereno.paseo is not running"
  fi

  # (f) no GitHub token in the agent's env file any more (Octo STS instead).
  # shellcheck disable=SC2016 # "$1" is for the inner sh
  out="$(agent "$timeout_bin" 10 /bin/sh -c '
      if /usr/bin/grep -Eq "^[[:space:]]*(export[[:space:]]+)?(GH_TOKEN|GITHUB_TOKEN)=" "$1"; then echo found
      elif [ -r "$1" ]; then echo clean
      else echo missing; fi' sh "$AGENT_HOME/.paseo/env" 2>/dev/null </dev/null || true)"
  case $out in
    clean) record PASS "agent: ~/.paseo/env has no GH_TOKEN" ;;
    found) record FAIL "agent: ~/.paseo/env still sets GH_TOKEN/GITHUB_TOKEN (make switch re-renders it from env.tpl)" ;;
    missing) record SKIP "agent: ~/.paseo/env is missing (make switch renders it)" ;;
    *) record FAIL "agent: could not check ~/.paseo/env for GH_TOKEN" ;;
  esac

  # (g) GitHub through Octo STS, as sereno: the gh wrapper and git's
  # credential helper both get a token from sereno-github-token. (nixos-config
  # is public, so its ls-remote works without one; its gh row still needs one.)
  for r in "${GH_REPOS[@]}"; do
    out="$(agent "$timeout_bin" 90 "$AGENT_BIN/gh" api "repos/$GH_OWNER/$r" --jq .full_name \
      2>"$WORK/gh.err" </dev/null || true)"
    if [ "$out" = "$GH_OWNER/$r" ]; then
      record PASS "agent: gh api repos/$GH_OWNER/$r works (Octo STS token)"
    else
      record FAIL "agent: gh api repos/$GH_OWNER/$r failed: '$(err_line "$WORK/gh.err")'"
    fi
    out="$(agent GIT_TERMINAL_PROMPT=0 "$timeout_bin" 90 "$AGENT_BIN/git" -C "$AGENT_HOME/ops/$r" \
      ls-remote origin HEAD 2>"$WORK/git.err" </dev/null || true)"
    if [[ $out =~ ^[0-9a-f]{40}[[:space:]]+HEAD ]]; then
      record PASS "agent: git ls-remote origin HEAD in ~/ops/$r works"
    else
      record FAIL "agent: git ls-remote origin HEAD in ~/ops/$r failed: '$(err_line "$WORK/git.err")'"
    fi
  done

  # (h) as you: rulesets and the Octo STS trust policy on each default branch.
  # Octo STS's GitHub App can grant far more (administration included), so the
  # policy file is what limits sereno; it's read from the default branch.
  for r in "${GH_REPOS[@]}"; do
    branch="$(gh api "repos/$GH_OWNER/$r" --jq .default_branch 2>/dev/null || true)"
    if [ -z "$branch" ]; then
      record FAIL "$GH_OWNER/$r: could not read the repo with your gh login"
      continue
    fi
    id="$(ruleset_id "$r" "protect-$branch" 2>/dev/null || true)"
    if [ -z "$id" ]; then
      record FAIL "$GH_OWNER/$r: no ruleset protect-$branch (run: sereno-setup github)"
    elif have="$(gh api "repos/$GH_OWNER/$r/rulesets/$id" 2>/dev/null)" &&
      [ "$(jq -S "$RULESET_VIEW" <<<"$have")" = "$(protect_ruleset "$branch" | jq -S "$RULESET_VIEW")" ]; then
      record PASS "$GH_OWNER/$r: protect-$branch is active (PR approved by someone other than its author and last pusher; admins bypass)"
    else
      record FAIL "$GH_OWNER/$r: protect-$branch differs from the expected ruleset (sereno-setup github shows how)"
    fi

    if missing="$(missing_bypass "$r" "$branch" 2>/dev/null)"; then
      if [ -z "$missing" ]; then
        record PASS "$GH_OWNER/$r: every active ruleset on $branch has the admin bypass"
      else
        record FAIL "$GH_OWNER/$r: no admin bypass on ruleset(s) '$(clean "$(cut -f 2 <<<"$missing")")' (run: sereno-setup github)"
      fi
    else
      record FAIL "$GH_OWNER/$r: could not read its rulesets"
    fi

    policy="$(gh api "repos/$GH_OWNER/$r/contents/.github/chainguard/sereno.sts.yaml" --jq .content \
      2>"$WORK/gh.err" | base64 -d 2>/dev/null || true)"
    json="$(yq -o=json '.' <<<"$policy" 2>/dev/null || true)"
    if [ -z "$policy" ]; then
      if grep -q 'HTTP 404' "$WORK/gh.err" 2>/dev/null; then
        record FAIL "$GH_OWNER/$r: no .github/chainguard/sereno.sts.yaml on $branch (merge the PR that adds it first)"
      else
        record FAIL "$GH_OWNER/$r: could not read .github/chainguard/sereno.sts.yaml: '$(err_line "$WORK/gh.err")'"
      fi
    elif jq -e --arg iss "$STS_ISSUER" --arg sub "$STS_SUBJECT" --argjson perms "$STS_PERMISSIONS" \
      '.issuer == $iss and .subject == $sub
         and ((has("issuer_pattern") or has("subject_pattern")) | not)
         and .permissions == $perms' <<<"$json" >/dev/null 2>&1; then
      record PASS "$GH_OWNER/$r: sereno.sts.yaml on $branch grants exactly contents/pull_requests write, checks/statuses read, to $STS_SUBJECT"
    else
      record FAIL "$GH_OWNER/$r: sereno.sts.yaml on $branch isn't the expected policy (permissions: '$(clean "$(jq -c '.permissions' <<<"$json" 2>/dev/null || true)")'; issuer/subject must be $STS_ISSUER / $STS_SUBJECT)"
    fi

    files="$(gh api "repos/$GH_OWNER/$r/contents/.github/chainguard" --jq '.[].name' 2>"$WORK/gh.err" || true)"
    if [ "$files" = sereno.sts.yaml ]; then
      record PASS "$GH_OWNER/$r: .github/chainguard/ on $branch holds only sereno.sts.yaml"
    elif [ -n "$files" ]; then
      record FAIL "$GH_OWNER/$r: .github/chainguard/ on $branch has other policies: '$(clean "$(grep -vx 'sereno.sts.yaml' <<<"$files" || true)")'"
    elif grep -q 'HTTP 404' "$WORK/gh.err" 2>/dev/null; then
      record FAIL "$GH_OWNER/$r: no .github/chainguard/ on $branch (merge the PR that adds it first)"
    else
      record FAIL "$GH_OWNER/$r: could not list .github/chainguard/: '$(err_line "$WORK/gh.err")'"
    fi
  done

  # (i) the bot account has no repo access (Octo STS doesn't need it).
  bot=""
  if command -v op >/dev/null 2>&1; then
    bot="$(op read --no-newline "op://$VAULT/github-bot/username" 2>/dev/null || true)"
  fi
  if [ -z "$bot" ]; then
    record SKIP "bot collaborators: couldn't read $VAULT/github-bot/username from 1Password (op signed in?)"
  else
    for r in "${GH_REPOS[@]}"; do
      if ! logins="$(gh api "repos/$GH_OWNER/$r/collaborators" --paginate --jq '.[].login' 2>/dev/null)"; then
        record FAIL "$GH_OWNER/$r: could not list collaborators"
      elif grep -Fxqi -- "$bot" <<<"$logins"; then
        record FAIL "$GH_OWNER/$r: the bot $(clean "$bot") is a collaborator (run: sereno-setup github)"
      else
        record PASS "$GH_OWNER/$r: the bot $(clean "$bot") is not a collaborator"
      fi
    done
  fi

  printf '\n%-4s  %s\n' RES CHECK
  printf '%s\n' "${VERIFY_ROWS[@]}"
  printf '\n'
  if [ "$VERIFY_FAILS" -gt 0 ]; then
    die "$VERIFY_FAILS check(s) failed"
  fi
  say "all checks passed"
}

# ---------------------------------------------------------------------------
# smoke-test
# ---------------------------------------------------------------------------
cmd_smoke_test() {
  amtool --alertmanager.url="$AM_URL" alert add PaseoSmokeTest severity=warning namespace=default \
    --annotation=summary="Paseo smoke test" \
    --annotation=description="Synthetic alert to test the investigation pipeline."
  say "fired PaseoSmokeTest at $AM_URL"
  say "look for: a new investigation run in $HUB within ~3 min, executed by sereno's daemon;"
  say "then re-run 'sereno-setup smoke-test' — it must NOT start a second run (same alert, deduplicated)."
}

# ---------------------------------------------------------------------------
usage() {
  cat <<'EOF'
sereno-setup — set up sereno, the read-only ops agent (run as mattias)

  init [--ssh-key PATH]      create the sereno + sereno-admin vaults and items and the Hub
                             dispatch key note in vault vega (prompts for missing values), store the
                             sereno SSH key, write /etc/op/token for make switch
  github                     on k8s-config, nixos-config, ansible, infrastructure: ensure the protect-<default
                             branch> ruleset, add the admin bypass to the other rulesets on that branch (asks),
                             offer to remove the old bot collaborator, print the Octo STS install link
  secrets                    atni read-only token -> GitHub secret; force-sync + report the Hub dispatch key's
                             ExternalSecret (1Password vault vega -> Secret paseo/paseo-hub-api-key)
  reconcile                  flux reconcile flux-system, paseo, sereno, prometheus-csp, prometheus; list paseo pods
  kubeconfig                 build sereno's read-only kubeconfig from the cluster and store it in 1Password
  hub-connect                enroll sereno's Paseo daemon with the Hub (enroll-only key) and print its daemon slug
  deploy-trigger [--yes]     as you: fresh clone of k8s-config@main, show commit + trigger files,
                             paseo hub deploy --dry-run, confirm (y/N; --yes skips), then deploy
  verify                     PASS/FAIL checks of sereno's read-only posture, its daemon, its GitHub access
                             via Octo STS, and the repos' rulesets and trust policies
  smoke-test                 fire a synthetic PaseoSmokeTest alert at Alertmanager
  help                       show this list
EOF
}

main() {
  local cmd=${1:-help}
  if [ $# -gt 0 ]; then shift; fi
  case $cmd in
    help | -h | --help) usage; return 0 ;;
  esac
  require_not_root
  case $cmd in
    init) cmd_init "$@" ;;
    github) cmd_github "$@" ;;
    secrets) cmd_secrets "$@" ;;
    reconcile) cmd_reconcile "$@" ;;
    kubeconfig) cmd_kubeconfig "$@" ;;
    hub-connect) cmd_hub_connect "$@" ;;
    deploy-trigger) cmd_deploy_trigger "$@" ;;
    verify) cmd_verify "$@" ;;
    smoke-test) cmd_smoke_test "$@" ;;
    *)
      usage >&2
      die "unknown subcommand: $cmd"
      ;;
  esac
}

main "$@"
