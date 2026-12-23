-- This comparison is scoped to the current snapshot. The archive hash
-- protects the inventory itself. Retain no copies of credentials or bodies.
CREATE TABLE handoff.copy_rows (
  provider_id uuid, move_id uuid, relation_name text, key_digest deployment.digest, row_digest deployment.digest NOT NULL,
  PRIMARY KEY (provider_id,move_id,relation_name,key_digest),
  FOREIGN KEY(provider_id,move_id) REFERENCES handoff.moves
);

-- Review this list alongside each migration. A new table cannot silently
-- join the copy or remain behind without a decision and a transfer test.
CREATE VIEW handoff.table_policy(relation_name,transfer) AS VALUES
  ('deployment.accepted_preparations',true),
  ('deployment.access_events',true),
  ('deployment.attempt_inputs',true),
  ('deployment.attempt_plans',true),
  ('deployment.attempts',true),
  ('deployment.change_counters',true),
  ('deployment.changes',true),
  ('deployment.cleanup_holds',true),
  ('deployment.client_requests',true),
  ('deployment.confirmations',true),
  ('deployment.connection_arguments',true),
  ('deployment.delivery_decisions',true),
  ('deployment.delivery_operations',true),
  ('deployment.deployments',true),
  ('deployment.events',true),
  ('deployment.failures',true),
  ('deployment.fulfilments',true),
  ('deployment.generation_revisions',true),
  ('deployment.generations',true),
  ('deployment.health_observations',true),
  ('deployment.hold_explanations',true),
  ('deployment.hold_targets',true),
  ('deployment.holds',true),
  ('deployment.inspections',true),
  ('deployment.messages',true),
  ('deployment.migration_events',true),
  ('deployment.migration_overrides',true),
  ('deployment.move_holds',true),
  ('deployment.operation_dependencies',true),
  ('deployment.operations',true),
  ('deployment.pinned_generations',true),
  ('deployment.plan_inputs',true),
  ('deployment.plans',true),
  ('deployment.preparation_files',true),
  ('deployment.preparations',true),
  ('deployment.previews',true),
  ('deployment.profile_observations',true),
  ('deployment.progress',true),
  ('deployment.project_update_results',true),
  ('deployment.project_updates',true),
  ('deployment.provider_branch_deployment',true),
  ('deployment.provider_project_deployment',true),
  ('deployment.provider_project_manual_notice',true),
  ('deployment.provider_publication',true),
  ('deployment.provider_published_push',true),
  ('deployment.publication_servers',true),
  ('deployment.publications',true),
  ('deployment.reassessments',true),
  ('deployment.repository_holds',true),
  ('deployment.repository_observations',true),
  ('deployment.request_results',true),
  ('deployment.request_sources',true),
  ('deployment.requested_profiles',true),
  ('deployment.requested_servers',true),
  ('deployment.requirement_evidence',true),
  ('deployment.requirements',true),
  ('deployment.retired_records',true),
  ('deployment.review_decisions',true),
  ('deployment.reviews',true),
  ('deployment.scheduled_checks',true),
  ('deployment.selections',true),
  ('deployment.server_observations',true),
  ('deployment.snapshots',true),
  ('deployment.ssh_approvals',true),
  ('deployment.ssh_endpoints',true),
  ('deployment.ssh_host_keys',true),
  ('deployment.ssh_reviews',true),
  ('deployment.step_results',true),
  ('deployment.supersessions',true),
  ('deployment.target_events',true),
  ('deployment.targets',true),
  ('deployment.update_inputs',true),
  ('deployment.update_proposals',true),
  ('deployment.update_requests',true),
  ('deployment.verification_results',true),
  ('deployment.waiting_connections',true),
  ('deployment.webhook_event_push',true),
  ('deployment.webhook_events',true),
  ('handoff.copy_rows',true),
  ('handoff.generations',true),
  ('handoff.installations',true),
  ('handoff.moves',true),
  ('handoff.prepared_inputs',true),
  ('handoff.profile_links',true),
  ('handoff.provider_cancelled_destination',true),
  ('handoff.provider_forwarded_delivery',true),
  ('handoff.receipts',true),
  ('handoff.selections',true),
  ('handoff.starting_files',true),
  ('handoff.steps',true),
  ('handoff.verifications',true),
  ('identity.accounts',true),
  ('identity.connection_periods',true),
  ('identity.connections',true),
  ('identity.credentials',true),
  ('identity.initial_admin_claim',true),
  ('identity.issuers',true),
  ('identity.provider_memberships',true),
  ('identity.sessions',true),
  ('identity.users',true),
  ('identity.workstations',true),
  ('local.authority',false),
  ('local.forwarded_pushes',false),
  ('local.forwarding_queue',false),
  ('local.oauth_states',false),
  ('local.provider_handoff_destination',false),
  ('local.provider_handoff_source',false),
  ('local.provider_key_advice',false),
  ('local.provider_queue_state',false),
  ('local.provider_repository_check',false),
  ('local.provider_ssh_success',false),
  ('local.provider_worker',false),
  ('local.schema_version',false),
  ('local.transfer_credentials',false),
  ('local.webhook_queue_checkout',false),
  ('local.worker_runs',false),
  ('repository.access_grants',true),
  ('repository.configuration',true),
  ('repository.consumers',true),
  ('repository.deliveries',true),
  ('repository.grant_checks',true),
  ('repository.hook_owners',true),
  ('repository.hook_registrations',true),
  ('repository.project_consumers',true),
  ('repository.projects',true),
  ('repository.provider_git_account',true),
  ('repository.providers',true),
  ('repository.pushes',true),
  ('repository.repositories',true),
  ('repository.repository_approvals',true),
  ('repository.repository_inputs',true),
  ('repository.repository_paths',true),
  ('repository.reviewed_projects',true),
  ('repository.revisions',true),
  ('repository.sources',true),
  ('repository.subscriptions',true),
  ('repository.webhooks',true);

