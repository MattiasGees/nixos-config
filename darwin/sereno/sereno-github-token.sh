# shellcheck shell=bash
#
# sereno-github-token — 1-hour GitHub tokens for sereno, the read-only ops
# agent, from Octo STS (octo-sts.dev), so no GitHub secret is stored anywhere.
# Packaged by darwin/sereno.nix with writeShellApplication (set -euo pipefail,
# checked by shellcheck at build; kubectl, curl, jq and coreutils on PATH).
#
#   sereno-github-token MattiasGees/<repo>                prints a token on stdout
#   sereno-github-token git-credential <get|store|erase>  git credential helper
#
# How: create a 10-minute token for vega's ServiceAccount sereno/sereno-github
# with sereno's own kubeconfig (sereno-github has no rights in the cluster;
# sereno's ServiceAccount sereno/sereno may create tokens for it and nothing
# else), then exchange it at Octo STS for a token scoped to that one repo. The
# repo's .github/chainguard/sereno.sts.yaml (default branch) decides what the
# token may do.
#
# Neither the JWT nor the GitHub token is ever put on argv (other users can
# read argv) or printed to stderr: the JWT reaches curl on stdin, the GitHub
# token reaches jq through the environment, and every error line is redacted
# and stripped of control characters. Tokens are cached per repo, 0600 in a
# 0700 directory, and reused while more than 10 minutes remain.

umask 077

OWNER=MattiasGees
REPOS=(k8s-config nixos-config ansible infrastructure)
STS_URL=https://octo-sts.dev/sts/exchange
CACHE_DIR="${XDG_CACHE_HOME:-${HOME:?}/.cache}/sereno"
LIFETIME=$((55 * 60)) # Octo STS tokens last 1 hour; count on 55 minutes
MIN_LEFT=$((10 * 60)) # reuse a cached token while more than this remains
# Octo STS answers some failures (an unreachable OIDC issuer) only after about
# 20 s, so wait a little longer than that to get its message.
STS_TIMEOUT=30

# Scratch for kubectl/curl stderr (never a secret).
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# one_line STRING -> one printable line (≤200 chars), anything shaped like a
# JWT or a GitHub token replaced, for echoing tool or remote output.
one_line() {
  local s=$1 re='(eyJ[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]*)*|gh[opsur]_[A-Za-z0-9_]+)'
  while [[ $s =~ $re ]]; do
    s=${s//"${BASH_REMATCH[1]}"/[redacted]}
  done
  s="${s//$'\n'/ | }"
  s="${s//[[:cntrl:]]/?}"
  printf '%s' "${s:0:200}"
}

fail() { # REPO REASON
  printf "sereno-github-token: couldn't get a GitHub token for %s/%s: %s\n" "$OWNER" "$1" "$2" >&2
}

# last_line FILE -> its last non-blank line, cleaned.
last_line() { one_line "$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1 || true)"; }

allowed() { # REPO
  local r
  for r in "${REPOS[@]}"; do
    [ "$1" = "$r" ] && return 0
  done
  return 1
}

valid_token() { [[ $1 =~ ^[A-Za-z0-9_]+$ ]]; }

now() { date +%s; }

# cached REPO -> the cached token on stdout if more than MIN_LEFT remains.
# Missing, unreadable, corrupt or expiring caches all just mean "no".
cached() {
  local f="$CACHE_DIR/$1.json" exp="" tok=""
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  {
    read -r exp || true
    read -r tok || true
  } < <(jq -r 'if (.expires | type) == "number" and (.token | type) == "string"
                  and (.token | test("^[A-Za-z0-9_]+$"))
               then (.expires | floor | tostring), .token else empty end' <"$f" 2>/dev/null || true)
  [[ $exp =~ ^[0-9]+$ ]] && valid_token "$tok" || return 1
  [ $((exp - $(now))) -gt "$MIN_LEFT" ] || return 1
  printf '%s\n' "$tok"
}

# store REPO TOKEN EXPIRES — atomic write. A failure only costs the cache.
store() {
  local tmp
  if ! { mkdir -p "$CACHE_DIR" && chmod 700 "$CACHE_DIR"; }; then
    printf 'sereno-github-token: warning: could not create %s; not caching\n' "$CACHE_DIR" >&2
    return 0
  fi
  if tmp="$(mktemp "$CACHE_DIR/.$1.XXXXXX")" &&
    SERENO_TOKEN="$2" SERENO_EXPIRES="$3" \
      jq -n '{token: env.SERENO_TOKEN, expires: (env.SERENO_EXPIRES | tonumber)}' >"$tmp" &&
    chmod 600 "$tmp" && mv -f "$tmp" "$CACHE_DIR/$1.json"; then
    return 0
  fi
  rm -f "${tmp:-}"
  printf 'sereno-github-token: warning: could not cache the token for %s\n' "$1" >&2
}

# fetch REPO -> a fresh token on stdout (and cached), or the error line on
# stderr and a non-zero exit.
fetch() {
  local repo=$1 jwt body rc=0 msg tok

  # 1. A 10-minute token for sereno/sereno-github. The JWT stays in this shell.
  if ! jwt="$(timeout 30 kubectl create token sereno-github -n sereno --audience octo-sts.dev \
    --duration 10m --request-timeout=15s 2>"$WORK/kubectl.err" </dev/null)"; then
    msg="$(last_line "$WORK/kubectl.err")"
    case $msg in
      *[Ff]orbidden* | *NotFound* | *"not found"* | *Unauthorized*)
        fail "$repo" "vega refused to create a token for sereno/sereno-github${msg:+ ($msg)}" ;;
      *) fail "$repo" "vega unreachable${msg:+ ($msg)}" ;;
    esac
    return 1
  fi
  if ! [[ $jwt =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]]; then
    fail "$repo" "kubectl create token returned no token"
    return 1
  fi

  # 2. Exchange it. The header (with the JWT) goes to curl on stdin, never argv.
  body="$(printf 'Authorization: Bearer %s\n' "$jwt" |
    curl -sS --fail-with-body --max-time "$STS_TIMEOUT" -H @- \
      "$STS_URL?scope=$OWNER/$repo&identity=sereno" 2>"$WORK/curl.err")" || rc=$?
  jwt=""
  if [ "$rc" -eq 22 ]; then # HTTP error: Octo STS says why in .message
    msg="$(printf '%s' "$body" | jq -r '.message // empty' 2>/dev/null || true)"
    fail "$repo" "octo-sts: $(one_line "${msg:-$(last_line "$WORK/curl.err")}")"
    return 1
  elif [ "$rc" -ne 0 ]; then
    fail "$repo" "octo-sts.dev unreachable ($(last_line "$WORK/curl.err"))"
    return 1
  fi
  tok="$(printf '%s' "$body" | jq -r '.token // empty' 2>/dev/null || true)"
  body=""
  if ! valid_token "$tok"; then
    fail "$repo" "octo-sts: no token in its response"
    return 1
  fi
  store "$repo" "$tok" $(($(now) + LIFETIME))
  printf '%s\n' "$tok"
}

