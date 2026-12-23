ALTER TABLE repository.hook_registrations ADD COLUMN hook_id uuid;
ALTER TABLE repository.hook_registrations ADD FOREIGN KEY(provider_id,hook_id) REFERENCES repository.webhooks;
CREATE OR REPLACE VIEW public.webhooks AS SELECT * FROM repository.hook_registrations WHERE provider_id=repository.provider();

CREATE FUNCTION repository.configure_hook() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=NEW.provider_id; repo uuid; consumer uuid; branch_name text; purpose_name text; hook uuid;
BEGIN
  IF NEW.project_id IS NULL THEN
    repo:=repository.identify(NEW.provider_host,NEW.provider_repo_id,NULL);
    SELECT consumer_id,'refs/heads/'||provider_branch INTO STRICT consumer,branch_name FROM repository.configuration WHERE provider_id=p;
    purpose_name:='provider';
  ELSE
    SELECT s.repository_id,c.consumer_id INTO STRICT repo,consumer FROM repository.projects pr
      JOIN repository.project_consumers c ON (c.provider_id,c.project_id)=(p,pr.id)
      JOIN repository.sources s ON (s.provider_id,s.consumer_id)=(p,c.consumer_id) AND s.valid_until IS NULL
      WHERE (pr.provider_id,pr.registration_number)=(p,NEW.project_id);
    purpose_name:='project';
    branch_name:='*';
  END IF;
  INSERT INTO repository.webhooks(provider_id,repository_id,external_hook_id,endpoint,secret_reference)
    VALUES(p,repo,coalesce(NEW.webhook_id,'registration-'||NEW.id),coalesce(NEW.webhook_url,purpose_name),'hook-'||NEW.id)
    ON CONFLICT(provider_id,repository_id,external_hook_id) DO UPDATE SET endpoint=excluded.endpoint,
      secret_reference=excluded.secret_reference,disabled_at=NULL RETURNING id INTO hook;
  IF TG_OP='UPDATE' AND OLD.hook_id IS DISTINCT FROM hook THEN
    UPDATE repository.subscriptions SET valid_until=clock_timestamp()
      WHERE (provider_id,webhook_id)=(p,OLD.hook_id) AND valid_until IS NULL;
  END IF;
  NEW.hook_id:=hook;
  IF purpose_name='provider' AND NEW.provider_url IS NULL THEN
    UPDATE repository.subscriptions SET valid_until=clock_timestamp() WHERE (provider_id,webhook_id)=(p,hook) AND valid_until IS NULL;
  ELSE
    INSERT INTO repository.subscriptions(provider_id,webhook_id,consumer_id,event_type,ref,purpose,automatic)
      VALUES(p,hook,consumer,'push',branch_name,purpose_name,true) ON CONFLICT DO NOTHING;
    IF purpose_name='project' THEN
      INSERT INTO repository.subscriptions(provider_id,webhook_id,consumer_id,event_type,ref,purpose,automatic)
        VALUES(p,hook,consumer,'tag_push',branch_name,purpose_name,true) ON CONFLICT DO NOTHING;
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER configure_hook BEFORE INSERT OR UPDATE OF webhook_id,webhook_url,provider_url ON repository.hook_registrations
  FOR EACH ROW EXECUTE FUNCTION repository.configure_hook();
CREATE FUNCTION repository.disable_hook() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  UPDATE repository.webhooks SET disabled_at=clock_timestamp() WHERE (provider_id,id)=(OLD.provider_id,OLD.hook_id);
  UPDATE repository.subscriptions SET valid_until=clock_timestamp() WHERE (provider_id,webhook_id)=(OLD.provider_id,OLD.hook_id) AND valid_until IS NULL;
  RETURN OLD;
END $$;
CREATE TRIGGER disable_hook AFTER DELETE ON repository.hook_registrations FOR EACH ROW EXECUTE FUNCTION repository.disable_hook();

CREATE TABLE deployment.scheduled_checks (
  provider_id uuid, operation_id uuid, queue_number bigint, delivery_number bigint NOT NULL,
  PRIMARY KEY(provider_id,operation_id), FOREIGN KEY(provider_id,operation_id) REFERENCES deployment.operations
);
CREATE INDEX queued_checks ON deployment.scheduled_checks(provider_id,queue_number,delivery_number);
CREATE TRIGGER keep_scheduled_check BEFORE UPDATE OR DELETE ON deployment.scheduled_checks
  FOR EACH ROW EXECUTE FUNCTION deployment.retain_history();

