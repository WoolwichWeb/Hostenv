-- Validate the final shape at commit. Lock the operation before changing
-- its restrictions, since two clients can otherwise each see a valid set.
CREATE FUNCTION deployment.lock_request() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE op uuid;
BEGIN
  IF TG_TABLE_NAME IN ('requested_servers','requested_profiles','pinned_generations','migration_overrides')
    THEN op:=NEW.deployment_id; ELSE op:=NEW.operation_id; END IF;
  PERFORM FROM deployment.operations WHERE provider_id=NEW.provider_id AND id=op FOR NO KEY UPDATE;
  -- The submission can contain several servers. Once accepted, adding
  -- another would change the authority of every subsequent attempt.
  IF TG_TABLE_NAME IN ('requested_servers','requested_profiles','migration_overrides') AND
     EXISTS (SELECT FROM deployment.events WHERE (provider_id,operation_id)=(NEW.provider_id,op)
             AND event_type IN ('accepted','claimed')) THEN
    RAISE EXCEPTION 'The scope of request % is fixed. Submit a new request for the other targets.',op USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE FUNCTION deployment.check_request() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  p uuid:=NEW.provider_id;
  op uuid;
  task text;
  policy text;
  scope_name text;
  pin uuid;
  servers boolean;
  profile boolean;
  client boolean;
  automatic boolean;
  projects integer;
BEGIN
  IF TG_TABLE_NAME='operations' THEN op:=NEW.id;
  ELSIF TG_TABLE_NAME IN ('requested_servers','requested_profiles','pinned_generations','migration_overrides')
       THEN op:=NEW.deployment_id; ELSE op:=NEW.operation_id; END IF;
  SELECT o.kind,d.generation_policy,d.scope,g.generation_id INTO task,policy,scope_name,pin
    FROM deployment.operations o LEFT JOIN deployment.deployments d ON (d.provider_id,d.operation_id)=(o.provider_id,o.id)
    LEFT JOIN deployment.pinned_generations g ON (g.provider_id,g.deployment_id)=(o.provider_id,o.id)
    WHERE (o.provider_id,o.id)=(p,op);
  IF (task='deploy')<>(policy IS NOT NULL) THEN
    RAISE EXCEPTION 'Only a deployment operation must have a deployment request' USING ERRCODE='23514';
  END IF;
  IF task<>'deploy' THEN RETURN NULL; END IF;
  SELECT EXISTS(SELECT FROM deployment.requested_servers WHERE (provider_id,deployment_id)=(p,op)),
         EXISTS(SELECT FROM deployment.requested_profiles WHERE (provider_id,deployment_id)=(p,op)),
         EXISTS(SELECT FROM deployment.client_requests WHERE (provider_id,operation_id)=(p,op))
    INTO servers,profile,client;
  SELECT count(*)>0,count(DISTINCT pc.project_id) INTO automatic,projects
    FROM deployment.delivery_operations d JOIN repository.subscriptions s
      ON (s.provider_id,s.id)=(p,d.subscription_id)
    LEFT JOIN repository.project_consumers pc ON (pc.provider_id,pc.consumer_id)=(p,s.consumer_id)
    WHERE (d.provider_id,d.operation_id)=(p,op);
  IF (scope_name='servers')<>servers OR (scope_name='profile')<>profile OR
     (scope_name='project' AND (client OR projects<>1)) OR
     (projects>0 AND scope_name<>'project') OR
     (policy='exact' AND pin IS NULL) OR
     (policy='compatible' AND (client OR NOT automatic OR pin IS NOT NULL)) THEN
    RAISE EXCEPTION 'Check the deployment scope, generation policy and origin of operation %',op USING ERRCODE='23514';
  END IF;
  IF EXISTS (SELECT FROM deployment.accepted_preparations a JOIN deployment.preparations pr
        ON (pr.provider_id,pr.id)=(p,a.preparation_id)
        LEFT JOIN deployment.publications pub ON (pub.provider_id,pub.operation_id)=(p,op)
        WHERE (a.provider_id,a.operation_id)=(p,op)
        AND (pr.generation_id<>pin OR pr.generation_id<>pub.generation_id)) THEN
    RAISE EXCEPTION 'The publication must use the accepted preparation' USING ERRCODE='23514';
  END IF;
  RETURN NULL;
