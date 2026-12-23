\set ON_ERROR_STOP on
CREATE FUNCTION pg_temp.require(ok boolean, detail text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS DISTINCT FROM true THEN RAISE EXCEPTION '%',detail; END IF;
END $$;

-- Force deferred checks before the exception block releases its savepoint.
CREATE FUNCTION pg_temp.reject(statement text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE statement;
    SET CONSTRAINTS ALL IMMEDIATE;
  EXCEPTION WHEN integrity_constraint_violation OR insufficient_privilege THEN RETURN;
  END;
  RAISE EXCEPTION 'PostgreSQL accepted forbidden changes in %',statement;
END $$;

INSERT INTO repository.providers(name) VALUES ('east') RETURNING id AS p \gset
INSERT INTO repository.providers(name) VALUES ('west') RETURNING id AS other \gset
INSERT INTO identity.users(display_name) VALUES ('Operator') RETURNING id AS person \gset
INSERT INTO identity.provider_memberships VALUES (:'p',:'person','admin');
INSERT INTO identity.issuers(base_url,service_type) VALUES ('https://git.example.test','gitlab') RETURNING id AS issuer \gset
INSERT INTO identity.accounts(user_id,issuer_id,external_account_id,username)
VALUES (:'person',:'issuer','1','operator') RETURNING id AS account \gset
INSERT INTO identity.connections(account_id) VALUES (:'account') RETURNING id AS connection \gset
INSERT INTO identity.connection_periods(connection_id) VALUES (:'connection');
SELECT pg_temp.reject(format('INSERT INTO identity.connection_periods(connection_id) VALUES (%L)',:'connection'));
INSERT INTO repository.repositories(issuer_id,external_repository_id) VALUES (:'issuer','10') RETURNING id AS repo \gset
INSERT INTO repository.repository_paths(repository_id,path) VALUES (:'repo','example/shop') RETURNING id AS path \gset
INSERT INTO repository.revisions(repository_id,commit_hash) VALUES (:'repo',repeat('a',40)) RETURNING id AS rev \gset
INSERT INTO deployment.generations(provider_id,store_path,entry_point) VALUES (:'p','/nix/store/first','generated') RETURNING id AS gen \gset
INSERT INTO deployment.generations(provider_id,store_path,entry_point) VALUES (:'other','/nix/store/second','generated') RETURNING id AS foreign_gen \gset
INSERT INTO handoff.installations(provider_id,server_name) VALUES (:'p','node-a') RETURNING id AS worker \gset
INSERT INTO local.authority(provider_id,installation_id,ownership_epoch) VALUES (:'p',:'worker',1);
INSERT INTO repository.consumers(provider_id,kind) VALUES (:'p','provider') RETURNING id AS consumer \gset
INSERT INTO repository.sources(provider_id,consumer_id,repository_id,branch,flake_root)
VALUES (:'p',:'consumer',:'repo','main','.') RETURNING id AS source \gset
INSERT INTO deployment.repository_observations(provider_id,source_id,outcome,branch_revision_id,publisher)
VALUES (:'p',:'source','present',:'rev','service');

SELECT pg_temp.reject(format('INSERT INTO deployment.operations(provider_id,kind) VALUES (%L,''deploy'')',:'p'));
BEGIN;
INSERT INTO deployment.operations(provider_id,kind) VALUES (:'p','deploy') RETURNING id AS op \gset
INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope)
VALUES (:'p',:'op','exact','servers');
INSERT INTO deployment.requested_servers VALUES (:'p',:'op','node-a');
INSERT INTO deployment.pinned_generations VALUES (:'p',:'op',:'gen');
COMMIT;
-- A history trigger rejects any update, even to a valid generation.
-- Test the composite foreign key on a new request as well.
DO $$
DECLARE p uuid; op uuid; other_generation uuid;
BEGIN
  SELECT id INTO STRICT p FROM repository.providers WHERE name='east';
  SELECT id INTO STRICT other_generation FROM deployment.generations WHERE provider_id<>p;
  INSERT INTO deployment.operations(provider_id,kind) VALUES(p,'deploy') RETURNING id INTO op;
  INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope) VALUES(p,op,'exact','fleet');
  INSERT INTO deployment.pinned_generations VALUES(p,op,other_generation);
  RAISE EXCEPTION 'A new deployment could pin another provider''s generation';