-- Use the same delivery identifier when the old installation forwards a
-- notification. Keep a local sequence solely for draining a bounded batch.
ALTER TABLE local.forwarding_queue ADD COLUMN arrival bigint GENERATED ALWAYS AS IDENTITY, ADD UNIQUE(provider_id,arrival);
ALTER TABLE local.forwarding_queue ADD COLUMN project_number integer;
CREATE VIEW public.provider_delivery_buffer AS
 SELECT q.arrival AS id,q.project_number AS project_id,s.ref,s.before_commit,s.after_commit,q.delivery_id,q.external_delivery_id,q.webhook_id
 FROM local.forwarding_queue q LEFT JOIN local.forwarded_pushes s USING(provider_id,delivery_id)
 WHERE q.provider_id=repository.provider() AND q.acknowledged_at IS NULL;
CREATE FUNCTION local.acknowledge_delivery() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  UPDATE local.forwarding_queue SET acknowledged_at=clock_timestamp() WHERE provider_id=repository.provider() AND arrival=OLD.id AND acknowledged_at IS NULL;
  RETURN OLD;
END $$;
CREATE TRIGGER acknowledge_delivery INSTEAD OF DELETE ON public.provider_delivery_buffer
 FOR EACH ROW EXECUTE FUNCTION local.acknowledge_delivery();

CREATE FUNCTION repository.receive(hook uuid, external_id text, forwarded uuid, branch_ref text, old_hash text, new_hash text,
    own_push boolean, buffer boolean, project integer)
 RETURNS TABLE(delivery uuid,consumer_project integer,subscription uuid) LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); repo uuid; dl uuid; sub record; ignored text; move uuid;
  kind text:=CASE WHEN branch_ref LIKE 'refs/tags/%' THEN 'tag_push' ELSE 'push' END;
  external_key text:=coalesce(nullif(external_id,''),gen_random_uuid()::text);
BEGIN
  SELECT repository_id INTO STRICT repo FROM repository.webhooks WHERE (provider_id,id)=(p,hook);
  IF old_hash IS NOT NULL AND old_hash !~ '^[a-f0-9]{40}([a-f0-9]{24})?$' THEN old_hash:=NULL; END IF;
  IF new_hash IS NOT NULL AND new_hash !~ '^[a-f0-9]{40}([a-f0-9]{24})?$' THEN new_hash:=NULL; END IF;
  IF branch_ref IS NULL OR branch_ref='' THEN branch_ref:='*'; END IF;
  IF buffer THEN
    SELECT move_id INTO STRICT move FROM local.authority WHERE provider_id=p AND mode IN ('buffering','retired');
    IF EXISTS (SELECT FROM repository.deliveries WHERE (provider_id,webhook_id,external_delivery_id)=(p,hook,external_key)) THEN RETURN; END IF;
    INSERT INTO local.forwarding_queue(provider_id,move_id,webhook_id,external_delivery_id,event_type,project_number)
      VALUES(p,move,hook,external_key,kind,project) ON CONFLICT DO NOTHING RETURNING delivery_id INTO dl;
    IF FOUND THEN INSERT INTO local.forwarded_pushes VALUES(p,dl,branch_ref,old_hash,new_hash); END IF;
    RETURN;
  END IF;
  IF NOT EXISTS(SELECT FROM repository.subscriptions s WHERE (s.provider_id,s.webhook_id,s.event_type)=(p,hook,kind)
     AND s.ref IN ('*',branch_ref) AND s.valid_until IS NULL) THEN
    ignored:='No current subscription matches '||branch_ref;
  END IF;
  INSERT INTO repository.deliveries(provider_id,id,webhook_id,external_delivery_id,event_type,ignored_reason)
    VALUES(p,coalesce(forwarded,gen_random_uuid()),hook,external_key,kind,ignored)
    ON CONFLICT (provider_id,webhook_id,external_delivery_id) DO NOTHING RETURNING id INTO dl;
  IF NOT FOUND THEN RETURN; END IF;
  IF old_hash ~ '[1-9a-f]' OR new_hash ~ '[1-9a-f]' THEN
    INSERT INTO repository.pushes VALUES(p,dl,branch_ref,repository.revision(repo,old_hash),repository.revision(repo,new_hash));
  END IF;
  IF ignored IS NOT NULL THEN RETURN; END IF;
  FOR sub IN SELECT s.id,s.automatic,pr.registration_number FROM repository.subscriptions s
    LEFT JOIN repository.project_consumers pc ON (pc.provider_id,pc.consumer_id)=(p,s.consumer_id)
    LEFT JOIN repository.projects pr ON (pr.provider_id,pr.id)=(p,pc.project_id)
    WHERE (s.provider_id,s.webhook_id,s.event_type)=(p,hook,kind) AND s.ref IN ('*',branch_ref) AND s.valid_until IS NULL
    ORDER BY pr.registration_number NULLS FIRST LOOP
    IF own_push OR NOT sub.automatic THEN
      INSERT INTO deployment.delivery_decisions(provider_id,delivery_id,subscription_id,reason)
        VALUES(p,dl,sub.id,CASE WHEN own_push THEN 'Hostenv published this commit' ELSE 'Automatic deployment is disabled' END);
    ELSE
      delivery:=dl; consumer_project:=sub.registration_number; subscription:=sub.id; RETURN NEXT;
    END IF;
  END LOOP;
