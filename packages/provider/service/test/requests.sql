\set ON_ERROR_STOP on
CREATE FUNCTION pg_temp.require(ok boolean, detail text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS DISTINCT FROM true THEN RAISE EXCEPTION '%',detail; END IF;
END $$;
SELECT pg_temp.require(local.initialise('https://git.example.test/org/provider','main','git.example.test','node-a'),'Could not initialise the database');
INSERT INTO users(gitlab_host,gitlab_user_id,name,username,role) VALUES
 ('git.example.test',1,'Ada','ada','admin'),('git.example.test',2,'Tom','tom','admin');
SELECT pg_temp.require(NOT local.initialise('https://git.example.test/org/provider','main','git.example.test','node-a'),
  'Repeated installation replaced existing records');
SELECT pg_temp.require(count(*)=2,'A user disappeared after installation') FROM users;
UPDATE users SET role='user' WHERE username='tom';
UPDATE users SET role='admin' WHERE username='tom';
SELECT pg_temp.require(count(*)=3 AND count(*) FILTER (WHERE role='user')=1,'A change of role overwrote the previous decision')
 FROM deployment.access_events WHERE user_id=(SELECT id FROM identity.users WHERE display_name='Tom');
CREATE FUNCTION pg_temp.submit(key text,owner_id integer,task jsonb,store text DEFAULT NULL) RETURNS boolean LANGUAGE sql AS $$
 SELECT deployment.submit(key,owner_id,'https://git.example.test/org/provider','main',repeat('a',40),task,store)
$$;
\set task '{"tag":"Deploy","contents":["saved-hostenv-provider",{"tag":"Server","contents":"node-a"}]}'
SELECT pg_temp.require(pg_temp.submit('one',1,:'task','/nix/store/saved-hostenv-provider'),'Rejected initial submission');
DO $$
BEGIN
  INSERT INTO deployment.requested_servers SELECT provider_id,operation_id,'node-b'
    FROM deployment.client_requests WHERE public_request_id='one';
  RAISE EXCEPTION 'A second server could be added after the client authorised only node-a';
EXCEPTION WHEN check_violation THEN NULL;
END $$;
SELECT pg_temp.require(pg_temp.submit('one',1,:'task'),'Did not find the committed request after losing the reply');
SELECT pg_temp.require(NOT pg_temp.submit('one',2,:'task'),'Reused another account’s request');
SELECT pg_temp.require(NOT pg_temp.submit('one',1,'{"tag":"Prepare"}'),'Reused a request with a changed task');
SELECT pg_temp.require(count(*)=1 AND bool_and(task=:'task'::jsonb),'Lost the original task or repeated the request') FROM provider_request;
SELECT pg_temp.require(pg_temp.submit('two',1,:'task','/nix/store/saved-hostenv-provider'),'Rejected a new request for the same deployment');
DO $$
DECLARE task_doc jsonb;
BEGIN
 FOR task_doc IN SELECT value FROM jsonb_array_elements('[
  {"tag":"Prepare"},{"tag":"Preview","contents":{"tag":"Environment","contents":["shop",null]}},
  {"tag":"PrepareReview","contents":{"tag":"Fleet"}},
  {"tag":"PrepareReview","contents":{"tag":"Server","contents":"node-b"}},
  {"tag":"PrepareReview","contents":{"tag":"Environment","contents":["shop","node-a"]}},
  {"tag":"Deploy","contents":[null,{"tag":"Fleet"}]},
  {"tag":"Deploy","contents":[null,{"tag":"Environment","contents":["shop","node-a"]}]},
  {"tag":"Update","contents":[true,["z","a"]]}, {"tag":"Update","contents":[false,[]]}]') LOOP
  PERFORM pg_temp.submit(task_doc::text,1,task_doc);
  PERFORM pg_temp.require((SELECT task FROM provider_request WHERE id=task_doc::text)=task_doc,'Unexpected request '||task_doc::text);
 END LOOP;
END $$;
INSERT INTO provider_request_output(request,message) VALUES('one','First'),('one','Second');
SELECT pg_temp.require(array_agg(message ORDER BY sequence)=ARRAY['First','Second'],'Missing or out of order messages') FROM provider_request_output;
UPDATE provider_request SET pause='Check cleanup',pending_ssh='[["node-a","user@example.test",["-p","22"]]]' WHERE id='one';
SELECT pg_temp.require(pause='Check cleanup' AND pending_ssh='[["node-a","user@example.test",["-p","22"]]]','Lost a hold') FROM provider_request WHERE id='one';
UPDATE provider_request SET pause=NULL WHERE id='one';
SELECT pg_temp.require(pause IS NULL AND pending_ssh IS NOT NULL,'Releasing one hold released another') FROM provider_request WHERE id='one';
UPDATE provider_request SET pending_ssh=NULL,success=TRUE,result='Done' WHERE id='one';
SELECT pg_temp.require(success AND result='Done' AND pending_ssh IS NULL,'Lost the result') FROM provider_request WHERE id='one';

UPDATE local.authority SET mode='active';
INSERT INTO provider_worker(singleton) VALUES(true);
UPDATE provider_worker SET checked_at=now(),publisher='service',revision=repeat('a',40);
SELECT pg_temp.require(NOT resuming,'Expected a first attempt') FROM deployment.claim_client();
SELECT id AS run FROM provider_attempt WHERE request_id='two' \gset
SELECT pg_temp.require(deployment.progress_event(:run,
  '{"tag":"DeploymentPlanned","contents":["/nix/store/saved-hostenv-provider",null,[{"serverName":"node-a","profileName":"system"},{"serverName":"node-a","profileName":"shop"}]]}',
  '["/nix/store/system","/nix/store/shop"]',null),'Could not record a plan');
SELECT deployment.progress_event(:run,'{"tag":"DeploymentStarted"}',null,3);
SELECT deployment.progress_event(:run,'{"tag":"ProfileInspected","contents":[{"serverName":"node-a","profileName":"system"},null]}',null,null);
SELECT deployment.progress_event(:run,'{"tag":"ActivationStarted","contents":{"serverName":"node-a","profileName":"system"}}',null,null);
SELECT deployment.progress_event(:run,'{"tag":"Activated","contents":{"serverName":"node-a","profileName":"system"}}',null,null);
SELECT deployment.progress_event(:run,'{"tag":"VerificationFinished","contents":[{"serverName":"node-a","profileName":"system"},{"tag":"NoChecksRequired"}]}',null,null);
SELECT deployment.progress_event(:run,'{"tag":"TargetConfirmed","contents":{"serverName":"node-a","profileName":"system"}}',null,null);
SELECT deployment.progress_event(:run,'{"tag":"Activated","contents":{"serverName":"node-a","profileName":"shop"}}',null,null);
SELECT deployment.progress_event(:run,'{"tag":"VerificationFinished","contents":[{"serverName":"node-a","profileName":"shop"},{"tag":"ChecksPassed"}]}',null,null);
SELECT deployment.progress_event(:run,'{"tag":"TargetFailed","contents":[{"serverName":"node-a","profileName":"shop"},{"tag":"Failure","contents":["Dns","Failed to update DNS"]}]}',null,null);
SELECT pg_temp.require(count(*)=10 AND count(DISTINCT event)=10,'Lost a progress event') FROM provider_progress;
SELECT pg_temp.require(count(*)=1 AND bool_and(profile_name='system'),'Confirmed an incomplete deployment') FROM deployment.confirmed_profiles;
SELECT pg_temp.require(failure='Failed to update DNS' AND confirmed_generation IS NULL,'Lost a DNS failure') FROM deployment.server_status WHERE profile_name='shop';
SELECT pg_temp.require(deployment.recover_claims()=1,'Expected one interrupted claim');

INSERT INTO local.schema_version(version) VALUES(1);
-- Record a separate deployment while the earlier pinned request still
-- has an outstanding application on the original generation.
SELECT pg_temp.require(pg_temp.submit('move',1,'{"tag":"Deploy","contents":[null,{"tag":"Fleet"}]}'),'Move submission failed');
UPDATE deployment.operations SET priority=99 WHERE id=(SELECT operation_id FROM provider_request WHERE id='move');
SELECT pg_temp.require(NOT resuming,'Unexpected move retry') FROM deployment.claim_client();
INSERT INTO provider_handoff_source(handoff_id,provider_url,provider_branch,source_node,destination_node,base_commit,
  reviewed_commit,deadline,phase,token_hash,ownership_proof)
 VALUES('move-1','https://git.example.test/org/provider','main','node-a','node-b',repeat('a',40),repeat('a',40),now()+interval '1 hour','preparing',repeat('1',64),'fixture');
INSERT INTO provider_move(handoff_id,reviewed_commit,source_node,destination_node,request_id,generations,evidence)
 VALUES ('move-1',repeat('a',40),'node-a','node-b','move',
   '{"numbered":[[3,"/nix/store/saved-hostenv-provider"],[1,"/nix/store/v1"]],"selected":3,"proposed":"/nix/store/second-hostenv-provider",
     "preparations":[{"store":"/nix/store/review-hostenv-provider","selected":"/nix/store/v1","inputs":"/nix/store/inputs"}],
     "required":["/nix/store/v1"],"starting":[["state.json","hash"],["flake.lock",null]]}',repeat('a',64));
UPDATE provider_queue_state SET state='buffering';
SELECT pg_temp.require(NOT EXISTS(SELECT FROM local.worker_runs WHERE stopped_at IS NULL),'Did not stop the source claim');
SELECT pg_temp.require(deployment.claim(repository.provider()) IS NULL,'A paused source started working');
UPDATE provider_request SET pause='Review the stopped deployment',pending_ssh='[["node-a","ssh@example.test",["-p","22"]]]' WHERE id='two';
INSERT INTO projects(org,project,git_host,repo_id,repo_url,repo_path,flake_input)
 VALUES('example','shop','git.example.test',40,'https://git.example.test/example/shop','example/shop','example__shop');
INSERT INTO webhook_events(project_id,move_review_generation,cancelled_destination,waiting_for_cleanup,waiting_for_host_key,ssh_hold_id)
 SELECT id,1,'node-c',true,true,deployment.wait_for_keys(NULL,0,NULL,'[["node-a","operator@example.test",[]]]') FROM projects;
\ir transfer.sql
SELECT pg_temp.require(handoff.seal('move-1',repeat('a',40)),'Could not seal the paused queue');
SELECT pg_temp.require(handoff.discrepancy('move-1') IS NULL,'Identical records differed');
SELECT pg_temp.require(NOT EXISTS(SELECT FROM handoff.copy_rows WHERE relation_name LIKE 'local.%'),'Copied local records');
DO $$
DECLARE change text;
BEGIN
 FOREACH change IN ARRAY ARRAY['ssh_hold_id=NULL','waiting_for_cleanup=false','move_review_generation=NULL',
                     'move_review_generation=2','cancelled_destination=NULL','cancelled_destination=''node-d'''] LOOP
   BEGIN
     EXECUTE 'UPDATE webhook_events SET '||change;
     PERFORM pg_temp.require(handoff.discrepancy('move-1') LIKE 'deployment.% key %','Missed '||change);
     RAISE SQLSTATE 'ZX001';
   EXCEPTION WHEN SQLSTATE 'ZX001' THEN NULL; END;
 END LOOP;
 BEGIN
   CREATE TABLE deployment.unclassified(id uuid PRIMARY KEY);
   PERFORM handoff.require_catalogue();
   RAISE EXCEPTION 'An unclassified table passed the transfer check';
 EXCEPTION WHEN check_violation THEN NULL; END;
END $$;
BEGIN;
ALTER TABLE deployment.hold_explanations DISABLE TRIGGER USER;
DELETE FROM deployment.hold_explanations WHERE explanation='Review the stopped deployment';
SELECT pg_temp.require(handoff.discrepancy('move-1') LIKE 'deployment.hold_explanations key % is missing','Missed the request pause');
ROLLBACK;
BEGIN;
ALTER TABLE deployment.ssh_reviews DISABLE TRIGGER USER;
DELETE FROM deployment.ssh_reviews s WHERE NOT EXISTS (
 SELECT FROM deployment.review_decisions d WHERE (d.provider_id,d.review_id)=(s.provider_id,s.review_id));
SELECT pg_temp.require(handoff.discrepancy('move-1') LIKE 'deployment.ssh_reviews key % is missing','Missed the pending SSH comparison');
ROLLBACK;
