# shellcheck shell=bash
#
# gh for sereno, the read-only ops agent: hands the real gh a 1-hour Octo STS
# token for the repo it is about to act on, and nothing else. Packaged by
# darwin/sereno.nix as `gh` (writeShellApplication, git on PATH) in place of
# pkgs.gh, which is not on sereno's PATH; Nix substitutes the two paths.
#
# The repo comes from, in order: -R/--repo (the last one, as gh does); for
# `gh api`, the first argument naming repos/<owner>/<repo>; GH_REPO; the
# current directory's `origin` remote. For MattiasGees/<one of the four repos>
# GH_TOKEN is set for this one invocation (on failure the sereno-github-token
# error is shown and gh runs without a token). For anything else, GH_TOKEN and
# GITHUB_TOKEN are removed.

real_gh='@realGh@'
sereno_github_token='@serenoGithubToken@'

OWNER=MattiasGees
REPOS=(k8s-config nixos-config ansible infrastructure)

# to_repo REF -> OWNER/REPO for a github.com reference ([github.com/]OWNER/REPO,
# an https or ssh URL), or "-" for anything else (another host, garbage).
to_repo() {
  local r=$1
  r=${r%/}
  r=${r%.git}
  case $r in
    https://github.com/* | http://github.com/*) r=${r#*://github.com/} ;;
    ssh://git@github.com/*) r=${r#ssh://git@github.com/} ;;
    git@github.com:*) r=${r#git@github.com:} ;;
    github.com/*) r=${r#github.com/} ;;
  esac
  if [[ $r =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    printf '%s' "$r"
  else
    printf '%s' -
  fi
}

repo=""
want=""
for a in "$@"; do
  if [ -n "$want" ]; then
    repo="$(to_repo "$a")"
    want=""
    continue
  fi
  case $a in
    --) break ;;
    -R | --repo) want=1 ;;
    --repo=*) repo="$(to_repo "${a#--repo=}")" ;;
    -R?*) repo="$(to_repo "${a#-R}")" ;;
  esac
done
# `gh -R` with nothing after it: gh errors out itself; give it no token.
[ -z "$want" ] || repo=-

if [ -z "$repo" ] && [ "${1:-}" = api ]; then
  re='(^|/)repos/([^/?#]+)/([^/?#]+)(/|$|\?)'
  for a in "${@:2}"; do
    # {owner}/{repo} placeholders are filled in by gh from GH_REPO or the cwd.
    if [[ $a =~ $re ]] && [[ ${BASH_REMATCH[2]}${BASH_REMATCH[3]} != *[{}]* ]]; then
      repo="$(to_repo "${BASH_REMATCH[2]}/${BASH_REMATCH[3]}")"
      break
    fi
  done
fi

if [ -z "$repo" ] && [ -n "${GH_REPO:-}" ]; then
  repo="$(to_repo "$GH_REPO")"
fi

if [ -z "$repo" ]; then
  origin="$(git remote get-url origin 2>/dev/null || true)"
  [ -z "$origin" ] || repo="$(to_repo "$origin")"
fi

ours=""
if [[ $repo == "$OWNER"/* ]]; then
  for r in "${REPOS[@]}"; do
    [ "$repo" = "$OWNER/$r" ] && ours=1
  done
fi

unset GITHUB_TOKEN
if [ -n "$ours" ] && tok="$("$sereno_github_token" "$repo")"; then
  export GH_TOKEN="$tok"
else
  unset GH_TOKEN
fi
unset tok

export GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1
exec "$real_gh" "$@"
