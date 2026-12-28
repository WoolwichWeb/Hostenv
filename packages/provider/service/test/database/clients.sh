#!/usr/bin/env bash
set -euo pipefail
fixtures=$1
clientSource=$2
cliSource=$3
node "$fixtures/browser.cjs"

mkdir -p cli/Hostenv/Provider
cp "$clientSource" cli/Hostenv/Provider/Client.hs
cp "$cliSource" cli/cli.hs
cp "$fixtures/Wuss.hs" cli/
(
  cd cli
  ghc -v0 -dynamic -XGHC2021 -XLambdaCase -XOverloadedRecordDot -XOverloadedStrings \
    -hide-package crypton -hide-package hashing -hide-package ram -XBlockArguments \
    -outputdir build cli.hs -o ../hostenv
)
mkdir -p checkout/generated bin state/hostenv/workstations
export XDG_STATE_HOME=$PWD/state
fixtureId=$(printf %s 'https://git.example.test/org/provider (main) at https://pilot.example.test' | sha256sum | cut -d ' ' -f 1)
printf %s fixture > "state/hostenv/workstations/$fixtureId"
printf '#!%s\necho service\n' "$BASH" > bin/nix
chmod +x bin/nix
export PATH=$PWD/bin:$PATH
cp replies.json suffix.json checkout/
(
  cd checkout
  git init -q
  echo '{}' > flake.nix
  echo '{"nodes":{"node-a":{}},"environments":{"shop":{"node":"node-a","canonicalHost":"pilot.example.test","providerServiceRepository":{"url":"https://git.example.test/org/provider","branch":"main"}}}}' > generated/plan.json
  git add .
  git -c user.name=Fixture -c user.email=fixture@example.test commit -qm 'Set up the test provider.' --allow-empty
  timeout 20 ../hostenv status --request pilot > ../cli.out
)
tail -n +2 cli.out > actual
jq -r '.[].contents[1]' replies.json > expected
diff -u expected actual
echo "CLI reconnected and printed the six messages and one result in order."