END $$;

CREATE FUNCTION deployment.schedule(dl uuid, project integer, sub uuid) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); op uuid; n bigint; queue_id bigint;
BEGIN
  IF project IS NULL THEN
    SELECT delivery_generation INTO STRICT n FROM provider_branch_deployment;
  ELSE
    SELECT id,generation INTO STRICT queue_id,n FROM webhook_events WHERE project_id=project;
  END IF;
  INSERT INTO deployment.operations(provider_id,kind) VALUES(p,'check') RETURNING id INTO op;
  INSERT INTO deployment.delivery_operations VALUES(p,dl,sub,op);
  INSERT INTO deployment.scheduled_checks VALUES(p,op,queue_id,n);
  PERFORM deployment.record_event(p,op,NULL,'accepted');
  RETURN true;
END $$;

CREATE VIEW deployment.unchecked AS
 SELECT s.provider_id,s.operation_id,s.queue_number,s.delivery_number,d.delivery_id,d.subscription_id,r.commit_hash AS pushed_revision
 FROM deployment.scheduled_checks s JOIN deployment.operations o ON (o.provider_id,o.id)=(s.provider_id,s.operation_id)
 JOIN deployment.delivery_operations d ON (d.provider_id,d.operation_id)=(s.provider_id,s.operation_id)
 LEFT JOIN repository.pushes push ON (push.provider_id,push.delivery_id)=(s.provider_id,d.delivery_id)
 LEFT JOIN repository.revisions r ON r.id=push.after_revision_id
 WHERE o.outcome IS NULL;
CREATE FUNCTION deployment.checked(queue_id bigint, upto bigint, deploy uuid, reason text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); item record;
BEGIN
  FOR item IN SELECT c.* FROM deployment.unchecked c WHERE c.provider_id=p AND c.delivery_number<=upto
    AND c.queue_number IS NOT DISTINCT FROM queue_id
    AND NOT EXISTS(SELECT FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(p,c.operation_id) AND h.released_at IS NULL)
    ORDER BY c.delivery_number LOOP
    IF deploy IS NULL THEN
      INSERT INTO deployment.delivery_decisions(provider_id,delivery_id,subscription_id,reason)
        VALUES(p,item.delivery_id,item.subscription_id,reason);
    ELSE
      INSERT INTO deployment.delivery_operations VALUES(p,item.delivery_id,item.subscription_id,deploy);
    END IF;
    UPDATE deployment.operations SET outcome='succeeded',completed_at=clock_timestamp() WHERE (provider_id,id)=(p,item.operation_id);
    PERFORM deployment.record_event(p,item.operation_id,NULL,'result');
  END LOOP;
  RETURN true;
END $$;