# token REPO -> a cached or fresh token on stdout.
token() { cached "$1" || fetch "$1"; }

# The git credential helper protocol: key=value lines on stdin, ended by a
# blank line or EOF. Answers only for https://github.com/MattiasGees/<repo>
# [.git] (git must send the path: credential.useHttpPath); anything else gets
# silence so git falls through. On failure the error line goes to stderr and
# nothing to stdout, so git reports its normal authentication error.
credential() {
  local op=$1 line key protocol="" host="" path="" repo tok
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || break
    key=${line%%=*}
    case $key in
      protocol) protocol=${line#*=} ;;
      host) host=${line#*=} ;;
      path) path=${line#*=} ;;
    esac
  done
  [ "$protocol" = https ] && [ "$host" = github.com ] || return 0
  case $path in
    "$OWNER"/*) repo=${path#"$OWNER"/} ;;
    *) return 0 ;;
  esac
  repo=${repo%.git}
  allowed "$repo" || return 0
  case $op in
    get)
      if tok="$(token "$repo")"; then
        printf 'username=x-access-token\npassword=%s\n' "$tok"
      fi
      ;;
    erase) rm -f "$CACHE_DIR/$repo.json" ;;
    *) ;; # store: nothing to keep
  esac
  return 0
}

usage() {
  printf 'usage: sereno-github-token %s/<repo>   (repo: %s)\n' "$OWNER" "${REPOS[*]}" >&2
  printf '       sereno-github-token git-credential <get|store|erase>\n' >&2
}

main() {
  if [ "${1:-}" = git-credential ]; then
    credential "${2:-}"
    return 0
  fi
  if [ $# -ne 1 ]; then
    usage
    return 2
  fi
  local repo=${1#"$OWNER"/}
  if [ "$1" != "$OWNER/$repo" ] || ! allowed "$repo"; then
    printf "sereno-github-token: couldn't get a GitHub token for %s: not one of sereno's repos (%s/<repo>, repo one of: %s)\n" \
      "$(one_line "$1")" "$OWNER" "${REPOS[*]}" >&2
    return 2
  fi
  token "$repo"
}

main "$@"
