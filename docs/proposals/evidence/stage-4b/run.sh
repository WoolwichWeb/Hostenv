#!/usr/bin/env bash
# Run from the repository root. Export the same SQL, clients and dependencies
# even when later revisions of the service no longer include the old schema.
set -euo pipefail
tree=$(mktemp -d)
trap 'rm -rf -- "$tree"' EXIT
git archive f39196f92960a9f35f528cba5c44c1505195e6c0 | tar -xC "$tree"
out=$(nix build --no-link --print-out-paths --impure -L \
  -f docs/proposals/evidence/stage-4b/test.nix --argstr tree "$tree")
cat "$out"
