-- The Haskell fixture saves each event using the worker's progress writer.
-- Independently check which attempt received credit for each target.
\set ON_ERROR_STOP on
SELECT set_config('fixture.stage',:'stage',false) AS stage_name \gset
DO $$
DECLARE stage text:=current_setting('fixture.stage'); p uuid; op uuid;
  key text:='shop-'||replace(stage,'-retry','');
BEGIN
  IF stage IN ('missing','unreachable') THEN RETURN; END IF;
  SELECT provider_id,operation_id INTO STRICT p,op FROM deployment.client_requests WHERE public_request_id=key;
  IF stage IN ('health','dns','verify') AND EXISTS (
      SELECT FROM deployment.deployment_history WHERE provider_id=p AND operation_id=op
      AND profile_name='shop' AND confirmation_id IS NOT NULL) THEN
    RAISE EXCEPTION 'The failed or incomplete shop target of % could satisfy another request.',key;
  END IF;
  IF stage LIKE '%-retry' THEN
    IF (SELECT array_agg(server_name || '.' || profile_name || '-' || attempt_number ORDER BY server_name,profile_name,attempt_number)
        FROM deployment.deployment_history WHERE provider_id=p AND operation_id=op AND confirmation_id IS NOT NULL)
        IS DISTINCT FROM ARRAY['node-a.system-1','node-b.shop-2','node-b.system-1'] THEN
      RAISE EXCEPTION 'Check the history of %. The first attempt confirmed both systems and only the retry confirmed the shop.',key;
    END IF;
    IF NOT EXISTS (SELECT FROM deployment.failures f JOIN deployment.events e
        ON (e.provider_id,e.id)=(f.provider_id,f.event_id)
        WHERE (e.provider_id,e.operation_id,e.attempt_number)=(p,op,1)
          AND f.explanation=CASE stage WHEN 'health-retry' THEN 'Shop health check failed' ELSE 'Shop DNS update failed' END) THEN
      RAISE EXCEPTION 'The retry of % lost the original shop failure.',key;
    END IF;
  END IF;
END $$;
SELECT configured_generation,confirmed_generation,coalesce(failure,''),server_outcome,profile_outcome
  FROM deployment.server_status WHERE server_name='node-b' AND profile_name='shop';