CREATE FUNCTION deployment.automatic(rev uuid, queue_id bigint, upto bigint) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); op uuid; automatic boolean;
BEGIN
  -- An initiating deployment remains open during the move. Only the
  -- destination can reclaim it, using the same reviewed generation.
  SELECT m.deployment_id INTO op FROM handoff.moves m JOIN local.provider_handoff_destination d USING(handoff_id)
    JOIN deployment.operations o ON (o.provider_id,o.id)=(p,m.deployment_id)
    WHERE m.provider_id=p AND d.retired AND m.reviewed_revision_id=rev AND o.outcome IS NULL
      AND NOT EXISTS(SELECT FROM deployment.client_requests WHERE (provider_id,operation_id)=(p,m.deployment_id));
  IF FOUND THEN RETURN op; END IF;
  SELECT EXISTS(SELECT FROM deployment.unchecked c WHERE c.provider_id=p AND c.delivery_number<=upto
    AND c.queue_number IS NOT DISTINCT FROM queue_id
    AND NOT EXISTS(SELECT FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(p,c.operation_id) AND h.released_at IS NULL))
    INTO automatic;
  INSERT INTO deployment.operations(provider_id,kind) VALUES(p,'deploy') RETURNING id INTO op;
  INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,reviewed_revision_id,scope)
    VALUES(p,op,CASE WHEN automatic THEN 'compatible' ELSE 'at_revision' END,
      CASE WHEN NOT automatic THEN rev END,CASE WHEN automatic AND queue_id IS NOT NULL THEN 'project' ELSE 'fleet' END);
  PERFORM deployment.record_event(p,op,NULL,'accepted');
  PERFORM deployment.checked(queue_id,upto,op,NULL);
  RETURN op;
END $$;

-- A queue entry points to the hold on its current check. The client
-- protocol gets the same connection list as an interactive request.
CREATE OR REPLACE VIEW public.webhook_events AS
 SELECT e.*,deployment.pending_connections(e.provider_id,e.ssh_hold_id) AS pending_ssh FROM deployment.webhook_events e
 WHERE e.provider_id=repository.provider() WITH LOCAL CHECK OPTION;
CREATE OR REPLACE VIEW public.provider_branch_deployment AS
 SELECT d.*,deployment.pending_connections(d.provider_id,d.ssh_hold_id) AS pending_ssh FROM deployment.provider_branch_deployment d
 WHERE d.provider_id=repository.provider() WITH LOCAL CHECK OPTION;

CREATE FUNCTION deployment.wait_for_keys(queue_id bigint, upto bigint, previous uuid, connections jsonb)
 RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); op uuid;
BEGIN
  IF previous IS NOT NULL THEN
    SELECT operation_id INTO STRICT op FROM deployment.holds WHERE (provider_id,id)=(p,previous);
    PERFORM deployment.hold(p,op,'ssh',NULL,NULL);
  END IF;
  IF connections IS NULL THEN RETURN NULL; END IF;
  SELECT operation_id INTO op FROM deployment.unchecked WHERE provider_id=p AND queue_number IS NOT DISTINCT FROM queue_id
    AND delivery_number<=upto ORDER BY delivery_number DESC LIMIT 1;
  IF NOT FOUND THEN
    -- An administrator can start a check without a webhook.
    INSERT INTO deployment.operations(provider_id,kind) VALUES(p,'check') RETURNING id INTO op;
    PERFORM deployment.record_event(p,op,NULL,'accepted');
  END IF;
  RETURN deployment.hold(p,op,'ssh',NULL,connections);
END $$;
CREATE FUNCTION deployment.clear_wait() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE op uuid;
BEGIN
  IF OLD.ssh_hold_id IS NOT NULL AND (TG_OP='DELETE' OR NEW.ssh_hold_id IS DISTINCT FROM OLD.ssh_hold_id) THEN
    SELECT operation_id INTO op FROM deployment.holds WHERE (provider_id,id)=(OLD.provider_id,OLD.ssh_hold_id);
    IF EXISTS(SELECT FROM deployment.holds WHERE (provider_id,id)=(OLD.provider_id,OLD.ssh_hold_id) AND released_at IS NULL) THEN
      PERFORM deployment.hold(OLD.provider_id,op,'ssh',NULL,NULL);
    END IF;
    IF NOT EXISTS(SELECT FROM deployment.scheduled_checks WHERE (provider_id,operation_id)=(OLD.provider_id,op)) THEN
      UPDATE deployment.operations SET completed_at=clock_timestamp(),outcome='succeeded'
        WHERE (provider_id,id)=(OLD.provider_id,op) AND outcome IS NULL;
    END IF;
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER clear_wait AFTER UPDATE OF ssh_hold_id OR DELETE ON deployment.webhook_events
 FOR EACH ROW EXECUTE FUNCTION deployment.clear_wait();
