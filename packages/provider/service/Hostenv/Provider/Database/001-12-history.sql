-- Keep the order of the targets in each reviewed deployment. The operation
-- library replays the same events to reconcile an interrupted profile switch.
ALTER TABLE deployment.targets ADD COLUMN position integer;
ALTER TABLE deployment.targets ADD UNIQUE(provider_id,plan_id,position);
CREATE TABLE deployment.progress (
  provider_id uuid, event_id uuid, sequence bigint GENERATED ALWAYS AS IDENTITY,
  tag text NOT NULL CHECK(tag IN ('DeploymentPlanned','DeploymentStarted','SelectionNotMade','ProfileInspected',
    'ActivationStarted','Activated','VerificationFinished','ApplicationVerified','RestorePrepared','RestoreConfirmed',
    'MigrationAccepted','MigrationCompleted','TargetConfirmed','TargetFailed','StepCompleted','RetiredDnsRecord',
    'InspectionFailed','DnsCompleted')),
  PRIMARY KEY(provider_id,event_id), UNIQUE(provider_id,sequence),
  FOREIGN KEY(provider_id,event_id) REFERENCES deployment.events
);
CREATE TABLE deployment.step_results (
  provider_id uuid, event_id uuid, step identity.nonempty NOT NULL,
  PRIMARY KEY(provider_id,event_id), FOREIGN KEY(provider_id,event_id) REFERENCES deployment.progress
);
CREATE TABLE deployment.retired_records (
  provider_id uuid, event_id uuid, hostname identity.nonempty NOT NULL, destination identity.nonempty NOT NULL,
  PRIMARY KEY(provider_id,event_id), FOREIGN KEY(provider_id,event_id) REFERENCES deployment.progress
);
CREATE TABLE deployment.plan_inputs (
  provider_id uuid, plan_id uuid, base_revision_id uuid REFERENCES repository.revisions,
  PRIMARY KEY(provider_id,plan_id), FOREIGN KEY(provider_id,plan_id) REFERENCES deployment.plans
);
CREATE TABLE deployment.inspections (
  provider_id uuid, event_id uuid, observation_id uuid NOT NULL,
  PRIMARY KEY(provider_id,event_id), FOREIGN KEY(provider_id,event_id) REFERENCES deployment.progress,
  FOREIGN KEY(provider_id,observation_id) REFERENCES deployment.server_observations
);
CREATE TABLE deployment.snapshots (
  provider_id uuid, event_id uuid, position deployment.number, volume text NOT NULL, snapshot text NOT NULL,
  PRIMARY KEY(provider_id,event_id,position), FOREIGN KEY(provider_id,event_id) REFERENCES deployment.migration_events
);
DO $$
DECLARE relation text;
BEGIN
  FOREACH relation IN ARRAY ARRAY['progress','step_results','retired_records','plan_inputs','inspections','snapshots'] LOOP
    EXECUTE format('CREATE TRIGGER retain_history BEFORE UPDATE OR DELETE ON deployment.%I
      FOR EACH ROW EXECUTE FUNCTION deployment.retain_history()',relation);
  END LOOP;
END $$;

CREATE FUNCTION deployment.new_plan(p uuid, op uuid, g uuid, rev uuid, base_rev uuid)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE previous deployment.plans; plan uuid;
BEGIN
  PERFORM FROM deployment.operations WHERE (provider_id,id)=(p,op) FOR NO KEY UPDATE;
  INSERT INTO deployment.pinned_generations
    SELECT p,op,g FROM deployment.deployments WHERE (provider_id,operation_id)=(p,op) AND generation_policy='at_revision'
      AND NOT EXISTS(SELECT FROM deployment.pinned_generations WHERE (provider_id,deployment_id)=(p,op));
  SELECT * INTO previous FROM deployment.plans WHERE (provider_id,deployment_id)=(p,op) ORDER BY plan_number DESC LIMIT 1;
  INSERT INTO deployment.plans(provider_id,deployment_id,generation_id,provider_revision_id,plan_number,supersedes_plan_id,reason)
    VALUES(p,op,g,rev,coalesce(previous.plan_number,0)+1,previous.id,
      CASE WHEN previous.id IS NULL THEN 'Reviewed the deployment inputs' ELSE 'Rechecked the outstanding targets' END)
    RETURNING id INTO plan;
  INSERT INTO deployment.plan_inputs VALUES(p,plan,base_rev);
  RETURN plan;
END $$;

CREATE FUNCTION deployment.start_plan(p uuid, run uuid, contents jsonb, outputs jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE op uuid; rev uuid; base_rev uuid; g uuid; plan uuid; target record; t uuid; profiles jsonb:=contents->2; path text;
BEGIN
  SELECT a.operation_id,i.revision_id INTO STRICT op,rev FROM deployment.attempts a
    JOIN deployment.attempt_inputs i ON (i.provider_id,i.attempt_id)=(p,run) WHERE (a.provider_id,a.id)=(p,run);
  g:=deployment.generation(p,contents->>0);
  base_rev:=repository.provider_revision(contents->>1);
  SELECT plan_id INTO plan FROM deployment.attempt_plans WHERE (provider_id,attempt_id)=(p,run);
  IF NOT FOUND THEN
    plan:=deployment.new_plan(p,op,g,rev,base_rev);
    INSERT INTO deployment.attempt_plans VALUES(p,run,plan);
  ELSIF NOT EXISTS (SELECT FROM deployment.plans WHERE (provider_id,id,generation_id)=(p,plan,g)) THEN
    RAISE EXCEPTION 'The active plan requires a different generation' USING ERRCODE='23514';
  END IF;
  FOR target IN SELECT x->>'serverName' AS server_name,x->>'profileName' AS profile_name,n::integer AS pos
      FROM jsonb_array_elements(profiles) WITH ORDINALITY args(x,n) LOOP
    path:=outputs->>(target.pos-1);
    INSERT INTO deployment.targets(provider_id,plan_id,server_name,profile_name,action,expected_store_path,position)
      VALUES(p,plan,target.server_name,target.profile_name,'install',path,target.pos) RETURNING id INTO t;
    INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject)
      VALUES(p,t,1,'activation',path),(p,t,2,'verification','profile');
    IF target.profile_name<>'system' AND profiles @> jsonb_build_array(
       jsonb_build_object('serverName',target.server_name,'profileName','system')) THEN
      INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject)
        VALUES(p,t,3,'dns','hostnames');
    END IF;
  END LOOP;
  INSERT INTO deployment.publications(provider_id,operation_id,generation_id,base_revision_id,proposed_revision_id,confirmed_revision_id,confirmed_at)
    VALUES(p,op,g,base_rev,rev,rev,clock_timestamp());
