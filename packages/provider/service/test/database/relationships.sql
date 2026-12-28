-- Observe these relationships in the original, backup and transferred
-- databases. Roll back every repair, even the ones that PostgreSQL allows.
BEGIN;
DO $$
DECLARE
  a deployment.attempt_plans%ROWTYPE;
  b deployment.attempt_plans%ROWTYPE;
  project uuid;
  other uuid;
  h uuid;
  target uuid;
  unrelated uuid;
  e uuid;
  released bigint;
  other_consumer uuid;
  other_source uuid;
  other_user uuid;
  other_account uuid;
  other_generation uuid;
  accepted deployment.preparations%ROWTYPE;
BEGIN
  SELECT ap.* INTO STRICT a FROM deployment.attempt_plans ap JOIN deployment.client_requests r USING(provider_id,operation_id)
    WHERE public_request_id='pilot';
  SELECT ap.* INTO STRICT b FROM deployment.attempt_plans ap JOIN deployment.client_requests r USING(provider_id,operation_id)
    WHERE public_request_id='progress';
  SELECT id INTO STRICT target FROM deployment.targets WHERE plan_id=a.plan_id;
  SELECT id INTO STRICT unrelated FROM deployment.targets WHERE plan_id=b.plan_id AND profile_name='shop';
  SELECT id INTO STRICT project FROM repository.projects WHERE organisation='org' AND name='app';
  SELECT id INTO STRICT other FROM repository.providers WHERE name='other';
  INSERT INTO repository.consumers(provider_id,kind) VALUES(other,'provider') RETURNING id INTO other_consumer;
  INSERT INTO repository.sources(provider_id,consumer_id,repository_id,branch,flake_root)
    SELECT other,other_consumer,repository_id,branch,flake_root FROM repository.sources
    WHERE id=(SELECT source_id FROM deployment.client_requests WHERE operation_id=a.operation_id)
    RETURNING id INTO STRICT other_source;
  INSERT INTO identity.users(display_name) VALUES('Other operator') RETURNING id INTO other_user;
  INSERT INTO identity.accounts(user_id,issuer_id,external_account_id,username)
    SELECT other_user,issuer_id,'other-operator','other' FROM identity.accounts WHERE login_number=1
    RETURNING id INTO STRICT other_account;
  INSERT INTO deployment.generations(provider_id,store_path,entry_point)
    VALUES(other,'/nix/store/other-provider','deploy') RETURNING id INTO other_generation;
  SELECT r.* INTO STRICT accepted FROM deployment.preparations r JOIN deployment.client_requests c
    ON (c.provider_id,c.operation_id)=(r.provider_id,r.accepting_operation_id) WHERE c.public_request_id='accept-again';
  BEGIN
    UPDATE deployment.client_requests SET source_id=other_source WHERE operation_id=a.operation_id;
    RAISE EXCEPTION 'The request accepted a source belonging to another provider';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.client_requests SET source_id=NULL WHERE operation_id=a.operation_id;
    RAISE EXCEPTION 'The request lost its source';
  EXCEPTION WHEN not_null_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.client_requests SET account_id=other_account WHERE operation_id=a.operation_id;
    RAISE EXCEPTION 'The request accepted another user’s account';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    DELETE FROM deployment.operations WHERE id=a.operation_id;
    RAISE EXCEPTION 'Deleting the operation left an orphaned request';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    INSERT INTO deployment.attempts(provider_id,operation_id,installation_id,attempt_number)
      SELECT provider_id,operation_id,installation_id,attempt_number FROM deployment.attempts
      WHERE operation_id=a.operation_id AND attempt_number=a.attempt_number;
    RAISE EXCEPTION 'The operation accepted a duplicate attempt number';
  EXCEPTION WHEN unique_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.pinned_generations SET generation_id=other_generation WHERE deployment_id=a.operation_id;
    RAISE EXCEPTION 'The deployment accepted another provider’s generation';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.preparations SET generation_id=(SELECT generation_id FROM deployment.plans WHERE id=b.plan_id)
      WHERE id=accepted.id;
    RAISE EXCEPTION 'The accepted preparation no longer matches its pin';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.preparations SET accepting_operation_id=accepted.accepting_operation_id
      WHERE id<>accepted.id AND generation_id=accepted.generation_id AND accepting_operation_id IS NOT NULL;
    RAISE EXCEPTION 'One deployment accepted two preparations';
  EXCEPTION WHEN unique_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.preparations SET consumed_at=NULL WHERE id=accepted.id;
    RAISE EXCEPTION 'The accepted preparation lost its acceptance time';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.preparations SET accepting_operation_id=NULL WHERE id=accepted.id;
    RAISE EXCEPTION 'The accepted preparation lost its accepting operation';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.attempt_plans SET plan_id=b.plan_id WHERE operation_id=a.operation_id;
    RAISE EXCEPTION 'An attempt accepted a plan from a different operation';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  INSERT INTO deployment.events(provider_id,operation_id,sequence_number,event_type)
    VALUES (a.provider_id,a.operation_id,80001,'progress') RETURNING id INTO e;
  BEGIN
    INSERT INTO deployment.target_events(provider_id,event_id,target_id,action,operation_id,attempt_number,plan_id)
      VALUES (a.provider_id,e,target,'observed',a.operation_id,a.attempt_number,a.plan_id);
    RAISE EXCEPTION 'An event without an attempt received a target';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  INSERT INTO deployment.events(provider_id,operation_id,attempt_number,sequence_number,event_type)
    VALUES (a.provider_id,a.operation_id,a.attempt_number,80002,'progress') RETURNING id INTO e;
  INSERT INTO deployment.target_events(provider_id,event_id,target_id,action,operation_id,attempt_number,plan_id)
    VALUES (a.provider_id,e,target,'observed',a.operation_id,a.attempt_number,a.plan_id);
  BEGIN
    UPDATE deployment.target_events SET target_id=unrelated WHERE event_id=e;
    RAISE EXCEPTION 'A target event accepted a target from another plan';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.target_events SET provider_id=other WHERE event_id=e;
    RAISE EXCEPTION 'A target event was reassigned to another provider';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  INSERT INTO deployment.project_updates(provider_id,operation_id,project_id) VALUES(a.provider_id,a.operation_id,project);
  INSERT INTO deployment.project_update_results(provider_id,operation_id,attempt_number,project_id,outcome)
    VALUES(a.provider_id,a.operation_id,a.attempt_number,project,'unchanged');
  BEGIN
    UPDATE deployment.project_update_results SET operation_id=b.operation_id,attempt_number=b.attempt_number WHERE operation_id=a.operation_id;
    RAISE EXCEPTION 'A project update moved to an operation that did not request it';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.project_update_results SET attempt_number=80003 WHERE operation_id=a.operation_id;
    RAISE EXCEPTION 'A project update lost its attempt';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES(a.provider_id,a.operation_id,'operator') RETURNING id INTO h;
  INSERT INTO deployment.hold_targets(provider_id,hold_id,target_id,operation_id,plan_id)
    VALUES(a.provider_id,h,target,a.operation_id,a.plan_id);
  BEGIN
    UPDATE deployment.hold_targets SET operation_id=b.operation_id,plan_id=b.plan_id,target_id=unrelated WHERE hold_id=h;
    RAISE EXCEPTION 'A hold accepted another deployment’s target';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  INSERT INTO deployment.events(provider_id,operation_id,sequence_number,event_type)
    VALUES (b.provider_id,b.operation_id,80004,'released') RETURNING sequence_number INTO released;
  BEGIN
    UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_sequence=released WHERE id=h;
    RAISE EXCEPTION 'An unrelated event released the hold';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  BEGIN
    UPDATE deployment.holds SET released_at=clock_timestamp() WHERE id=h;
    RAISE EXCEPTION 'A hold was released without a resolution';
  EXCEPTION WHEN check_violation THEN NULL; END;
  INSERT INTO deployment.events(provider_id,operation_id,sequence_number,event_type)
    VALUES (a.provider_id,a.operation_id,80005,'released') RETURNING sequence_number INTO released;
  UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_sequence=released WHERE id=h;
END $$;
ROLLBACK;
