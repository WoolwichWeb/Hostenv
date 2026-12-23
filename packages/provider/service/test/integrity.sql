-- Keep acceptance and confirmation times identical. The order visible
-- after commit decides whether these two requests can share the work.
CREATE FUNCTION pg_temp.request_profile(p uuid, g uuid, rev uuid, checks text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE op uuid; plan uuid; target uuid; requirement uuid;
BEGIN
  INSERT INTO deployment.operations(provider_id,kind,accepted_at) VALUES(p,'deploy','2026-01-01') RETURNING id INTO op;
  INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope,verification_policy)
    VALUES(p,op,'exact','servers',checks);
  INSERT INTO deployment.requested_servers VALUES(p,op,'node-a');
  INSERT INTO deployment.pinned_generations VALUES(p,op,g);
  plan:=deployment.new_plan(p,op,g,rev,NULL);
  INSERT INTO deployment.targets(provider_id,plan_id,server_name,profile_name,action,expected_store_path)
    VALUES(p,plan,'node-a','shop','install','/nix/store/shop') RETURNING id INTO target;
  INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject)
    VALUES(p,target,1,'activation','shop') RETURNING id INTO requirement;
  RETURN requirement;
END $$;
SELECT pg_temp.request_profile(:'p',:'gen',:'rev','required') AS overlap \gset
SELECT pg_temp.request_profile(:'p',:'gen',:'rev','stricter') AS strict \gset
SELECT pg_temp.reject(format('INSERT INTO deployment.fulfilments VALUES(%L,%L,%L)',:'p',:'overlap',:'target'));
SELECT deployment.record_event(:'p',:'op',1,'confirmed') AS done \gset
INSERT INTO deployment.target_events VALUES (:'p',:'done',:'target',NULL,'confirmed');
INSERT INTO deployment.confirmations(provider_id,target_id,event_id,confirmed_at)
  VALUES (:'p',:'target',:'done','2026-01-01') RETURNING id AS confirmed \gset
