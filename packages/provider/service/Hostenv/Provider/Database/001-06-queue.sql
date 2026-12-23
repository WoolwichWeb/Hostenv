CREATE VIEW deployment.pending_operations AS
 SELECT * FROM deployment.operations WHERE outcome IS NULL;

CREATE VIEW deployment.current_publisher AS
 SELECT s.provider_id,b.publisher,b.outcome,b.branch_revision_id
 FROM repository.sources s JOIN repository.consumers c ON (c.provider_id,c.id)=(s.provider_id,s.consumer_id)
 LEFT JOIN LATERAL (
   SELECT publisher,outcome,branch_revision_id FROM deployment.repository_observations o
   WHERE (o.provider_id,o.source_id)=(s.provider_id,s.id) ORDER BY o.observed_at DESC,o.id DESC LIMIT 1
 ) b ON true WHERE c.kind='provider' AND s.valid_until IS NULL;

-- The authority row serialises claims with ownership changes. A subsequent
-- statement sees commits made while waiting. Never reclaim on heartbeat age.
CREATE FUNCTION deployment.claim(p uuid, requested uuid DEFAULT NULL) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE worker uuid; op deployment.operations; attempt uuid; n bigint;
BEGIN
  SELECT installation_id INTO worker FROM local.authority WHERE provider_id=p AND mode='active' FOR UPDATE SKIP LOCKED;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT o.* INTO op FROM deployment.operations o JOIN deployment.eligible_operations e USING(provider_id,id)
    WHERE o.provider_id=p AND (requested IS NULL OR o.id=requested)
    ORDER BY o.priority DESC,o.eligible_at,o.accepted_at,o.id LIMIT 1 FOR NO KEY UPDATE OF o SKIP LOCKED;
  IF NOT FOUND OR NOT EXISTS (SELECT FROM deployment.eligible_operations WHERE (provider_id,id)=(p,op.id)) THEN
    RETURN NULL;
  END IF;
  SELECT coalesce(max(attempt_number),0)+1 INTO n FROM deployment.attempts WHERE (provider_id,operation_id)=(p,op.id);
  INSERT INTO deployment.attempts(provider_id,operation_id,installation_id,attempt_number)
    VALUES (p,op.id,worker,n) RETURNING id INTO attempt;
  INSERT INTO local.worker_runs(provider_id,installation_id,attempt_id,changes_provider)
    VALUES (p,worker,attempt,op.kind NOT IN ('check','preview'));
  PERFORM deployment.record_event(p,op.id,n,'claimed');
  RETURN attempt;
END $$;
CREATE FUNCTION deployment.stop_attempt(p uuid, attempt uuid, result text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE op uuid; n bigint;
BEGIN
  UPDATE deployment.attempts SET finished_at=clock_timestamp(),outcome=result
    WHERE (provider_id,id)=(p,attempt) AND finished_at IS NULL RETURNING operation_id,attempt_number INTO op,n;
  IF FOUND THEN
    UPDATE local.worker_runs SET stopped_at=clock_timestamp() WHERE (provider_id,attempt_id)=(p,attempt) AND stopped_at IS NULL;
    PERFORM deployment.record_event(p,op,n,result);
  END IF;
END $$;

CREATE VIEW deployment.deployment_history AS
 SELECT d.provider_id,d.operation_id,r.public_request_id,d.generation_policy,d.scope,o.outcome,
   a.id AS attempt_id,a.attempt_number,a.outcome AS attempt_outcome,pl.id AS plan_id,pl.plan_number,
   g.store_path,t.id AS target_id,t.server_name,t.profile_name,c.id AS confirmation_id,c.change_number,
   a.started_at,a.finished_at,o.accepted_number
 FROM deployment.deployments d JOIN deployment.operations o ON (o.provider_id,o.id)=(d.provider_id,d.operation_id)
 LEFT JOIN deployment.client_requests r ON (r.provider_id,r.operation_id)=(d.provider_id,d.operation_id)
 LEFT JOIN deployment.attempts a ON (a.provider_id,a.operation_id)=(d.provider_id,d.operation_id)
 LEFT JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.attempt_id)=(a.provider_id,a.id)
 LEFT JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(ap.provider_id,ap.plan_id)
 LEFT JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(pl.provider_id,pl.id)
 LEFT JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
 -- A retry may finish a target in the same plan. Only the attempt
 -- that recorded the confirmation owns that result.
 LEFT JOIN (deployment.confirmations c JOIN deployment.events ce
   ON (ce.provider_id,ce.id)=(c.provider_id,c.event_id))
   ON (c.provider_id,c.target_id,ce.operation_id,ce.attempt_number)=(t.provider_id,t.id,a.operation_id,a.attempt_number);
CREATE VIEW deployment.confirmed_profiles AS
 SELECT DISTINCT ON (t.provider_id,t.server_name,t.profile_name)
   t.provider_id,t.server_name,t.profile_name,t.id AS target_id,c.id AS confirmation_id,c.confirmed_at,c.change_number,
   pl.deployment_id,pl.generation_id,g.store_path,t.expected_store_path,t.action
 FROM deployment.targets t JOIN deployment.confirmations c ON (c.provider_id,c.target_id)=(t.provider_id,t.id)
 JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(t.provider_id,t.plan_id)
 JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
 ORDER BY t.provider_id,t.server_name,t.profile_name,c.change_number DESC;