CREATE TRIGGER clear_wait AFTER UPDATE OF ssh_hold_id OR DELETE ON deployment.provider_branch_deployment
 FOR EACH ROW EXECUTE FUNCTION deployment.clear_wait();

-- Join checks and any resulting deployment to the same queue entry. A
-- scheduled retry or outstanding approval applies to both until released.
CREATE VIEW deployment.delivery_work AS
 SELECT q.provider_id,d.operation_id,q.queue_number,q.delivery_number,r.commit_hash AS pushed_revision
 FROM deployment.scheduled_checks q JOIN deployment.delivery_operations original
   ON (original.provider_id,original.operation_id)=(q.provider_id,q.operation_id)
 JOIN deployment.delivery_operations d
   ON (d.provider_id,d.delivery_id,d.subscription_id)=(q.provider_id,original.delivery_id,original.subscription_id)
 LEFT JOIN repository.pushes push ON (push.provider_id,push.delivery_id)=(d.provider_id,d.delivery_id)
 LEFT JOIN repository.revisions r ON r.id=push.after_revision_id;
CREATE VIEW deployment.delivery_blocks AS
 SELECT w.provider_id,w.operation_id,b.reason FROM deployment.delivery_work w
 JOIN deployment.webhook_events e ON (e.provider_id,e.id)=(w.provider_id,w.queue_number)
 CROSS JOIN LATERAL (VALUES
   ('ssh',e.waiting_for_host_key), ('cleanup',e.waiting_for_cleanup),
   ('review',e.move_review_generation=e.generation), ('repository',e.waiting_for_access),
   ('retry',e.available_at>now())) AS b(reason,blocked) WHERE b.blocked
 UNION ALL
 SELECT w.provider_id,w.operation_id,b.reason FROM deployment.delivery_work w
 JOIN deployment.provider_branch_deployment f ON f.provider_id=w.provider_id AND w.queue_number IS NULL
 CROSS JOIN LATERAL (VALUES
   ('ssh',f.ssh_hold_id IS NOT NULL), ('cleanup',f.waiting_for_cleanup),
   ('retry',f.retry_at>now())) AS b(reason,blocked) WHERE b.blocked;
CREATE VIEW deployment.blocked_operations AS
 SELECT o.provider_id,o.id AS operation_id,b.reason,b.related_id
 FROM deployment.pending_operations o CROSS JOIN LATERAL (
   SELECT h.reason,h.id FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(o.provider_id,o.id) AND h.released_at IS NULL
   UNION ALL SELECT b.reason,NULL::uuid FROM deployment.delivery_blocks b
     WHERE (b.provider_id,b.operation_id)=(o.provider_id,o.id)
   UNION ALL SELECT 'active',a.id FROM deployment.attempts a
     WHERE (a.provider_id,a.operation_id)=(o.provider_id,o.id) AND a.finished_at IS NULL
   UNION ALL SELECT 'dependency',d.prerequisite_id FROM deployment.operation_dependencies d
     JOIN deployment.operations p ON (p.provider_id,p.id)=(d.provider_id,d.prerequisite_id)
     WHERE (d.provider_id,d.operation_id)=(o.provider_id,o.id) AND p.outcome IS DISTINCT FROM 'succeeded'
   UNION ALL SELECT 'retry',NULL::uuid WHERE o.eligible_at>now()
   UNION ALL SELECT 'ownership',NULL::uuid WHERE NOT EXISTS (
     SELECT FROM local.authority a WHERE a.provider_id=o.provider_id AND a.mode='active')
   UNION ALL SELECT 'publisher',NULL::uuid WHERE o.kind NOT IN ('check','preview','admin') AND NOT EXISTS (
     SELECT FROM deployment.current_publisher p WHERE p.provider_id=o.provider_id AND p.publisher='service')
   UNION ALL SELECT 'writer',r.id FROM local.worker_runs r WHERE r.provider_id=o.provider_id AND r.changes_provider
     AND r.stopped_at IS NULL AND o.kind NOT IN ('check','preview')
 ) b(reason,related_id);
CREATE VIEW deployment.eligible_operations AS
 SELECT o.* FROM deployment.pending_operations o WHERE o.eligible_at<=now()
 AND NOT EXISTS (SELECT FROM deployment.blocked_operations b WHERE (b.provider_id,b.operation_id)=(o.provider_id,o.id))
 ORDER BY o.provider_id,o.priority DESC,o.eligible_at,o.accepted_at,o.id;
