#!/usr/bin/env bash
# Run Bazarr's own test suite with and without the patches listed in
# modules/media/bazarr.nix (each patch brings its own tests), and fail on any
# test that only fails with them. See docs/polaris/bazarr.md.
#
#   scripts/test-bazarr-patches.sh            # the version nixpkgs has now
#   scripts/test-bazarr-patches.sh v1.6.4     # any upstream tag, branch or commit
#   KEEP=1 scripts/test-bazarr-patches.sh     # keep the patched copy, to change it
#
# Takes about 2 minutes. Needs nix, uv, git, curl and patch; made for the Macs (uv's
# Python doesn't run on NixOS). Some of Bazarr's tests fail without any patch
# too, e.g. because its bundled unrar doesn't run on Apple Silicon.
set -euo pipefail
cd "$(dirname "$0")/.."
media=$PWD/modules/media

ref=${1:-v$(nix --extra-experimental-features "nix-command flakes" eval --impure --raw --expr '
  let lock = builtins.fromJSON (builtins.readFile ./flake.lock);
      nixpkgs = lock.nodes.${lock.nodes.root.inputs.nixpkgs}.locked;
  in (builtins.getFlake "github:NixOS/nixpkgs/${nixpkgs.rev}").legacyPackages.${builtins.currentSystem}.bazarr.version')}
patches=$(sed -n 's|^ *\./\(bazarr-.*\.patch\)$|\1|p' "$media/bazarr.nix")
[ -n "$patches" ] || { echo "no patches found in modules/media/bazarr.nix" >&2; exit 1; }

tmp=${TMPDIR:-/tmp}
work=$(mktemp -d "${tmp%/}/bazarr-patches.XXXXXX")
echo "Bazarr $ref in $work"
mkdir "$work/stock" "$work/patched"
curl -fsSL -o "$work/src.tgz" "https://github.com/morpheus65535/bazarr/archive/$ref.tar.gz"
for tree in stock patched; do tar xzf "$work/src.tgz" -C "$work/$tree" --strip-components 1; done

# One commit per patch, to make fixing one easy (see the runbook)
commit() {
  git -C "$work/patched" add -A
  git -C "$work/patched" -c user.name=patches -c user.email=patches@example.invalid \
    -c commit.gpgsign=false commit -qm "$1"
}
git -C "$work/patched" init -q
commit "$ref"
for patch in $patches; do
  echo "applying $patch"
  (cd "$work/patched" && patch -p1 -s -N --no-backup-if-mismatch -i "$media/$patch") || {
    echo "$patch doesn't apply to $ref; the rejected parts are in $work/patched (*.rej)" >&2
    exit 1
  }
  commit "$patch"
done

uv venv -q --python 3.13 "$work/venv"
# uv doesn't know pip's per-requirement options
sed 's/ --only-binary=.*//' "$work/stock/requirements.txt" > "$work/requirements.txt"
VIRTUAL_ENV=$work/venv uv pip install -q -r "$work/requirements.txt" \
  "pytest<9" "setuptools<81" pytest-mock pytest-vcr pytest-xdist requests-mock

run() {
  cd "$work/$1"
  "$work/venv/bin/python" -m pytest -q -n 3 -p no:cacheprovider tests/bazarr > "$work/$1.log" 2>&1 || true
  sed -nE 's/^((FAILED|ERROR) [^ ]+).*/\1/p' "$work/$1.log" | sort -u > "$work/$1.failed"
}
echo "running the tests"
(run stock) & (run patched) & wait

for tree in stock patched; do
  echo "$tree: $(tail -n 1 "$work/$tree.log")"
  grep -qE '[0-9]+ passed' "$work/$tree.log" || { echo "the tests didn't run, see $work/$tree.log" >&2; exit 1; }
done
new=$(comm -13 "$work/stock.failed" "$work/patched.failed")
if [ -n "$new" ]; then
  printf 'NEW FAILURES (details in %s):\n%s\n' "$work/patched.log" "$new" >&2
  exit 1
fi
echo "OK: no new failures"
if [ -n "${KEEP:-}" ]; then echo "kept $work"; else rm -rf "$work"; fi
