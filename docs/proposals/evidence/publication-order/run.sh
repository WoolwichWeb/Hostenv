#!/usr/bin/env bash
# Run from the repository root. Only the two temporary exports are patched.
set -euo pipefail
evidence=$PWD/docs/proposals/evidence/publication-order
revision=a7d5a367e0c4e4e9af9d629ab80188d230d9025e
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
for order in files profile; do
  tree=$work/$order
  mkdir "$tree"
  git archive "$revision" | tar -xC "$tree"
  (
    cd "$tree"
    git apply "$evidence/$order.patch"
    fixture=packages/hostenv-provider/test-generations.sh
    sed -i '/^selected=/q' "$fixture"
    echo "order=$order" >>"$fixture"
    cat "$evidence/cases.sh" >>"$fixture"
    nix build --no-link -L --print-out-paths "path:$tree#checks.x86_64-linux.provider-cli-generations" \
      "path:$tree#checks.x86_64-linux.provider-webhook-queue"
  )
done
