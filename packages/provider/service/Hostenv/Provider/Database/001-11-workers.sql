-- The worker has the checkout lock before making any of these calls.
-- A stopped process cannot keep that lock. A stalled process can.
CREATE FUNCTION deployment.recover_claims() RETURNS integer LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); run uuid; n integer:=0;
BEGIN
  PERFORM FROM local.authority WHERE provider_id=p AND mode='active' FOR UPDATE;
  IF NOT FOUND THEN RETURN 0; END IF;
  FOR run IN SELECT id FROM deployment.attempts WHERE provider_id=p AND finished_at IS NULL LOOP
    PERFORM deployment.stop_attempt(p,run,'interrupted');
    n:=n+1;
  END LOOP;
  RETURN n;
END $$;

CREATE FUNCTION local.observe_publisher() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); observation uuid;
BEGIN
  IF NEW.checked_at IS NULL THEN RETURN NEW; END IF;
  INSERT INTO deployment.repository_observations(provider_id,source_id,outcome,branch_revision_id,publisher)
    SELECT p,s.id,CASE WHEN NEW.revision='' THEN 'failed' ELSE 'present' END,
       repository.provider_revision(NEW.revision),NEW.publisher
    FROM repository.configuration cfg JOIN repository.sources s USING(provider_id,consumer_id)
    WHERE cfg.provider_id=p AND s.valid_until IS NULL RETURNING id INTO observation;
  IF NEW.publisher='local' THEN
    INSERT INTO deployment.reassessments(provider_id,target_id,observation_id)
      SELECT p,target_id,observation FROM deployment.server_status WHERE provider_id=p
      ON CONFLICT DO NOTHING;
  END IF;
  PERFORM deployment.changed(p,'publisher',p::text,'changed');
  RETURN NEW;
END $$;
CREATE TRIGGER observe_publisher AFTER UPDATE OF checked_at ON local.provider_worker
  FOR EACH ROW EXECUTE FUNCTION local.observe_publisher();

ALTER TABLE deployment.attempts ADD COLUMN run_number bigint GENERATED ALWAYS AS IDENTITY;
ALTER TABLE deployment.attempts ADD UNIQUE(provider_id,run_number);
CREATE TABLE deployment.attempt_inputs (
  provider_id uuid, attempt_id uuid, revision_id uuid NOT NULL REFERENCES repository.revisions,
  queue_number bigint, delivery_number bigint,
  PRIMARY KEY(provider_id,attempt_id),
  FOREIGN KEY(provider_id,attempt_id) REFERENCES deployment.attempts
);
CREATE TRIGGER keep_attempt_inputs BEFORE UPDATE OR DELETE ON deployment.attempt_inputs
  FOR EACH ROW EXECUTE FUNCTION deployment.retain_history();

CREATE FUNCTION deployment.claim_client() RETURNS TABLE(operation_id uuid,resuming boolean) LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); op uuid; run uuid; rev uuid;
BEGIN
  SELECT o.id,c.submitted_revision_id INTO op,rev FROM deployment.eligible_operations o
    JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(p,o.id)
    WHERE o.provider_id=p ORDER BY o.priority DESC,o.eligible_at,o.accepted_at,o.id LIMIT 1;
  IF NOT FOUND THEN RETURN; END IF;
  run:=deployment.claim(p,op);
  IF run IS NULL THEN RETURN; END IF;
  INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id) VALUES (p,run,rev);
  RETURN QUERY SELECT op,a.attempt_number>1 FROM deployment.attempts a WHERE (a.provider_id,a.id)=(p,run);
END $$;

CREATE FUNCTION deployment.stop_client() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=NEW.provider_id; run uuid;
BEGIN
  FOR run IN SELECT id FROM deployment.attempts WHERE (provider_id,operation_id)=(p,NEW.id) AND finished_at IS NULL LOOP
    PERFORM deployment.stop_attempt(p,run,NEW.outcome);
  END LOOP;
  RETURN NEW;
END $$;
CREATE TRIGGER stop_client AFTER UPDATE OF outcome ON deployment.operations
 FOR EACH ROW WHEN (NEW.outcome IS NOT NULL) EXECUTE FUNCTION deployment.stop_client();

CREATE VIEW public.provider_attempt AS
 SELECT a.run_number AS id,cfg.provider_url,cfg.provider_branch,r.commit_hash AS revision,i.queue_number AS event_id,
   i.delivery_number AS delivery_generation,c.public_request_id AS request_id,a.started_at,a.finished_at,
   (SELECT jsonb_build_object('tag',f.failure_type,'contents',f.explanation)
      FROM deployment.failures f JOIN deployment.events e ON (e.provider_id,e.id)=(f.provider_id,f.event_id)
      WHERE (e.provider_id,e.operation_id,e.attempt_number)=(a.provider_id,a.operation_id,a.attempt_number)
      ORDER BY e.sequence_number DESC LIMIT 1) AS failure,
   a.operation_id,a.id AS attempt_id,a.attempt_number
 FROM deployment.attempts a JOIN deployment.attempt_inputs i ON (i.provider_id,i.attempt_id)=(a.provider_id,a.id)
 JOIN repository.configuration cfg ON cfg.provider_id=a.provider_id
 JOIN repository.revisions r ON r.id=i.revision_id
 LEFT JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(a.provider_id,a.operation_id)
 WHERE a.provider_id=repository.provider();