CREATE VIEW deployment.server_status AS
 WITH latest AS (
   SELECT DISTINCT ON (t.provider_id,t.server_name,t.profile_name)
     t.provider_id,t.server_name,t.profile_name,t.id AS target_id,g.store_path AS configured_generation,
     a.outcome AS latest_outcome,a.id AS attempt_id
   FROM deployment.targets t JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(t.provider_id,t.plan_id)
   JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
   JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.plan_id)=(pl.provider_id,pl.id)
   JOIN deployment.attempts a ON (a.provider_id,a.id)=(ap.provider_id,ap.attempt_id)
   ORDER BY t.provider_id,t.server_name,t.profile_name,a.started_at DESC,a.attempt_number DESC,a.id DESC
 )
 SELECT l.*, c.store_path AS confirmed_generation,c.confirmed_at,
   CASE WHEN c.target_id IS DISTINCT FROM l.target_id THEN coalesce(last_failure.explanation,pending_dns.explanation) END AS failure,
   obs.observed_at,obs.outcome AS server_outcome,
   CASE WHEN obs.outcome='reachable' THEN coalesce(prof.outcome,'unknown') ELSE 'unknown' END AS profile_outcome,
   prof.installed_path,prof.running_path,obs.running_system_path,
   CASE WHEN c.target_id IS DISTINCT FROM l.target_id THEN coalesce(last_failure.failure_type,pending_dns.failure_type) END AS failure_type
 FROM latest l LEFT JOIN deployment.confirmed_profiles c USING(provider_id,server_name,profile_name)
 LEFT JOIN LATERAL (
    SELECT f.explanation,f.failure_type FROM deployment.target_events te JOIN deployment.failures f USING(provider_id,event_id)
    JOIN deployment.events e ON (e.provider_id,e.id)=(te.provider_id,te.event_id)
    WHERE (te.provider_id,te.target_id)=(l.provider_id,l.target_id) ORDER BY e.sequence_number DESC LIMIT 1
 ) last_failure ON true
 -- A separate application check cannot resolve a DNS failure from the
 -- server deployment. Show it while the same generation still needs DNS.
 LEFT JOIN LATERAL (
    SELECT f.explanation,f.failure_type FROM deployment.targets t
    JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(t.provider_id,t.plan_id)
    JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
    JOIN deployment.pending_operations o ON (o.provider_id,o.id)=(pl.provider_id,pl.deployment_id)
    JOIN deployment.requirements r ON (r.provider_id,r.target_id)=(t.provider_id,t.id)
    JOIN deployment.target_events te ON (te.provider_id,te.target_id,te.requirement_number)=(r.provider_id,r.target_id,r.requirement_number)
    JOIN deployment.failures f ON (f.provider_id,f.event_id)=(te.provider_id,te.event_id)
    JOIN deployment.events e ON (e.provider_id,e.id)=(te.provider_id,te.event_id)
    WHERE (t.provider_id,t.server_name,t.profile_name,g.store_path)=(l.provider_id,l.server_name,l.profile_name,l.configured_generation)
      AND r.requirement_type='dns' AND NOT EXISTS (SELECT FROM deployment.requirement_evidence re
        WHERE (re.provider_id,re.requirement_id)=(r.provider_id,r.id))
    ORDER BY o.accepted_number DESC,e.sequence_number DESC LIMIT 1
 ) pending_dns ON last_failure.explanation IS NULL AND c.target_id IS DISTINCT FROM l.target_id
 LEFT JOIN LATERAL (
    SELECT * FROM deployment.server_observations so WHERE (so.provider_id,so.server_name)=(l.provider_id,l.server_name)
      AND (so.outcome<>'reachable' OR EXISTS (SELECT FROM deployment.profile_observations po
        WHERE (po.provider_id,po.observation_id,po.profile_name)=(l.provider_id,so.id,l.profile_name)))
    ORDER BY so.observed_at DESC,so.id DESC LIMIT 1
 ) obs ON true
 LEFT JOIN deployment.profile_observations prof ON (prof.provider_id,prof.observation_id,prof.profile_name)=(l.provider_id,obs.id,l.profile_name);
CREATE VIEW deployment.pending_approvals AS
 SELECT h.provider_id,h.operation_id,h.id AS hold_id,h.reason,r.id AS review_id,
        r.subject_digest,r.requested_at,k.fingerprint,e.server_name,e.hostname,e.port
 FROM deployment.holds h JOIN deployment.reviews r ON (r.provider_id,r.hold_id)=(h.provider_id,h.id)
 LEFT JOIN deployment.ssh_reviews sr ON (sr.provider_id,sr.review_id)=(r.provider_id,r.id)
 LEFT JOIN deployment.ssh_host_keys k ON (k.provider_id,k.id)=(sr.provider_id,sr.host_key_id)
 LEFT JOIN deployment.ssh_endpoints e ON (e.provider_id,e.id)=(k.provider_id,k.endpoint_id)
 WHERE h.released_at IS NULL AND sr.superseded_at IS NULL AND NOT EXISTS (SELECT FROM deployment.review_decisions d
    WHERE (d.provider_id,d.review_id)=(r.provider_id,r.id));
