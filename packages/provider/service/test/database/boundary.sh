#!/usr/bin/env bash
# Build the private component in isolation. A handler has no source
# search path into the private database library.
set -euo pipefail
printf '%s\n' 'import Distribution.Simple' 'main = defaultMain' > Setup.hs
runghc Setup.hs configure --enable-tests --disable-optimization --enable-executable-dynamic --enable-shared
runghc Setup.hs build lib:provider-db test:provider-database-operations
package=$(ghc-pkg --package-db=dist/package.conf.inplace field z-hostenv-provider-service-z-provider-db id --simple-output)
compile() {
  ghc -v0 -fno-code -i -hide-all-packages -package base -package-db dist/package.conf.inplace -package-id "$package" Handler.hs
}
handler() {
  printf '%s\n' 'module Handler where' 'import Hostenv.Provider.DB' 'import Hostenv.Provider.DB.Requests' "$1" > Handler.hs
}
reject() {
  handler "$1"
  if compile > diagnostic 2>&1 || ! grep -Fq "$2" diagnostic; then
    cat diagnostic >&2
    echo "Expected GHC to reject $1 because of $2." >&2
    exit 1
  fi
}
handler 'follow db login key = followRequest db login key 0'
compile
reject 'import Database.PostgreSQL.Simple' 'Database.PostgreSQL.Simple'
reject 'import Hostenv.Provider.DB.Internal.Transaction' 'Hostenv.Provider.DB.Internal.Transaction'
reject 'make = Claim' 'Claim'
reject $'follow :: Database -> Login -> Operation -> IO (Either Problem [a])\nfollow db login op = fmap (fmap (const [])) (followRequest db login op 0)' 'RequestId'
# Exercise the production scanner on a handler outside the database.
handler 'follow db login key = followRequest db login key 0'
bash test/database/check-source.sh Main.hs Hostenv Handler.hs "$@"
for expression in 'SELECT 1' 'SELECT value FROM records' 'DROP TABLE records' 'INSERT INTO records' 'UPDATE records SET value' 'DELETE FROM records' psql pg_dump pg_restore; do
  handler "example = \"$expression\""
  if bash test/database/check-source.sh Handler.hs > diagnostic 2>&1 || ! grep -Fq "$expression" diagnostic; then
    cat diagnostic >&2
    echo "The source check missed $expression in the example handler." >&2
    exit 1
  fi
done

timeout 300 dist/build/provider-database-operations/provider-database-operations