EXCEPTION WHEN foreign_key_violation THEN NULL;
END $$;
SELECT pg_temp.reject(format('UPDATE deployment.pinned_generations SET generation_id=%L WHERE deployment_id=%L',:'foreign_gen',:'op'));
SELECT pg_temp.reject(format('DELETE FROM deployment.requested_servers WHERE deployment_id=%L',:'op'));
SELECT pg_temp.reject(format('INSERT INTO deployment.requested_profiles VALUES (%L,%L,''shop'',NULL)',:'p',:'op'));
SELECT pg_temp.reject(format('DELETE FROM deployment.generations WHERE id=%L',:'gen'));
INSERT INTO deployment.attempts(provider_id,operation_id,installation_id,attempt_number)
VALUES (:'p',:'op',:'worker',1) RETURNING id AS attempt \gset
SELECT pg_temp.reject(format('INSERT INTO deployment.attempts(provider_id,operation_id,installation_id,attempt_number) VALUES (%L,%L,%L,1)',:'p',:'op',:'worker'));
INSERT INTO deployment.plans(provider_id,deployment_id,generation_id,provider_revision_id,plan_number,reason)
VALUES (:'p',:'op',:'gen',:'rev',1,'Initial plan') RETURNING id AS plan \gset
INSERT INTO deployment.attempt_plans VALUES (:'p',:'attempt',:'plan');
INSERT INTO deployment.targets(provider_id,plan_id,server_name,profile_name,action,expected_store_path)
VALUES (:'p',:'plan','node-a','shop','install','/nix/store/shop') RETURNING id AS target \gset
INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject)
VALUES (:'p',:'target',1,'activation','shop') RETURNING id AS activation \gset
INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject)
VALUES (:'p',:'target',2,'dns','shop.example.test') RETURNING id AS dns \gset
SELECT deployment.record_event(:'p',:'op',1,'succeeded') AS activated \gset
INSERT INTO deployment.target_events VALUES (:'p',:'activated',:'target',1,'succeeded');
INSERT INTO deployment.requirement_evidence(provider_id,requirement_id,event_id) VALUES (:'p',:'activation',:'activated');
SELECT deployment.record_event(:'p',:'op',1,'failed') AS failure \gset
INSERT INTO deployment.target_events VALUES (:'p',:'failure',:'target',2,'failed');
SELECT pg_temp.reject(format('INSERT INTO deployment.requirement_evidence(provider_id,requirement_id,event_id) VALUES (%L,%L,%L)',:'p',:'dns',:'failure'));
SELECT deployment.record_event(:'p',:'op',1,'confirmed') AS confirmation \gset
INSERT INTO deployment.target_events VALUES (:'p',:'confirmation',:'target',NULL,'confirmed');
SELECT pg_temp.reject(format('INSERT INTO deployment.confirmations(provider_id,target_id,event_id) VALUES (%L,%L,%L)',:'p',:'target',:'confirmation'));
SELECT deployment.record_event(:'p',:'op',1,'succeeded') AS published \gset
INSERT INTO deployment.target_events VALUES (:'p',:'published',:'target',2,'succeeded');
INSERT INTO deployment.requirement_evidence(provider_id,requirement_id,event_id) VALUES (:'p',:'dns',:'published');
\ir integrity.sql
SELECT pg_temp.require(count(*)=1,'Expected one confirmed profile') FROM deployment.confirmed_profiles;
SELECT pg_temp.reject('UPDATE deployment.plans SET reason=''changed''');
SELECT pg_temp.reject('DELETE FROM deployment.events');
SELECT pg_temp.reject('DELETE FROM deployment.confirmations');
UPDATE deployment.attempts SET finished_at=now(),outcome='succeeded' WHERE id=:'attempt';
UPDATE deployment.operations SET completed_at=now(),outcome='succeeded' WHERE id=:'op';
SELECT pg_temp.reject('UPDATE deployment.operations SET outcome=''failed''');
INSERT INTO deployment.operations(provider_id,kind,priority) VALUES (:'p','check',30) RETURNING id AS waiting \gset
INSERT INTO deployment.operations(provider_id,kind,priority,eligible_at) VALUES (:'p','check',40,now()+interval '1 day') RETURNING id AS later \gset
INSERT INTO deployment.operation_dependencies VALUES (:'p',:'waiting',:'later');
SELECT pg_temp.reject(format('INSERT INTO deployment.operation_dependencies VALUES (%L,%L,%L)',:'p',:'later',:'waiting'));
INSERT INTO deployment.operations(provider_id,kind,priority) VALUES (:'p','prepare',20) RETURNING id AS ready \gset
INSERT INTO deployment.client_requests(provider_id,operation_id,user_id,public_request_id,submitted_revision_id,request_digest)
VALUES (:'p',:'ready',:'person','eligible',:'rev',sha256('request'));
INSERT INTO deployment.operations(provider_id,kind,priority) VALUES (:'p','prepare',10);
SELECT pg_temp.require(count(*)=0,'A new installation must not allow changes') FROM deployment.eligible_operations WHERE kind='prepare';
UPDATE local.authority SET mode='active';
INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES (:'p',:'ready','operator'),(:'p',:'ready','repository');
SELECT deployment.record_event(:'p',:'ready',NULL,'released') AS released \gset
UPDATE deployment.holds SET released_at=now(),resolution_event_id=:'released' WHERE reason='repository';
SELECT pg_temp.require(count(*)=0,'An unrelated pause must survive a release') FROM deployment.eligible_operations WHERE id=:'ready';
UPDATE deployment.holds SET released_at=now(),resolution_event_id=:'released' WHERE reason='operator';
SELECT pg_temp.require(count(*)=2,'Only the two preparations are ready') FROM deployment.eligible_operations;
