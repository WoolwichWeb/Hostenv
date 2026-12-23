#!/usr/bin/env bash
set -euo pipefail
sourceDir=${1:?Expected the exported provider sources}
directory=$(dirname "$0")
base=$sourceDir/service/Hostenv/Provider/Database
flags=(-dynamic -XGHC2021 -XLambdaCase -XOverloadedRecordDot -XOverloadedStrings
       -hide-package crypton -hide-package hashing -hide-package ram)
ghc -v0 -Wall -threaded "${flags[@]}" -outputdir build -main-is Hostenv.Provider.DB \
  -o lifecycle "$directory/Hostenv/Provider/DB.hs"

# The CLI uses its usual Client module with a fixture in place of the
# external transport. The packaged browser application runs unchanged.
mkdir -p cli/Hostenv/Provider
cp "$sourceDir/operations/Hostenv/Provider/Client.hs" cli/Hostenv/Provider/
cp "$sourceDir/cli/cli.hs" "$directory/Wuss.hs" cli/
(cd cli && ghc -v0 "${flags[@]}" -XBlockArguments -outputdir build cli.hs -o ../hostenv)

export PGHOST PGDATABASE=postgres
PGHOST=$(mktemp -d)
export PGDATA=$PGHOST/data
initdb --no-locale -E UTF8 -A trust > "$PGHOST/init.log"
pg_ctl -D "$PGDATA" -l "$PGHOST/postgres.log" -o "-k $PGHOST -c listen_addresses=''" -w start
trap 'pg_ctl -D "$PGDATA" -m fast -w stop' EXIT
{
  echo '\set pilot true'
  cat "$base"/001-*.sql "$directory/tables.sql"
  # Retain just catalogue, inventory, comparison, import and offline recovery.
  {
    sed -n '11,187p;199,208p;213,239p' "$base/001-14-transfer.sql"
    cat "$base/001-17-recovery.sql"
  } | sed -e 's/CREATE VIEW handoff.table_policy/CREATE OR REPLACE VIEW handoff.table_policy/' \
    -e "/'deployment\.\(accepted_preparations\|changes\|plan_inputs\|request_sources\)'/d" \
    -e "/'repository\.project_consumers'/d" -e '/TRIGGER USER/d' \
    -e 's/ARRAY\[1\]/ARRAY[2]/g' \
    -e 's/repository\.provider()/(SELECT provider_id FROM repository.configuration)/g' \
    -e "s/PERFORM deployment.changed(p,'ownership',p::text,'changed');/INSERT INTO deployment.change_counters AS c (provider_id,last_number) VALUES(p,1) ON CONFLICT (provider_id) DO UPDATE SET last_number=c.last_number+1;/"
  cat "$directory/fixture.sql"
} | psql -XqAt -v ON_ERROR_STOP=1 -1 -f -

timeout 30 ./lifecycle write
timeout 30 ./lifecycle read
node "$directory/browser.cjs"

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