END $$;
DO $$
DECLARE relation text;
BEGIN
  FOREACH relation IN ARRAY ARRAY['operations','deployments','pinned_generations','requested_profiles',
      'requested_servers','migration_overrides','client_requests','delivery_operations','accepted_preparations','publications']
  LOOP
    IF relation<>'operations' THEN
      EXECUTE format('CREATE TRIGGER lock_request BEFORE INSERT ON deployment.%I
        FOR EACH ROW EXECUTE FUNCTION deployment.lock_request()',relation);
    END IF;
    EXECUTE format('CREATE CONSTRAINT TRIGGER request_shape AFTER INSERT ON deployment.%I
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION deployment.check_request()',relation);
  END LOOP;
END $$;

CREATE FUNCTION repository.check_consumer() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF EXISTS (SELECT FROM repository.consumers c LEFT JOIN repository.project_consumers pc
      ON (pc.provider_id,pc.consumer_id)=(c.provider_id,c.id)
      WHERE c.provider_id=NEW.provider_id AND (c.kind='project')<>(pc.project_id IS NOT NULL)) THEN
    RAISE EXCEPTION 'Each project consumer needs one project and the configuration consumer has none' USING ERRCODE='23514';
  END IF;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER project_kind AFTER INSERT ON repository.consumers
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION repository.check_consumer();
CREATE CONSTRAINT TRIGGER project_link AFTER INSERT ON repository.project_consumers
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION repository.check_consumer();

CREATE FUNCTION repository.check_push() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF EXISTS (SELECT FROM repository.deliveries d JOIN repository.webhooks h ON (h.provider_id,h.id)=(d.provider_id,d.webhook_id)
    JOIN repository.revisions r ON r.id IN (NEW.before_revision_id,NEW.after_revision_id)
    WHERE (d.provider_id,d.id)=(NEW.provider_id,NEW.delivery_id) AND r.repository_id<>h.repository_id) THEN
    RAISE EXCEPTION 'The push must identify revisions of the registered repository' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER pushed_revisions BEFORE INSERT ON repository.pushes FOR EACH ROW EXECUTE FUNCTION repository.check_push();
CREATE FUNCTION deployment.check_delivery() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (SELECT FROM repository.deliveries d JOIN repository.subscriptions s USING(provider_id,webhook_id)
    WHERE d.provider_id=NEW.provider_id AND d.id=NEW.delivery_id AND s.id=NEW.subscription_id
      AND d.ignored_reason IS NULL AND s.event_type=d.event_type) THEN
    RAISE EXCEPTION 'This subscription does not match the accepted notification' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER delivery_work BEFORE INSERT ON deployment.delivery_operations FOR EACH ROW EXECUTE FUNCTION deployment.check_delivery();
CREATE TRIGGER delivery_decision BEFORE INSERT ON deployment.delivery_decisions FOR EACH ROW EXECUTE FUNCTION deployment.check_delivery();

CREATE FUNCTION deployment.check_plan() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE d deployment.deployments; pin uuid;
BEGIN
  SELECT * INTO STRICT d FROM deployment.deployments WHERE (provider_id,operation_id)=(NEW.provider_id,NEW.deployment_id) FOR UPDATE;
  SELECT generation_id INTO pin FROM deployment.pinned_generations WHERE (provider_id,deployment_id)=(NEW.provider_id,NEW.deployment_id);
  IF (d.generation_policy<>'compatible' AND pin IS DISTINCT FROM NEW.generation_id)
      OR (d.generation_policy='at_revision' AND d.reviewed_revision_id<>NEW.provider_revision_id)
      OR (NEW.plan_number=1)<>(NEW.supersedes_plan_id IS NULL)
      OR (NEW.supersedes_plan_id IS NOT NULL AND NOT EXISTS (
        SELECT FROM deployment.plans WHERE (provider_id,id,deployment_id)=(NEW.provider_id,NEW.supersedes_plan_id,NEW.deployment_id)
          AND plan_number<NEW.plan_number)) THEN
    RAISE EXCEPTION 'The plan must preserve the reviewed revision and pin and follow an earlier plan of the same deployment' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER valid_plan BEFORE INSERT ON deployment.plans FOR EACH ROW EXECUTE FUNCTION deployment.check_plan();

CREATE FUNCTION deployment.check_target() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (SELECT FROM deployment.plans p JOIN deployment.deployments d
        ON (d.provider_id,d.operation_id)=(p.provider_id,p.deployment_id)
      WHERE (p.provider_id,p.id)=(NEW.provider_id,NEW.plan_id) AND
        (d.scope IN ('project','fleet') OR
         EXISTS (SELECT FROM deployment.requested_servers s WHERE (s.provider_id,s.deployment_id,s.server_name)=
            (p.provider_id,p.deployment_id,NEW.server_name)) OR
         EXISTS (SELECT FROM deployment.requested_profiles a WHERE (a.provider_id,a.deployment_id,a.profile_name)=
            (p.provider_id,p.deployment_id,NEW.profile_name)
            AND (a.expected_server_name IS NULL OR a.expected_server_name=NEW.server_name)))) THEN
    RAISE EXCEPTION 'The plan includes a target outside the authorised scope' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER valid_target BEFORE INSERT ON deployment.targets FOR EACH ROW EXECUTE FUNCTION deployment.check_target();

CREATE FUNCTION deployment.check_result() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=NEW.provider_id; valid boolean;
BEGIN
  CASE TG_TABLE_NAME
  WHEN 'attempt_plans' THEN
    SELECT EXISTS(SELECT FROM deployment.attempts a JOIN deployment.plans pl ON pl.deployment_id=a.operation_id
      WHERE (a.provider_id,a.id,pl.provider_id,pl.id)=(p,NEW.attempt_id,p,NEW.plan_id)) INTO valid;
  WHEN 'target_events' THEN
    SELECT EXISTS(SELECT FROM deployment.events e JOIN deployment.attempts a USING(provider_id,operation_id,attempt_number)
      JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.attempt_id)=(p,a.id)
      JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(p,ap.plan_id)
      WHERE (e.provider_id,e.id,t.id)=(p,NEW.event_id,NEW.target_id)) INTO valid;
  WHEN 'project_update_results' THEN
    SELECT EXISTS(SELECT FROM deployment.attempts a JOIN deployment.project_updates u USING(provider_id,operation_id)
      WHERE (a.provider_id,a.id,u.project_id)=(p,NEW.attempt_id,NEW.project_id)) INTO valid;
  WHEN 'hold_targets' THEN
    SELECT EXISTS(SELECT FROM deployment.holds h JOIN deployment.plans pl ON (pl.provider_id,pl.deployment_id)=(p,h.operation_id)
      JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(p,pl.id)
      WHERE (h.provider_id,h.id,t.id)=(p,NEW.hold_id,NEW.target_id)) INTO valid;
  WHEN 'holds' THEN
    SELECT NEW.resolution_event_id IS NULL OR EXISTS(SELECT FROM deployment.events
      WHERE (provider_id,operation_id,id)=(p,NEW.operation_id,NEW.resolution_event_id)) INTO valid;
  WHEN 'ssh_approvals' THEN
    SELECT EXISTS(SELECT FROM deployment.review_decisions
      WHERE (provider_id,review_id,decision)=(p,NEW.review_id,'approve')) INTO valid;
  WHEN 'selections' THEN
    SELECT EXISTS(SELECT FROM deployment.publications
      WHERE (provider_id,id)=(p,NEW.publication_id) AND confirmed_at IS NOT NULL) INTO valid;
  WHEN 'requirements' THEN
    -- Serialise with confirm_target so a later check cannot turn an
    -- existing confirmation into evidence for work that never ran.
    PERFORM FROM deployment.targets WHERE (provider_id,id)=(p,NEW.target_id) FOR UPDATE;
    IF EXISTS (SELECT FROM deployment.confirmations WHERE (provider_id,target_id)=(p,NEW.target_id)) THEN
      RAISE EXCEPTION 'Target % is already confirmed. Record the additional check in a new plan.',NEW.target_id USING ERRCODE='23514';
    END IF;
    RETURN NEW;
  WHEN 'requirement_evidence' THEN
    SELECT EXISTS(SELECT FROM deployment.requirements r JOIN deployment.target_events te
        USING(provider_id,target_id,requirement_number)
      JOIN deployment.events e ON (e.provider_id,e.id)=(p,te.event_id)
      LEFT JOIN deployment.verification_results v ON (v.provider_id,v.event_id)=(p,te.event_id)
      WHERE (r.provider_id,r.id,te.event_id)=(p,NEW.requirement_id,NEW.event_id)
        AND te.action='succeeded' AND e.event_type<>'failed'
        AND (v.result IS NULL OR v.result IN ('passed','unnecessary'))) INTO valid;
  END CASE;
  IF NOT valid THEN RAISE EXCEPTION 'Check the operation, attempt and outcome for %',TG_TABLE_NAME USING ERRCODE='23514'; END IF;
  RETURN NEW;
END $$;
DO $$
DECLARE relation text;
BEGIN
  FOREACH relation IN ARRAY ARRAY['attempt_plans','target_events','project_update_results','hold_targets','holds',
      'ssh_approvals','selections','requirements','requirement_evidence']
  LOOP
    EXECUTE format('CREATE TRIGGER check_result BEFORE INSERT OR UPDATE ON deployment.%I
      FOR EACH ROW EXECUTE FUNCTION deployment.check_result()',relation);
  END LOOP;
END $$;

CREATE FUNCTION deployment.confirm_target() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=NEW.provider_id; n bigint;
BEGIN
  PERFORM FROM deployment.targets WHERE (provider_id,id)=(p,NEW.target_id) FOR UPDATE;
  SELECT e.sequence_number INTO n FROM deployment.events e JOIN deployment.target_events t
    ON (t.provider_id,t.event_id)=(p,e.id)
    WHERE (e.provider_id,e.id,t.target_id)=(p,NEW.event_id,NEW.target_id) AND
      t.action='confirmed' AND e.event_type='confirmed';
  IF n IS NULL OR NOT EXISTS (SELECT FROM deployment.requirements WHERE (provider_id,target_id)=(p,NEW.target_id))
    OR EXISTS (SELECT FROM deployment.requirements r WHERE (r.provider_id,r.target_id)=(p,NEW.target_id)
      AND NOT EXISTS (SELECT FROM deployment.requirement_evidence re JOIN deployment.events e
        ON (e.provider_id,e.id)=(p,re.event_id)
        WHERE (re.provider_id,re.requirement_id)=(p,r.id) AND e.sequence_number<n
          AND NOT EXISTS (SELECT FROM deployment.target_events later JOIN deployment.events ev
            ON (ev.provider_id,ev.id)=(p,later.event_id)
            WHERE (later.provider_id,later.target_id,later.requirement_number)=(p,r.target_id,r.requirement_number)
              AND ev.sequence_number>e.sequence_number AND later.action IN ('intended','failed','skipped')))
      AND NOT EXISTS (SELECT FROM deployment.fulfilments f WHERE (f.provider_id,f.requirement_id)=(p,r.id))) THEN
    RAISE EXCEPTION 'The target has unverified requirements or a different confirmation event' USING ERRCODE='23514';
  END IF;
  NEW.change_number:=deployment.changed(p,'confirmation',NEW.id::text,'added');
  RETURN NEW;
END $$;
CREATE TRIGGER complete_target BEFORE INSERT ON deployment.confirmations
  FOR EACH ROW EXECUTE FUNCTION deployment.confirm_target();

-- The caller also checks the current installation. These joins protect
-- the ordering and scope even when two requests have identical timestamps.
CREATE FUNCTION deployment.check_fulfilment() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=NEW.provider_id;
BEGIN
  IF NOT EXISTS (
    SELECT FROM deployment.requirements r
    JOIN deployment.targets t ON (t.provider_id,t.id)=(p,r.target_id)
    JOIN deployment.plans dest ON (dest.provider_id,dest.id)=(p,t.plan_id)
    JOIN deployment.operations o ON (o.provider_id,o.id)=(p,dest.deployment_id)
    JOIN deployment.deployments d ON (d.provider_id,d.operation_id)=(p,o.id)
    JOIN deployment.confirmations c ON (c.provider_id,c.id)=(p,NEW.confirmation_id)
    JOIN deployment.targets done ON (done.provider_id,done.id)=(p,c.target_id)
    JOIN deployment.requirements s ON (s.provider_id,s.target_id,s.requirement_type,s.subject)=(p,done.id,r.requirement_type,r.subject)
    JOIN deployment.plans src ON (src.provider_id,src.id)=(p,done.plan_id)
    JOIN deployment.deployments original ON (original.provider_id,original.operation_id)=(p,src.deployment_id)
    WHERE (r.provider_id,r.id)=(p,NEW.requirement_id) AND o.outcome IS NULL AND src.deployment_id<>o.id
      AND c.change_number>o.accepted_number AND src.generation_id=dest.generation_id
      AND (d.build_policy,d.verification_policy,d.migration_failure_policy)=
        (original.build_policy,original.verification_policy,original.migration_failure_policy)
      AND (t.server_name,t.profile_name,t.action)=(done.server_name,done.profile_name,done.action)
      AND t.expected_store_path IS NOT DISTINCT FROM done.expected_store_path FOR NO KEY UPDATE OF o) THEN
    RAISE EXCEPTION 'The confirmation does not cover this outstanding request' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER valid_fulfilment BEFORE INSERT ON deployment.fulfilments
  FOR EACH ROW EXECUTE FUNCTION deployment.check_fulfilment();

CREATE FUNCTION deployment.retain_history() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP='UPDATE' AND to_jsonb(OLD)->>'diagnostic' IS NOT NULL AND to_jsonb(NEW)->>'diagnostic' IS NULL
      AND to_jsonb(OLD)-'diagnostic'=to_jsonb(NEW)-'diagnostic' THEN RETURN NEW; END IF;
  RAISE EXCEPTION 'Preserve the existing % record and append a new decision or result',TG_TABLE_NAME USING ERRCODE='23514';
END $$;
-- Database owners also run the development service. Guard against accidental
-- changes by the owner as well as withholding UPDATE and DELETE from readers.
DO $$
DECLARE relation regclass;
BEGIN
  FOREACH relation IN ARRAY ARRAY[
    'identity.connections','repository.repositories','repository.revisions','repository.consumers',
    'repository.project_consumers','repository.deliveries','repository.pushes','deployment.client_requests',
    'deployment.delivery_operations','deployment.delivery_decisions','deployment.operation_dependencies',
    'deployment.supersessions','deployment.project_updates','deployment.project_update_results',
    'deployment.generations','deployment.generation_revisions','deployment.preparation_files','deployment.accepted_preparations',
    'deployment.selections','deployment.deployments','deployment.requested_servers','deployment.requested_profiles',
    'deployment.migration_overrides','deployment.pinned_generations','deployment.plans','deployment.targets',
    'deployment.requirements','deployment.attempt_plans','deployment.events','deployment.target_events',
    'deployment.verification_results','deployment.migration_events','deployment.failures','deployment.requirement_evidence',
    'deployment.confirmations','deployment.fulfilments','deployment.hold_targets','deployment.repository_holds',
    'deployment.move_holds','deployment.cleanup_holds','deployment.reviews','deployment.review_decisions',
    'deployment.ssh_endpoints','deployment.ssh_host_keys',
    'deployment.repository_observations','deployment.server_observations','deployment.profile_observations',
    'deployment.health_observations','handoff.generations','handoff.selections','handoff.profile_links','handoff.verifications'
  ]::regclass[] LOOP
    EXECUTE format('CREATE TRIGGER retain_history BEFORE UPDATE OR DELETE ON %s
      FOR EACH ROW EXECUTE FUNCTION deployment.retain_history()',relation);
  END LOOP;
END $$;
CREATE FUNCTION deployment.close_once() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP='DELETE' OR (to_jsonb(OLD)->>TG_ARGV[0]) IS NOT NULL OR
      (to_jsonb(NEW)->>TG_ARGV[0]) IS NULL OR
      (to_jsonb(OLD)-TG_ARGV)<>(to_jsonb(NEW)-TG_ARGV) THEN
    RAISE EXCEPTION 'Only the first closing decision for % can be recorded',TG_TABLE_NAME USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER finish_attempt BEFORE UPDATE OR DELETE ON deployment.attempts
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('finished_at','outcome');
CREATE TRIGGER finish_step BEFORE UPDATE OR DELETE ON handoff.steps
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('completed_at','outcome');
CREATE TRIGGER resolve_reassessment BEFORE UPDATE OR DELETE ON deployment.reassessments
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('resolved_event_id');
CREATE TRIGGER release_hold BEFORE UPDATE OR DELETE ON deployment.holds
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('released_at','resolution_event_id');
CREATE TRIGGER end_grant BEFORE UPDATE OR DELETE ON repository.access_grants
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('revoked_at');
CREATE TRIGGER close_connection BEFORE UPDATE OR DELETE ON identity.connection_periods
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('revoked_at');
CREATE TRIGGER finish_publication BEFORE UPDATE OR DELETE ON deployment.publications
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('confirmed_at','confirmed_revision_id');
CREATE TRIGGER close_subscription BEFORE UPDATE OR DELETE ON repository.subscriptions
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('valid_until');
CREATE TRIGGER close_source BEFORE UPDATE OR DELETE ON repository.sources
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('valid_until');
CREATE TRIGGER supersede_key BEFORE UPDATE OR DELETE ON deployment.ssh_reviews
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('superseded_at');
CREATE TRIGGER end_approval BEFORE UPDATE OR DELETE ON deployment.ssh_approvals
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('withdrawn_at');
CREATE TRIGGER acknowledge_receipt BEFORE UPDATE OR DELETE ON handoff.receipts
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('acknowledged_at');
CREATE TRIGGER keep_operation BEFORE DELETE ON deployment.operations
 FOR EACH ROW EXECUTE FUNCTION deployment.retain_history();