SELECT pg_temp.reject(format('INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject)
  VALUES(%L,%L,3,''verification'',''extra health check'')',:'p',:'target'));
INSERT INTO deployment.fulfilments VALUES(:'p',:'overlap',:'confirmed');
SELECT pg_temp.reject(format('INSERT INTO deployment.fulfilments VALUES(%L,%L,%L)',:'p',:'strict',:'confirmed'));
SELECT pg_temp.request_profile(:'p',:'gen',:'rev','required') AS redeploy \gset
SELECT pg_temp.reject(format('INSERT INTO deployment.fulfilments VALUES(%L,%L,%L)',:'p',:'redeploy',:'confirmed'));

-- An at_revision request acquires one pin. A later placement may only
-- change the generation of a deployment attached to an automatic push.
INSERT INTO deployment.generations(provider_id,store_path,entry_point) VALUES (:'p','/nix/store/changed','generated') RETURNING id AS moved \gset
INSERT INTO repository.revisions(repository_id,commit_hash) VALUES (:'repo',repeat('c',40)) RETURNING id AS changed \gset
BEGIN;
INSERT INTO deployment.operations(provider_id,kind) VALUES (:'p','deploy') RETURNING id AS fixed \gset
INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,reviewed_revision_id,scope)
  VALUES(:'p',:'fixed','at_revision',:'rev','fleet');
SELECT deployment.new_plan(:'p',:'fixed',:'gen',:'rev',NULL);
COMMIT;
SELECT pg_temp.reject(format('SELECT deployment.new_plan(%L,%L,%L,%L,NULL)',:'p',:'fixed',:'moved',:'changed'));
SELECT pg_temp.reject(format('SELECT deployment.new_plan(%L,%L,%L,%L,NULL)',:'p',:'op',:'moved',:'changed'));
SELECT pg_temp.reject(format('UPDATE deployment.pinned_generations SET generation_id=%L WHERE deployment_id=%L',:'moved',:'fixed'));
SELECT pg_temp.reject(format('WITH op AS (INSERT INTO deployment.operations(provider_id,kind) VALUES (%L,''deploy'') RETURNING *)
  INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope) SELECT provider_id,id,''exact'',''fleet'' FROM op',:'p'));
SELECT pg_temp.reject(format('WITH op AS (INSERT INTO deployment.operations(provider_id,kind) VALUES (%L,''deploy'') RETURNING *),
  client AS (INSERT INTO deployment.client_requests(provider_id,operation_id,user_id,public_request_id,submitted_revision_id,request_digest) SELECT provider_id,id,%L,''out-of-scope'',%L,sha256(''digest'') FROM op)
  INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,reviewed_revision_id,scope)
    SELECT provider_id,id,''at_revision'',%L,''project'' FROM op',:'p',:'person',:'rev',:'rev'));

INSERT INTO repository.webhooks(provider_id,repository_id,external_hook_id,endpoint,secret_reference)
  VALUES(:'p',:'repo','hook','https://hosting.example.test/webhook/provider','fixture') RETURNING id AS hook \gset
INSERT INTO repository.subscriptions(provider_id,webhook_id,consumer_id,event_type,ref,purpose,automatic)
  VALUES(:'p',:'hook',:'consumer','push','refs/heads/main','provider',true) RETURNING id AS sub \gset
INSERT INTO repository.deliveries(provider_id,webhook_id,external_delivery_id,event_type)
  VALUES(:'p',:'hook','change-1','push') RETURNING id AS delivery \gset
INSERT INTO repository.pushes VALUES(:'p',:'delivery','refs/heads/main',NULL,:'rev');
BEGIN;
INSERT INTO deployment.operations(provider_id,kind) VALUES(:'p','deploy') RETURNING id AS auto \gset
INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope) VALUES(:'p',:'auto','compatible','fleet');
INSERT INTO deployment.delivery_operations VALUES(:'p',:'delivery',:'sub',:'auto');
SELECT deployment.new_plan(:'p',:'auto',:'gen',:'rev',NULL);
SELECT deployment.new_plan(:'p',:'auto',:'moved',:'changed',NULL);
COMMIT;
SELECT pg_temp.require(count(DISTINCT pl.generation_id)=2 AND count(DISTINCT d.delivery_id)=1,'Lost the earlier placement or changed the push')
  FROM deployment.plans pl JOIN deployment.delivery_operations d ON d.operation_id=pl.deployment_id WHERE d.operation_id=:'auto';

-- No edit or deletion can change a past decision, even for the database
-- owner. Optional diagnostic text may be discarded independently.
INSERT INTO deployment.failures VALUES(:'p',:'failure','dns','Record missing','{"detail":"temporary"}',true,'Retry DNS.');
UPDATE deployment.failures SET diagnostic=NULL;
SELECT pg_temp.require(count(*)=1,'Discarding the diagnostic changed the confirmation') FROM deployment.confirmed_profiles;
INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES(:'p',:'auto','review') RETURNING id AS h \gset
INSERT INTO deployment.reviews(provider_id,hold_id,subject_digest) VALUES(:'p',:'h',sha256('fixture')) RETURNING id AS review \gset
INSERT INTO deployment.review_decisions(provider_id,review_id,user_id,decision) VALUES(:'p',:'review',:'person','reject');
DO $$
DECLARE history text;
BEGIN
  FOREACH history IN ARRAY ARRAY['review_decisions','events','plans','confirmations'] LOOP
    PERFORM pg_temp.reject(format('UPDATE deployment.%I SET provider_id=provider_id',history));
    PERFORM pg_temp.reject(format('DELETE FROM deployment.%I',history));
  END LOOP;
END $$;
SELECT pg_temp.reject(format('DELETE FROM identity.users WHERE id=%L',:'person'));

INSERT INTO repository.projects(provider_id,organisation,name) VALUES(:'p','example','shop') RETURNING id AS project \gset
INSERT INTO deployment.operations(provider_id,kind) VALUES(:'p','update') RETURNING id AS update_id \gset
INSERT INTO deployment.project_updates VALUES(:'p',:'update_id',:'project',:'rev');
INSERT INTO deployment.attempts(provider_id,operation_id,installation_id,attempt_number,finished_at,outcome)
  VALUES(:'p',:'update_id',:'worker',1,clock_timestamp(),'failed') RETURNING id AS update_run \gset
INSERT INTO deployment.project_update_results VALUES(:'p',:'update_run',:'project',:'rev',NULL,'failed','Cannot evaluate the application.');
UPDATE repository.projects SET retired_at=clock_timestamp() WHERE id=:'project';
SELECT pg_temp.require(count(*)=1,'Retirement lost a project result') FROM deployment.project_update_results WHERE project_id=:'project';
UPDATE deployment.operations SET completed_at=clock_timestamp(),outcome='cancelled' WHERE id<>:'op' AND outcome IS NULL;

-- Provider-specific references and natural keys include the provider,
-- even on tables currently populated by just one installation.
DO $$
DECLARE problem text;
BEGIN
 SELECT string_agg(i.indexrelid::regclass::text,', ') INTO problem
 FROM pg_index i JOIN pg_attribute a ON a.attrelid=i.indrelid AND a.attname='provider_id'
 JOIN handoff.table_policy t ON i.indrelid=t.relation_name::regclass
 WHERE i.indisunique AND i.indkey[0]<>a.attnum;
 IF problem IS NOT NULL THEN RAISE EXCEPTION 'Put provider_id first in the unique keys for %',problem; END IF;
 SELECT string_agg(c.conname,', ') INTO problem FROM pg_constraint c
 JOIN pg_attribute parent ON parent.attrelid=c.confrelid AND parent.attname='provider_id'
 LEFT JOIN pg_attribute child ON child.attrelid=c.conrelid AND child.attname='provider_id'
 WHERE c.contype='f' AND (c.confkey[1]<>parent.attnum OR c.conkey[1] IS DISTINCT FROM child.attnum);
 IF problem IS NOT NULL THEN RAISE EXCEPTION 'Carry provider_id through the foreign keys for %',problem; END IF;
END $$;