CREATE FUNCTION handoff.require_catalogue() RETURNS void LANGUAGE plpgsql AS $$
DECLARE issue text;
BEGIN
  SELECT string_agg(coalesce(actual.relation_name,declared.relation_name),', ') INTO issue
  FROM (
    SELECT n.nspname||'.'||c.relname AS relation_name,
      EXISTS(SELECT FROM pg_index i WHERE i.indrelid=c.oid AND i.indisprimary) AS keyed
    FROM pg_class c JOIN pg_namespace n ON c.relnamespace=n.oid
    WHERE c.relkind IN ('r','p','f','m') AND n.nspname NOT LIKE 'pg_%' AND n.nspname<>'information_schema'
  ) actual FULL JOIN handoff.table_policy declared USING(relation_name)
  WHERE actual.relation_name IS NULL OR declared.relation_name IS NULL OR NOT actual.keyed;
  IF issue IS NOT NULL THEN
    RAISE EXCEPTION 'Check the primary keys and transfer policy for % before copying provider records',issue USING ERRCODE='23514';
  END IF;
  IF (SELECT array_agg(version ORDER BY version) FROM local.schema_version) IS DISTINCT FROM ARRAY[1] THEN
    RAISE EXCEPTION 'Install the same version of the provider database on both servers before copying records';
  END IF;
END $$;

CREATE FUNCTION handoff.inventory() RETURNS TABLE(relation_name text,key_digest bytea,row_digest bytea)
 LANGUAGE plpgsql STABLE SET timezone='UTC' SET datestyle='ISO, YMD' SET bytea_output='hex' AS $$
