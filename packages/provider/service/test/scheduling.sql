-- The connection which enqueued the work has gone away. No session
-- listens for the notification about the completed prerequisite.
SELECT provider_id AS p FROM local.authority \gset
SELECT deployment.stop_attempt(:'p',attempt_id,'succeeded') FROM local.worker_runs WHERE stopped_at IS NULL;
UPDATE deployment.operations SET completed_at=clock_timestamp(),outcome='succeeded' WHERE priority=20;
UPDATE deployment.operations SET eligible_at=now() WHERE priority=40;
SELECT deployment.claim(:'p') AS taken \gset
SELECT deployment.stop_attempt(:'p',:'taken','succeeded');
UPDATE deployment.operations SET completed_at=clock_timestamp(),outcome='succeeded' WHERE priority=40;
INSERT INTO deployment.operations(provider_id,kind,priority,eligible_at) VALUES(:'p','prepare',90,now()+interval '1 hour');
