-- The VM uses the worker's progress writer and real clients. Control
-- each result independently of the DNS changes for the service itself.
\set ON_ERROR_STOP on
CREATE FUNCTION pg_temp.emit(run bigint, tag text, args jsonb, outputs jsonb DEFAULT NULL)
RETURNS boolean LANGUAGE sql AS $$
  SELECT deployment.progress_event(run,jsonb_build_object('tag',tag,'contents',args),outputs,NULL)
$$;
CREATE FUNCTION pg_temp.release(stage text, revision text, generation text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); op uuid; attempt uuid; run bigint; plan uuid;
  shop jsonb:='{"serverName":"node-b","profileName":"shop"}';
  machine jsonb; targets jsonb; outputs jsonb;
  key text:='shop-'||replace(stage,'-retry',''); retry boolean:=stage LIKE '%-retry';
BEGIN
  IF stage IN ('missing','unreachable') THEN
    PERFORM deployment.observe_profile(p,NULL,'node-b','shop',NULL,CASE WHEN stage='missing' THEN 'reachable' ELSE stage END);
    PERFORM deployment.changed(p,'inspection','node-b.shop','changed');
    RETURN;
  END IF;
  IF NOT retry THEN
    PERFORM deployment.submit(key,1,provider_url,provider_branch,revision,
      CASE WHEN stage='verify' THEN '{"tag":"Deploy","contents":[null,{"tag":"Environment","contents":["shop","node-b"]}]}'::jsonb
           ELSE '{"tag":"Deploy","contents":[null,{"tag":"Fleet"}]}'::jsonb END,NULL)
      FROM repository.configuration WHERE provider_id=p;
  END IF;
  SELECT operation_id INTO STRICT op FROM provider_request WHERE id=key;
  attempt:=deployment.claim(p,op);
  INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id)
    VALUES(p,attempt,repository.provider_revision(revision));
  SELECT id INTO STRICT run FROM provider_attempt WHERE attempt_id=attempt;
  IF retry THEN
    SELECT id INTO STRICT plan FROM deployment.plans WHERE (provider_id,deployment_id)=(p,op);
    INSERT INTO deployment.attempt_plans VALUES(p,attempt,plan);
    PERFORM pg_temp.emit(run,'ProfileInspected',jsonb_build_array(shop,'/nix/store/shop'));
  ELSE
    targets:=jsonb_build_array(shop);
    outputs:='["/nix/store/shop"]';
    IF stage<>'verify' THEN
      targets:='[{"serverName":"node-a","profileName":"system"},{"serverName":"node-b","profileName":"system"}]'::jsonb || targets;
      outputs:='["/nix/store/system-a","/nix/store/system-b"]'::jsonb || outputs;
    END IF;
    PERFORM pg_temp.emit(run,'DeploymentPlanned',jsonb_build_array(generation,NULL,targets),outputs);
    PERFORM pg_temp.emit(run,'DeploymentStarted',NULL);
    FOR machine IN SELECT value FROM jsonb_array_elements(targets) WHERE value->>'profileName'='system' LOOP
      PERFORM pg_temp.emit(run,'Activated',machine);
      PERFORM pg_temp.emit(run,'VerificationFinished',jsonb_build_array(machine,jsonb_build_object('tag','NoChecksRequired')));
      PERFORM pg_temp.emit(run,'TargetConfirmed',machine);
    END LOOP;
    PERFORM pg_temp.emit(run,'ProfileInspected',jsonb_build_array(shop,'/nix/store/shop'));
    PERFORM pg_temp.emit(run,'Activated',shop);
  END IF;
  IF stage='health' THEN
    PERFORM pg_temp.emit(run,'VerificationFinished',jsonb_build_array(shop,
      jsonb_build_object('tag','ChecksFailed','contents','Shop health check failed')));
  ELSE
    PERFORM pg_temp.emit(run,'VerificationFinished',jsonb_build_array(shop,jsonb_build_object('tag','ChecksPassed')));
    IF stage='verify' THEN
      PERFORM pg_temp.emit(run,'ApplicationVerified',shop);
      UPDATE provider_request SET success=true,result='Application verified.' WHERE id=key;
      RETURN;
    ELSIF stage='dns' THEN
      PERFORM pg_temp.emit(run,'TargetFailed',jsonb_build_array(shop,
        jsonb_build_object('tag','Failure','contents',jsonb_build_array('Dns','Shop DNS update failed'))));
    ELSE
      PERFORM pg_temp.emit(run,'DnsCompleted',shop);
      PERFORM pg_temp.emit(run,'TargetConfirmed',shop);
      UPDATE provider_request SET success=true,result='Completed.' WHERE id=key;
      IF retry AND (SELECT array_agg(server_name || '.' || profile_name || '-' || attempt_number ORDER BY server_name,profile_name,attempt_number)
          FROM deployment.deployment_history WHERE provider_id=p AND operation_id=op AND confirmation_id IS NOT NULL)
          IS DISTINCT FROM ARRAY['node-a.system-1','node-b.shop-2','node-b.system-1'] THEN
        RAISE EXCEPTION 'Check the history of %. The first attempt confirmed both systems and only the retry confirmed the shop.',key;
      END IF;
      IF retry AND NOT EXISTS (SELECT FROM deployment.failures f JOIN deployment.events e
          ON (e.provider_id,e.id)=(f.provider_id,f.event_id)
          WHERE (e.provider_id,e.operation_id,e.attempt_number)=(p,op,1)
            AND f.explanation=CASE stage WHEN 'health-retry' THEN 'Shop health check failed' ELSE 'Shop DNS update failed' END) THEN
        RAISE EXCEPTION 'The retry of % lost the original shop failure.',key;
      END IF;
      RETURN;
    END IF;
  END IF;
  PERFORM deployment.stop_attempt(p,attempt,'failed');
  IF EXISTS (SELECT FROM deployment.deployment_history WHERE provider_id=p AND operation_id=op
      AND profile_name='shop' AND confirmation_id IS NOT NULL) THEN
    RAISE EXCEPTION 'The failed shop target of % could satisfy another request.',key;
  END IF;
END $$;
SELECT pg_temp.release(:'stage',:'revision',:'generation');
SELECT configured_generation,confirmed_generation,coalesce(failure,''),server_outcome,profile_outcome
  FROM deployment.server_status WHERE server_name='node-b' AND profile_name='shop';
