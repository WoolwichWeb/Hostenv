SELECT handoff.require_catalogue();
SELECT count(*)=132 AS tables_ok FROM handoff.table_policy \gset
SELECT count(*)=0 AS triggers_ok FROM pg_trigger WHERE NOT tgisinternal \gset
SELECT count(*)=6 AS functions_ok FROM pg_proc p
 WHERE pronamespace::regnamespace::text IN ('public','deployment','identity','local','handoff','repository')
 AND NOT EXISTS(SELECT FROM pg_depend WHERE classid='pg_proc'::regclass AND objid=p.oid AND deptype='e') \gset
SELECT :'tables_ok'::boolean AND :'triggers_ok'::boolean AND :'functions_ok'::boolean AS expected \gset
\if :expected
\echo Checked 132 tables, six functions and zero application triggers.
\else
DO $$ BEGIN RAISE EXCEPTION 'Check the table, function and trigger counts in the disposable database'; END $$;
\endif

INSERT INTO repository.providers(name) VALUES('p') RETURNING id AS p \gset
INSERT INTO handoff.installations(provider_id,server_name) VALUES(:'p','test') RETURNING id AS worker \gset
INSERT INTO repository.consumers(provider_id,kind) VALUES(:'p','provider') RETURNING id AS c \gset
INSERT INTO identity.users(display_name) VALUES('Operator') RETURNING id AS usr \gset
INSERT INTO identity.issuers(base_url,service_type) VALUES('https://git.example.test','gitlab') RETURNING id AS issuer \gset
INSERT INTO identity.accounts(user_id,issuer_id,external_account_id,username) VALUES(:'usr',:'issuer','1','one') RETURNING id AS acc \gset
INSERT INTO identity.provider_memberships VALUES (:'p',:'usr','admin');
INSERT INTO repository.repositories(issuer_id,external_repository_id) VALUES (:'issuer','1') RETURNING id AS repo \gset
INSERT INTO repository.sources(provider_id,consumer_id,repository_id,branch,flake_root,clone_url)
  VALUES(:'p',:'c',:'repo','main','.','https://git.example.test/org/provider') RETURNING id AS source \gset
INSERT INTO repository.revisions(repository_id,commit_hash) VALUES(:'repo',repeat('a',40)) RETURNING id AS rev \gset
INSERT INTO repository.configuration(provider_id,consumer_id,provider_url,provider_branch,git_host) VALUES (:'p',:'c','https://git.example.test/org/provider','main','git.example.test');
INSERT INTO local.authority(provider_id,installation_id,ownership_epoch,mode) VALUES(:'p',:'worker',1,'active');
INSERT INTO local.provider_queue_state(state) VALUES('open');
INSERT INTO local.provider_worker(singleton) VALUES(true);
INSERT INTO deployment.repository_observations (provider_id,source_id,outcome,branch_revision_id,publisher)
  VALUES (:'p',:'source','present',:'rev','service');