END $$;

CREATE FUNCTION deployment.observe_profile(p uuid, ev uuid, node text, profile text, path text, status text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE observation uuid;
BEGIN
  INSERT INTO deployment.server_observations(provider_id,server_name,outcome) VALUES(p,node,status)
    RETURNING id INTO observation;
  INSERT INTO deployment.profile_observations(provider_id,observation_id,profile_name,outcome,installed_path)
    VALUES(p,observation,profile,CASE WHEN status<>'reachable' THEN 'unknown' WHEN path IS NULL THEN 'missing' ELSE 'installed' END,path);
  IF ev IS NOT NULL THEN INSERT INTO deployment.inspections VALUES (p,ev,observation); END IF;
END $$;

CREATE FUNCTION deployment.progress_event(run_number bigint, doc jsonb, outputs jsonb, selected bigint)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); a deployment.attempts; op uuid; ev uuid; label text:=doc->>'tag'; args jsonb:=doc->'contents';
  step text; state text; node text; profile text; subject jsonb; item uuid; req deployment.requirements;
  check_outcome text; details text; source_node text; error_kind text; pub uuid; result text;
BEGIN
  SELECT * INTO STRICT a FROM deployment.attempts r WHERE r.provider_id=p AND r.run_number=$1;
  op:=a.operation_id;
  step:=CASE
    WHEN label='DeploymentPlanned' THEN 'publication'
    WHEN label IN ('DeploymentStarted','SelectionNotMade') THEN 'selection'
    WHEN label IN ('ProfileInspected','InspectionFailed') THEN 'observed'
    WHEN label IN ('ActivationStarted','Activated') THEN 'activation'
    WHEN label IN ('VerificationFinished','ApplicationVerified') THEN 'verification'
    WHEN label IN ('RestorePrepared','RestoreConfirmed','MigrationAccepted','MigrationCompleted') THEN 'migration'
    WHEN label='TargetFailed' THEN 'failed'
    WHEN label='TargetConfirmed' THEN 'confirmed'
    WHEN label IN ('DnsCompleted','RetiredDnsRecord') THEN 'dns'
    ELSE 'progress' END;
  ev:=deployment.record_event(p,op,a.attempt_number,step);
  INSERT INTO deployment.progress(provider_id,event_id,tag) VALUES(p,ev,label);
  IF label='DeploymentPlanned' THEN
    PERFORM deployment.start_plan(p,a.id,args,outputs);
  ELSIF label='DeploymentStarted' THEN
    SELECT pubn.id INTO STRICT pub FROM deployment.publications pubn JOIN deployment.attempt_plans ap
      ON (ap.provider_id,ap.attempt_id)=(p,a.id) JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(p,ap.plan_id)
      WHERE (pubn.provider_id,pubn.operation_id,pubn.generation_id)=(p,op,pl.generation_id)
      ORDER BY pubn.started_at DESC LIMIT 1;
    IF selected IS NOT NULL AND deployment.transferred_pin(op) IS NULL AND NOT EXISTS (
      SELECT FROM deployment.selections s JOIN deployment.publications pb ON (pb.provider_id,pb.id)=(s.provider_id,s.publication_id)
      JOIN deployment.publications current ON (current.provider_id,current.id)=(p,pub)
       WHERE s.provider_id=p AND s.generation_number=selected AND pb.generation_id=current.generation_id
        AND pb.operation_id=op) THEN
      INSERT INTO deployment.selections(provider_id,publication_id,generation_number) VALUES(p,pub,selected);
    END IF;
  ELSIF label='StepCompleted' THEN
    INSERT INTO deployment.step_results VALUES(p,ev,doc->>'contents');
  ELSIF label='RetiredDnsRecord' THEN
    INSERT INTO deployment.retired_records VALUES(p,ev,args->>0,args->>1);
  ELSIF label<>'SelectionNotMade' THEN
    subject:=CASE WHEN jsonb_typeof(args)='array' THEN args->0 ELSE args END;
    node:=subject->>'serverName';
    profile:=subject->>'profileName';
    SELECT t.id INTO item FROM deployment.attempt_plans ap JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(p,ap.plan_id)
      WHERE (ap.provider_id,ap.attempt_id,t.server_name,t.profile_name)=(p,a.id,node,profile);
    IF label IN ('ProfileInspected','InspectionFailed') THEN
      PERFORM deployment.observe_profile(p,ev,node,profile,CASE WHEN label='ProfileInspected' THEN args->>1 END,
        CASE WHEN label='ProfileInspected' THEN 'reachable' WHEN args->>1='true' THEN 'unreachable' ELSE 'failed' END);
    END IF;
    IF item IS NULL AND step<>'observed' THEN
      RAISE EXCEPTION 'The plan for run % does not include %.%', $1,node,profile USING ERRCODE='23514';
    END IF;
    state:=CASE WHEN label='ActivationStarted' THEN 'intended' WHEN label='TargetConfirmed' THEN 'confirmed'
      WHEN label='TargetFailed' THEN 'failed' WHEN step='observed' THEN 'observed' ELSE 'succeeded' END;
    IF label='TargetFailed' THEN
      error_kind:=coalesce(args#>>'{1,contents,0}',args#>>'{1,tag}');
      details:=coalesce(args#>>'{1,contents,1}',args#>>'{1,contents}');
      result:=lower(error_kind);
    ELSIF label='VerificationFinished' THEN
      check_outcome:=CASE args#>>'{1,tag}' WHEN 'ChecksPassed' THEN 'passed' WHEN 'ChecksFailed' THEN 'failed'
        WHEN 'ChecksSkipped' THEN 'skipped' WHEN 'NoChecksRequired' THEN 'unnecessary' END;
      IF check_outcome IN ('failed','skipped') THEN state:=check_outcome; END IF;
      details:=args#>>'{1,contents}';
      result:='verification';
    ELSIF step IN ('activation','dns') THEN result:=step;
    END IF;
    SELECT * INTO req FROM deployment.requirements WHERE provider_id=p AND target_id=item AND requirement_type=result;
    IF item IS NOT NULL THEN INSERT INTO deployment.target_events VALUES(p,ev,item,req.requirement_number,state); END IF;
    IF label='VerificationFinished' THEN
      INSERT INTO deployment.verification_results VALUES (p,ev,'profile',check_outcome,details);
    ELSIF step='migration' THEN
      IF label='RestoreConfirmed' THEN
        SELECT m.source_server INTO source_node FROM deployment.migration_events m JOIN deployment.target_events te USING(provider_id,event_id)
          JOIN deployment.progress pr USING(provider_id,event_id) WHERE te.provider_id=p AND te.target_id=item AND pr.tag='RestorePrepared'
          ORDER BY pr.sequence DESC LIMIT 1;
      ELSE source_node:=args->>1; END IF;
      INSERT INTO deployment.migration_events(provider_id,event_id,source_server,destination_server) VALUES(p,ev,source_node,node);
      IF label IN ('RestorePrepared','RestoreConfirmed') THEN
        INSERT INTO deployment.snapshots SELECT p,ev,n,pair->>0,pair->>1 FROM
          jsonb_array_elements(CASE WHEN label='RestorePrepared' THEN args->2 ELSE args->1 END) WITH ORDINALITY s(pair,n);
      END IF;
    ELSIF label='TargetConfirmed' THEN
      INSERT INTO deployment.confirmations(provider_id,target_id,event_id) VALUES(p,item,ev);
      UPDATE deployment.reassessments q SET resolved_event_id=ev FROM deployment.targets t
        WHERE (q.provider_id,q.target_id)=(p,t.id) AND q.resolved_event_id IS NULL
          AND (t.provider_id,t.server_name,t.profile_name)=(p,node,profile);
    END IF;
    IF state='failed' THEN
      INSERT INTO deployment.failures VALUES(p,ev,coalesce(error_kind,'Verification'),details,NULL,true,'Review the failed target and retry after correcting the problem.');
    END IF;
    IF req.id IS NOT NULL AND state='succeeded' THEN
      INSERT INTO deployment.requirement_evidence(provider_id,requirement_id,event_id) VALUES(p,req.id,ev);
    END IF;
  END IF;
  RETURN true;
END $$;

-- Translate the typed history back to the events understood by the
-- operations library. No diagnostic document is needed for recovery.
CREATE VIEW public.provider_progress AS
 SELECT pr.sequence,a.run_number AS attempt,e.id AS event_id,e.operation_id,c.change_number,e.occurred_at AS recorded_at,
   jsonb_build_object('tag',pr.tag) || CASE WHEN pr.tag IN ('DeploymentStarted','SelectionNotMade') THEN '{}'::jsonb
    ELSE jsonb_build_object('contents',CASE pr.tag
      WHEN 'StepCompleted' THEN to_jsonb(sr.step)
      WHEN 'RetiredDnsRecord' THEN jsonb_build_array(dns.hostname,dns.destination)
      WHEN 'DeploymentPlanned' THEN jsonb_build_array(g.store_path,base.commit_hash,coalesce((
        SELECT jsonb_agg(jsonb_build_object('serverName',x.server_name,'profileName',x.profile_name) ORDER BY x.position)
        FROM deployment.targets x WHERE (x.provider_id,x.plan_id)=(pl.provider_id,pl.id) AND x.position IS NOT NULL),'[]'::jsonb))
      WHEN 'ProfileInspected' THEN jsonb_build_array(ref.target,po.installed_path)
      WHEN 'InspectionFailed' THEN jsonb_build_array(ref.target,so.outcome='unreachable')
      WHEN 'VerificationFinished' THEN jsonb_build_array(ref.target,CASE v.result
        WHEN 'passed' THEN jsonb_build_object('tag','ChecksPassed')
        WHEN 'failed' THEN jsonb_build_object('tag','ChecksFailed','contents',v.explanation)
        WHEN 'skipped' THEN jsonb_build_object('tag','ChecksSkipped')
        WHEN 'unnecessary' THEN jsonb_build_object('tag','NoChecksRequired') END)
      WHEN 'TargetFailed' THEN jsonb_build_array(ref.target,jsonb_build_object('tag','Failure','contents',jsonb_build_array(f.failure_type,f.explanation)))
      WHEN 'MigrationCompleted' THEN jsonb_build_array(ref.target,m.source_server)
      WHEN 'MigrationAccepted' THEN jsonb_build_array(ref.target,m.source_server)
      WHEN 'RestorePrepared' THEN jsonb_build_array(ref.target,m.source_server,sp.snapshots)
      WHEN 'RestoreConfirmed' THEN jsonb_build_array(ref.target,sp.snapshots)
      ELSE ref.target END) END AS event
 FROM deployment.progress pr JOIN deployment.events e ON (e.provider_id,e.id)=(pr.provider_id,pr.event_id)
 JOIN deployment.attempts a ON (a.provider_id,a.operation_id,a.attempt_number)=(e.provider_id,e.operation_id,e.attempt_number)
 LEFT JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.attempt_id)=(a.provider_id,a.id)
 LEFT JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(a.provider_id,ap.plan_id)
 LEFT JOIN deployment.plan_inputs pi ON (pi.provider_id,pi.plan_id)=(a.provider_id,ap.plan_id)
 LEFT JOIN repository.revisions base ON base.id=pi.base_revision_id
 LEFT JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
 LEFT JOIN deployment.target_events te ON (te.provider_id,te.event_id)=(e.provider_id,e.id)
 LEFT JOIN deployment.targets t ON (t.provider_id,t.id)=(e.provider_id,te.target_id)
 LEFT JOIN deployment.confirmations c ON (c.provider_id,c.event_id)=(e.provider_id,e.id)
 LEFT JOIN deployment.step_results sr ON (sr.provider_id,sr.event_id)=(e.provider_id,e.id)
 LEFT JOIN deployment.retired_records dns ON (dns.provider_id,dns.event_id)=(e.provider_id,e.id)
 LEFT JOIN deployment.inspections i ON (i.provider_id,i.event_id)=(e.provider_id,e.id)
 LEFT JOIN deployment.server_observations so ON (so.provider_id,so.id)=(i.provider_id,i.observation_id)
 LEFT JOIN deployment.profile_observations po ON (po.provider_id,po.observation_id)=(i.provider_id,i.observation_id)
 LEFT JOIN deployment.failures f ON (f.provider_id,f.event_id)=(e.provider_id,e.id)
 LEFT JOIN deployment.verification_results v ON (v.provider_id,v.event_id)=(e.provider_id,e.id)
 LEFT JOIN deployment.migration_events m ON (m.provider_id,m.event_id)=(e.provider_id,e.id)
 LEFT JOIN LATERAL (SELECT coalesce(jsonb_agg(jsonb_build_array(volume,snapshot) ORDER BY position),'[]') AS snapshots
   FROM deployment.snapshots WHERE provider_id=m.provider_id AND event_id=m.event_id) sp ON true
 CROSS JOIN LATERAL (SELECT jsonb_build_object('serverName',coalesce(t.server_name,so.server_name),
   'profileName',coalesce(t.profile_name,po.profile_name)) AS target) ref
 WHERE pr.provider_id=repository.provider();

-- An overlapping request can reuse individual, completed requirements.
-- The operations library has just rechecked the installed profiles.
CREATE FUNCTION deployment.share(request text, path text, covered jsonb) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); a deployment.attempts; op uuid; rev uuid; g uuid; plan uuid; t uuid; item record;
  target_count integer:=0;
