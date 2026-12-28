-- This comparison is scoped to the current snapshot. The archive hash
-- protects the inventory itself. Retain no copies of credentials or bodies.
CREATE TABLE handoff.copy_rows (
  provider_id uuid, move_id uuid, relation_name text, key_digest deployment.digest, row_digest deployment.digest NOT NULL,
  PRIMARY KEY (provider_id,move_id,relation_name,key_digest),
  FOREIGN KEY(provider_id,move_id) REFERENCES handoff.moves
);

-- Review this list when changing the schema. A new table cannot silently
-- join the copy or remain behind without a decision and a transfer test.
CREATE VIEW handoff.table_policy(relation_name,transfer) AS VALUES
  ('deployment.access_events',true),
  ('deployment.attempt_inputs',true),
  ('deployment.attempt_plans',true),
  ('deployment.attempts',true),
  ('deployment.change_counters',true),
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
  IF (SELECT array_agg(version ORDER BY version) FROM local.schema_version) IS DISTINCT FROM ARRAY[2] THEN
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
CREATE FUNCTION handoff.discrepancy(ref text) RETURNS text LANGUAGE sql STABLE AS $$
 WITH saved AS (
   SELECT s.* FROM handoff.copy_rows s JOIN handoff.moves m ON (m.provider_id,m.id)=(s.provider_id,s.move_id)
   WHERE m.handoff_id=ref AND m.provider_id=(SELECT provider_id FROM repository.configuration)
 )
 SELECT relation_name||' key '||encode(key_digest,'hex')||
     CASE WHEN a.row_digest IS NULL THEN ' is missing' WHEN s.row_digest IS NULL THEN ' is unexpected' ELSE ' differs' END
 FROM saved s FULL JOIN handoff.inventory() a USING(relation_name,key_digest)
 WHERE s.row_digest IS DISTINCT FROM a.row_digest ORDER BY relation_name,key_digest LIMIT 1
$$;
CREATE FUNCTION local.restore_tables(starting boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE tab text; occupied boolean; difference text;
BEGIN
  PERFORM handoff.require_catalogue();
  PERFORM FROM local.provider_handoff_destination d JOIN local.provider_queue_state q USING(singleton)
    WHERE state='closed' AND NOT restored FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'The destination is not waiting for a database restore'; END IF;
  IF starting THEN
    FOR tab IN SELECT relation_name FROM handoff.table_policy WHERE transfer ORDER BY relation_name LOOP
      EXECUTE format('SELECT EXISTS(SELECT FROM %s)',tab) INTO occupied;
      IF occupied THEN RAISE EXCEPTION 'The destination table % already contains data',tab; END IF;
    END LOOP;
  ELSE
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
-- Restore the complete database and close the queue in one transaction.
-- A backup cannot establish ownership after a transfer.
CREATE FUNCTION local.pause_restore() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM handoff.require_catalogue();
  UPDATE local.provider_queue_state SET state='closed' WHERE state='open';
  IF NOT FOUND THEN RAISE EXCEPTION 'Resolve the recorded move with the other installation before resuming this backup.'; END IF;
  UPDATE local.authority SET mode='paused' WHERE mode='active' AND move_id IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'This backup has no active owner. Check the latest ownership receipt.'; END IF;
  UPDATE local.provider_worker SET publisher=NULL,revision='',checked_at=NULL,check_requested=true,
    recheck_at=NULL,local_since=clock_timestamp();
END $$;

-- The operator supplies the original checkout binding and the last known
-- epoch, having checked that no other installation can still publish.
CREATE FUNCTION local.resume_restore(binding text, root text, epoch bigint) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=(SELECT provider_id FROM repository.configuration);
BEGIN
  PERFORM FROM local.provider_queue_state WHERE state='closed' FOR UPDATE;
  IF NOT FOUND OR NOT EXISTS (SELECT FROM local.webhook_queue_checkout
        WHERE installation_id=binding AND checkout_path=root) THEN RETURN false; END IF;
  UPDATE local.authority a SET mode='active'
    WHERE a.provider_id=p AND a.mode='paused' AND a.move_id IS NULL AND a.ownership_epoch=epoch
    AND NOT EXISTS (SELECT FROM handoff.receipts r WHERE r.provider_id=p AND r.ownership_epoch>epoch)
    AND NOT EXISTS (SELECT FROM handoff.moves m WHERE m.provider_id=p AND m.closed_at IS NULL);
  IF NOT FOUND THEN RETURN false; END IF;
  UPDATE local.provider_queue_state SET state='open';
  INSERT INTO deployment.change_counters AS c (provider_id,last_number) VALUES(p,1)
    ON CONFLICT (provider_id) DO UPDATE SET last_number=c.last_number+1;
  RETURN true;
END $$;