DECLARE tab record;
BEGIN
  PERFORM handoff.require_catalogue();
  FOR tab IN SELECT policy.relation_name AS name,string_agg(format('r.%I',a.attname),',' ORDER BY k.n) AS keys
    FROM handoff.table_policy policy JOIN pg_index i ON i.indrelid=policy.relation_name::regclass AND i.indisprimary
    CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY k(num,n)
    JOIN pg_attribute a ON a.attrelid=i.indrelid AND a.attnum=k.num
    WHERE policy.transfer AND policy.relation_name<>'handoff.copy_rows'
    GROUP BY policy.relation_name LOOP
    -- Hash every column, including nulls. Report a stable key digest so
    -- descriptions never disclose session keys or other private values.
    RETURN QUERY EXECUTE format(
       'SELECT %L::text,sha256(convert_to(jsonb_build_array(%s)::text,''UTF8'')),sha256(convert_to(to_jsonb(r)::text,''UTF8'')) FROM %s r',
       tab.name,tab.keys,tab.name);
  END LOOP;
END $$;

CREATE FUNCTION handoff.seal(ref text, revision text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); move uuid;
BEGIN
  SELECT m.move_id INTO move FROM provider_move m JOIN provider_handoff_source s USING(handoff_id,reviewed_commit)
    WHERE m.handoff_id=ref AND m.reviewed_commit=revision AND s.phase='preparing' AND s.deadline>clock_timestamp()
      AND EXISTS(SELECT FROM local.authority WHERE provider_id=p AND mode='buffering');
  IF NOT FOUND THEN RETURN false; END IF;
  DELETE FROM handoff.copy_rows WHERE provider_id=p;
  INSERT INTO handoff.copy_rows SELECT p,move,* FROM handoff.inventory();
  RETURN true;
END $$;
CREATE FUNCTION handoff.discrepancy(ref text) RETURNS text LANGUAGE sql STABLE AS $$
 WITH saved AS (
   SELECT s.* FROM handoff.copy_rows s JOIN handoff.moves m ON (m.provider_id,m.id)=(s.provider_id,s.move_id)
   WHERE m.handoff_id=ref AND m.provider_id=repository.provider()
 )
 SELECT relation_name||' key '||encode(key_digest,'hex')||
     CASE WHEN a.row_digest IS NULL THEN ' is missing' WHEN s.row_digest IS NULL THEN ' is unexpected' ELSE ' differs' END
 FROM saved s FULL JOIN handoff.inventory() a USING(relation_name,key_digest)
 WHERE s.row_digest IS DISTINCT FROM a.row_digest ORDER BY relation_name,key_digest LIMIT 1
$$;

