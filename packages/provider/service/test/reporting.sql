-- Build a long history ending in only a few outstanding requests. Use
-- ordinary writes, including the constraint triggers and change order.
DO $$
DECLARE p uuid; g uuid; r uuid; worker uuid; job uuid; run uuid; plan uuid; target uuid; req uuid; event uuid;
BEGIN
  SELECT provider_id,installation_id INTO p,worker FROM local.authority;
  SELECT generation_id,provider_revision_id INTO g,r FROM deployment.plans WHERE provider_id=p LIMIT 1;
  FOR n IN 1..1500 LOOP
    INSERT INTO deployment.operations(provider_id,kind) VALUES(p,'deploy') RETURNING id INTO job;
    INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope) VALUES(p,job,'exact','fleet');
    INSERT INTO deployment.pinned_generations VALUES(p,job,g);
    INSERT INTO deployment.attempts(provider_id,operation_id,installation_id,attempt_number)
      VALUES(p,job,worker,1) RETURNING id INTO run;
    plan:=deployment.new_plan(p,job,g,r,NULL);
    INSERT INTO deployment.attempt_plans VALUES(p,run,plan);
    INSERT INTO deployment.targets(provider_id,plan_id,server_name,profile_name,action,expected_store_path)
      VALUES(p,plan,'node-'||(n%50),'api','install','/nix/store/api') RETURNING id INTO target;
    INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject)
      VALUES(p,target,1,'activation','api') RETURNING id INTO req;
    PERFORM deployment.record_event(p,job,1,'started');
    event:=deployment.record_event(p,job,1,'succeeded');
    INSERT INTO deployment.target_events VALUES(p,event,target,1,'succeeded');
    INSERT INTO deployment.requirement_evidence(provider_id,requirement_id,event_id) VALUES(p,req,event);
    event:=deployment.record_event(p,job,1,'confirmed');
    INSERT INTO deployment.target_events VALUES(p,event,target,NULL,'confirmed');
    INSERT INTO deployment.confirmations(provider_id,target_id,event_id) VALUES(p,target,event);
    PERFORM deployment.stop_attempt(p,run,'succeeded');
    UPDATE deployment.operations SET completed_at=clock_timestamp(),outcome='succeeded' WHERE (provider_id,id)=(p,job);
  END LOOP;
END $$;
ANALYSE;
SELECT provider_id AS p,operation_id AS op FROM deployment.attempts ORDER BY run_number DESC LIMIT 1 \gset
EXPLAIN (ANALYSE,BUFFERS,TIMING OFF)
  SELECT id FROM deployment.eligible_operations WHERE provider_id=:'p' LIMIT 1;
EXPLAIN (ANALYSE,BUFFERS,TIMING OFF)
  SELECT * FROM deployment.events WHERE provider_id=:'p' AND operation_id=:'op' AND sequence_number>1
    ORDER BY sequence_number LIMIT 50;
EXPLAIN (ANALYSE,BUFFERS,TIMING OFF)
  SELECT * FROM deployment.confirmed_profiles WHERE provider_id=:'p' AND server_name='node-1' AND profile_name='api';