BEGIN
  SELECT r.* INTO STRICT a FROM deployment.attempts r JOIN deployment.client_requests c USING(provider_id,operation_id)
    WHERE r.provider_id=p AND c.public_request_id=request AND r.finished_at IS NULL;
  op:=a.operation_id;
  SELECT id INTO STRICT g FROM deployment.generations WHERE provider_id=p AND store_path=path;
  SELECT revision_id INTO STRICT rev FROM deployment.attempt_inputs WHERE (provider_id,attempt_id)=(p,a.id);
  FOR item IN SELECT done.*,origin.build_policy,origin.verification_policy,origin.migration_failure_policy
    FROM jsonb_array_elements(covered) x JOIN deployment.confirmed_profiles done
      ON (done.provider_id,done.generation_id,done.server_name,done.profile_name)=(p,g,x->>'serverName',x->>'profileName')
    JOIN deployment.deployments origin ON (origin.provider_id,origin.operation_id)=(p,done.deployment_id)
    JOIN deployment.deployments requested ON (requested.provider_id,requested.operation_id)=(p,op)
    JOIN deployment.operations o ON (o.provider_id,o.id)=(p,op)
    WHERE (done.deployment_id=op OR done.change_number>o.accepted_number)
      AND (origin.build_policy,origin.verification_policy,origin.migration_failure_policy)=
          (requested.build_policy,requested.verification_policy,requested.migration_failure_policy)
    LOOP
    target_count:=target_count+1;
    IF item.deployment_id=op THEN CONTINUE; END IF;
    IF plan IS NULL THEN
      plan:=deployment.new_plan(p,op,g,rev,NULL);
      INSERT INTO deployment.attempt_plans VALUES(p,a.id,plan);
    END IF;
    INSERT INTO deployment.targets(provider_id,plan_id,server_name,profile_name,action,expected_store_path)
      VALUES(p,plan,item.server_name,item.profile_name,item.action,item.expected_store_path) RETURNING id INTO t;
    INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject)
      SELECT p,t,requirement_number,requirement_type,subject FROM deployment.requirements
        WHERE (provider_id,target_id)=(p,item.target_id);
    INSERT INTO deployment.fulfilments(provider_id,requirement_id,confirmation_id)
      SELECT p,id,item.confirmation_id FROM deployment.requirements WHERE (provider_id,target_id)=(p,t);
  END LOOP;
  IF target_count<>jsonb_array_length(covered) THEN
    RAISE SQLSTATE 'Z0001';
  END IF;
  RETURN true;
EXCEPTION WHEN SQLSTATE 'Z0001' THEN
  -- Roll back the partial set before asking the worker to do all the work.
  RETURN false;
END $$;