CREATE FUNCTION deployment.begin_run(revision text, queue_id bigint, delivery bigint, request text)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); op uuid; run uuid; rev uuid;
BEGIN
  IF request IS NOT NULL THEN
    RETURN (SELECT id FROM provider_attempt WHERE request_id=request AND finished_at IS NULL);
  END IF;
  rev:=repository.provider_revision(revision);
  SELECT a.operation_id INTO op FROM deployment.attempt_inputs i JOIN deployment.attempts a
    ON (a.provider_id,a.id)=(p,i.attempt_id) JOIN deployment.operations o ON (o.provider_id,o.id)=(p,a.operation_id)
    JOIN deployment.deployments dep ON (dep.provider_id,dep.operation_id)=(p,a.operation_id)
    WHERE i.provider_id=p AND (i.revision_id=rev OR dep.generation_policy='compatible')
      AND i.queue_number IS NOT DISTINCT FROM queue_id
      AND i.delivery_number IS NOT DISTINCT FROM delivery AND o.outcome IS NULL
      AND NOT EXISTS(SELECT FROM deployment.client_requests c WHERE (c.provider_id,c.operation_id)=(p,o.id))
    ORDER BY o.accepted_number DESC LIMIT 1;
  IF op IS NULL THEN
    op:=deployment.automatic(rev,queue_id,delivery);
  END IF;
  run:=deployment.claim(p,op);
  IF run IS NULL THEN RETURN NULL; END IF;
  INSERT INTO deployment.attempt_inputs VALUES(p,run,rev,queue_id,delivery);
  RETURN (SELECT run_number FROM deployment.attempts WHERE (provider_id,id)=(p,run));
END $$;

CREATE FUNCTION deployment.finish_run(number bigint, error_kind text, details text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); a deployment.attempts; result text; ev uuid;
BEGIN
  SELECT * INTO STRICT a FROM deployment.attempts WHERE provider_id=p AND run_number=number;
  result:=CASE WHEN details IS NULL THEN 'succeeded' ELSE 'failed' END;
  IF details IS NOT NULL THEN
    ev:=deployment.record_event(p,a.operation_id,a.attempt_number,'failed');
    INSERT INTO deployment.failures VALUES (p,ev,error_kind,details,NULL,true,'Check the failed step before retrying this deployment.');
  END IF;
  PERFORM deployment.stop_attempt(p,a.id,result);
  IF details IS NULL AND NOT EXISTS (SELECT FROM deployment.client_requests WHERE (provider_id,operation_id)=(p,a.operation_id)) THEN
    UPDATE deployment.operations SET outcome=result,completed_at=clock_timestamp() WHERE (provider_id,id)=(p,a.operation_id);
  END IF;
  RETURN true;
END $$;

-- Capture the reviewed input revisions from the immutable before and after
-- commits. A failed evaluation never replaces the previous revision.
CREATE FUNCTION deployment.record_updates(request text, old_pins jsonb, new_pins jsonb, rejected jsonb)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); run uuid; op uuid; pr record; previous uuid; proposed uuid; failed boolean;
BEGIN
  SELECT attempt_id,operation_id INTO STRICT run,op FROM provider_attempt WHERE request_id=request AND finished_at IS NULL;
  FOR pr IN SELECT u.project_id,proj.flake_input,s.repository_id FROM deployment.project_updates u
    JOIN repository.projects proj ON (proj.provider_id,proj.id)=(p,u.project_id)
    JOIN repository.project_consumers pc ON (pc.provider_id,pc.project_id)=(p,u.project_id)
    LEFT JOIN repository.sources s ON (s.provider_id,s.consumer_id)=(p,pc.consumer_id) AND s.valid_until IS NULL
    WHERE (u.provider_id,u.operation_id)=(p,op) LOOP
    previous:=NULL; proposed:=NULL;
    failed:=rejected ? pr.flake_input;
    IF pr.repository_id IS NOT NULL THEN
      previous:=repository.revision(pr.repository_id,old_pins->pr.flake_input->>'rev');
      IF NOT failed THEN proposed:=repository.revision(pr.repository_id,new_pins->pr.flake_input->>'rev'); END IF;
    END IF;
    INSERT INTO deployment.project_update_results VALUES(p,run,pr.project_id,previous,proposed,
      CASE WHEN failed THEN 'failed' WHEN proposed IS NOT DISTINCT FROM previous THEN 'unchanged' ELSE 'succeeded' END,
      CASE WHEN failed THEN 'Evaluation failed for '||pr.flake_input||'. Review its changes and retry the update.' END);
  END LOOP;
  RETURN true;
END $$;