-- COPY imports rows which have already passed the source triggers. Avoid
-- creating a second event or incrementing the change counter during import.
-- Foreign keys and constraints remain enabled.
CREATE FUNCTION local.restore_tables(starting boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE tab text; occupied boolean; difference text;
BEGIN
  PERFORM handoff.require_catalogue();
  PERFORM FROM local.provider_handoff_destination d JOIN local.provider_queue_state q USING(singleton)
    WHERE state='closed' AND NOT restored FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'The destination is not waiting for a database restore'; END IF;
  FOR tab IN SELECT relation_name FROM handoff.table_policy WHERE transfer ORDER BY relation_name LOOP
    IF starting THEN
      EXECUTE format('SELECT EXISTS(SELECT FROM %s)',tab) INTO occupied;
      IF occupied THEN RAISE EXCEPTION 'The destination table % already contains data',tab; END IF;
    END IF;
    EXECUTE format('ALTER TABLE %s %s TRIGGER USER',tab,CASE WHEN starting THEN 'DISABLE' ELSE 'ENABLE' END);
  END LOOP;
  IF NOT starting THEN
    SELECT handoff.discrepancy(handoff_id) INTO difference FROM local.provider_handoff_destination;
    IF difference IS NOT NULL THEN RAISE EXCEPTION 'The restored record in %',difference; END IF;
    INSERT INTO local.authority(provider_id,installation_id,ownership_epoch,mode,move_id)
      SELECT m.provider_id,m.destination_installation_id,m.next_epoch-1,'paused',m.id
      FROM handoff.moves m JOIN local.provider_handoff_destination d USING(handoff_id)
      JOIN repository.revisions r ON r.id=m.reviewed_revision_id AND r.commit_hash=d.reviewed_commit
      WHERE m.closed_at IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'Check the restored move and reviewed revision before resuming'; END IF;
    UPDATE local.provider_handoff_destination SET restored=true;
  END IF;
END $$;

-- GitLab can rotate a token between export and cutover. Accept only a
-- newer version of the same connection over the authenticated callback.
-- Verify the old bytes before advancing that one row's expected digest.
CREATE FUNCTION handoff.renew_credentials(payload jsonb) RETURNS integer
 LANGUAGE plpgsql SET timezone='UTC' SET datestyle='ISO, YMD' SET bytea_output='hex' AS $$
DECLARE incoming identity.credentials; prior identity.credentials; renewed integer:=0;
BEGIN
  FOR incoming IN SELECT * FROM jsonb_populate_recordset(NULL::identity.credentials,payload) LOOP
    SELECT * INTO STRICT prior FROM identity.credentials WHERE connection_id=incoming.connection_id FOR UPDATE;
    IF prior.renewal_version>=incoming.renewal_version THEN CONTINUE; END IF;
    UPDATE handoff.copy_rows saved SET row_digest=sha256(convert_to(to_jsonb(incoming)::text,'UTF8'))
      FROM handoff.moves m JOIN local.provider_handoff_destination d USING(handoff_id)
      WHERE (saved.provider_id,saved.move_id)=(m.provider_id,m.id) AND d.restored
        AND saved.relation_name='identity.credentials'
        AND saved.key_digest=sha256(convert_to(jsonb_build_array(prior.connection_id)::text,'UTF8'))
        AND saved.row_digest=sha256(convert_to(to_jsonb(prior)::text,'UTF8'));
    IF NOT FOUND THEN
      RAISE EXCEPTION 'The copied GitLab connection differs. Restore the complete snapshot before taking over.' USING ERRCODE='23514';
    END IF;
    UPDATE identity.credentials SET access_token=incoming.access_token,refresh_token=incoming.refresh_token,
      scopes=incoming.scopes,expires_at=incoming.expires_at,oauth_redirect_uri=incoming.oauth_redirect_uri,
      renewal_version=incoming.renewal_version,created_at=incoming.created_at,updated_at=incoming.updated_at
      WHERE connection_id=prior.connection_id;
    renewed:=renewed+1;
  END LOOP;
  RETURN renewed;
END $$;

-- While intake is closed only the connected administrator can renew
-- access. Compare the copy before opening a new authorisation period.
-- Keep the locks until the updated credential and session are committed.
CREATE FUNCTION handoff.begin_renewal() RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE ref text; move uuid; difference text;
BEGIN
  SELECT m.handoff_id,m.id INTO ref,move FROM handoff.moves m JOIN local.provider_handoff_destination d USING(handoff_id)
    WHERE d.restored AND NOT d.owned AND m.provider_id=repository.provider() FOR UPDATE OF d;
  IF NOT FOUND THEN RETURN NULL; END IF;
  LOCK TABLE identity.connection_periods,identity.credentials,identity.sessions IN SHARE ROW EXCLUSIVE MODE;
  difference:=handoff.discrepancy(ref);
  IF difference IS NOT NULL THEN
    RAISE EXCEPTION 'Could not renew access because %. Restore the complete snapshot first',difference USING ERRCODE='23514';
  END IF;
  RETURN move;
END $$;

CREATE FUNCTION handoff.finish_renewal(move uuid) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO handoff.copy_rows
    SELECT repository.provider(),move,i.* FROM handoff.inventory() i
    WHERE i.relation_name IN ('identity.connection_periods','identity.credentials','identity.sessions')
    ON CONFLICT (provider_id,move_id,relation_name,key_digest) DO UPDATE SET row_digest=excluded.row_digest;
  RETURN true;
END $$;
