# Stage 4b request pilot

Run the following command from the repository root on x86-64 Linux
with Bash, Git, tar and Nix with flakes enabled. The checkout must
include commit `f39196f92960a9f35f528cba5c44c1505195e6c0`.

```sh
bash docs/proposals/evidence/stage-4b/run.sh
```

The [runner](run.sh) exports the Stage 4a revision into a temporary
directory. [Nix](test.nix) supplies the pinned toolchain, builds the
clients and runs [the exercise](exercise.sh) using a new PostgreSQL
cluster on a private Unix socket. No existing provider is required.
A successful run prints the schema counts, transaction checks and
resumption results for both clients. Nix can reuse a previous result.

## What the pilot demonstrates

The [schema changes](tables.sql) apply only to the empty test cluster.
They remove the old functions, triggers and client views, fold five
tables into the new design and replace the result keys. The runner
includes the six adapted transfer and recovery functions. The
[fixture](fixture.sql) creates the provider, administrator, active
worker installation, repository and publisher observation.

The [Haskell example](Hostenv/Provider/DB.hs) includes its own tests
so it can pause and cancel internal transactions without adding an
application interface for fault injection. Start with `exercise`
and `replay`. Follow `submit`, `claim`, `record` and `finish` into
the [worked deployment](../../provider-service-database-implementation.md#one-request-from-submission-to-replay).

The library reads the committed result in a second process. The
[CLI fixture](Wuss.hs) substitutes a private socket pair for the
external connection. It runs the CLI's `status --request pilot`
with the original command parser, request client and display code.
The [browser fixture](browser.cjs) runs the packaged application in
Chromium with a simulated session and WebSocket. Both receive the
reader's actual version 1 replies. After the third message each
client must reconnect with cursor 5 and display the saved suffix.

## Findings

The pilot used GHC 9.12.4.20261102, `postgresql-simple` 0.7.0.1 and
PostgreSQL 18.7. The temporary schema contained 132 tables, six
Hostenv functions and no application triggers.

| Exercise | Observed result |
| --- | --- |
| Submit the same request twice, then change the profile | The repeated submission returned the original operation. The changed request conflicted. |
| Remove a required profile row before claim | The attempt and worker rolled back. A repair before rechecking avoided a hold. A persistent fault produced one inspection hold and the next request ran. |
| Race a second claim and force a lock error | The second worker received no claim. Lock contention created no inspection hold. |
| Fail after writing an event or at deferred constraint checking | Both transactions rolled back the event and counter. |
| Confirm before verification | The entire confirmation rolled back. After verification the streamed history reconstructed the confirmed target. |
| Cancel a transaction after closing the attempt | Another connection could neither see the closure nor claim the work. The original claim could still finish. |
| Restart the reader after completion | Repeating the same result found the committed outcome. Changing the message or attempt failed. The CLI and Chromium displayed the six messages once and the final result. |
| Resume a damaged request | A missing row and a replacement naming a different profile both prevented release. Restoring the original profile allowed resumption. |

Separate experiments on the Stage 4a baseline demonstrated why the
new operations need their own database. With the existing ordering
trigger in place a single insert with explicit allocation advanced
the counter from 13 to 15. Removing the trigger alone caused a
membership change to fail because its operation lacked an acceptance
number. The runner exercises the isolated solution.

## Limits

The example implements one successful profile deployment and selected
failure paths. It fixes the provider and revision, simulates Nix and
server observations and assumes one target in the history fold.
The clients replay recorded replies through test transports. A new
reader after commit simulates a lost acknowledgement. It does not
interrupt the connection during PostgreSQL's commit.

The service still needs its private Cabal component, complete task
and event decoders, production error handling, real worker and API
integration, remaining writers, full database checks and move tests.
Keep the fixture's direct SQL, simulated observations and transport
substitutes in the evidence directory. See the
[implementation plan](../../provider-service-database-implementation.md)
for the corresponding production work.
