ALTER TABLE handoff.moves ADD COLUMN handoff_id identity.nonempty NOT NULL;
ALTER TABLE handoff.moves ADD UNIQUE(provider_id,handoff_id);
ALTER TABLE handoff.moves ADD COLUMN evidence deployment.digest NOT NULL;
ALTER TABLE handoff.moves ADD COLUMN manual boolean NOT NULL DEFAULT false;
ALTER TABLE handoff.moves ADD COLUMN next_epoch deployment.number NOT NULL;
ALTER TABLE handoff.generations ADD COLUMN position integer;
CREATE TABLE handoff.prepared_inputs (
  provider_id uuid, move_id uuid, generation_id uuid,
  selected_id uuid, inputs_path deployment.store_path NOT NULL, position integer NOT NULL,
  PRIMARY KEY(provider_id,move_id,generation_id), UNIQUE(provider_id,move_id,position),
  FOREIGN KEY(provider_id,move_id) REFERENCES handoff.moves,
  FOREIGN KEY(provider_id,generation_id) REFERENCES deployment.generations,
  FOREIGN KEY(provider_id,selected_id) REFERENCES deployment.generations
);
CREATE TABLE handoff.starting_files (
  provider_id uuid, move_id uuid, path identity.nonempty, original_hash text, position integer NOT NULL,
  PRIMARY KEY(provider_id,move_id,path), UNIQUE(provider_id,move_id,position),
  FOREIGN KEY(provider_id,move_id) REFERENCES handoff.moves
);
CREATE TRIGGER keep_preparations BEFORE UPDATE OR DELETE ON handoff.prepared_inputs
 FOR EACH ROW EXECUTE FUNCTION deployment.retain_history();
CREATE TRIGGER keep_starting_files BEFORE UPDATE OR DELETE ON handoff.starting_files
 FOR EACH ROW EXECUTE FUNCTION deployment.retain_history();
CREATE TRIGGER close_move BEFORE UPDATE OR DELETE ON handoff.moves
 FOR EACH ROW EXECUTE FUNCTION deployment.close_once('closed_at');

CREATE FUNCTION handoff.manifest(p uuid, move uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT jsonb_build_object(
   'proposed',g.store_path,
   'numbered',COALESCE((SELECT jsonb_agg(jsonb_build_array(l.generation_number,v.store_path) ORDER BY l.generation_number DESC)
     FROM handoff.profile_links l JOIN deployment.generations v ON (v.provider_id,v.id)=(p,l.generation_id)
     WHERE (l.provider_id,l.move_id)=(p,move)),'[]'),
   'selected',(SELECT generation_number FROM handoff.selections WHERE (provider_id,move_id)=(p,move)),
   'preparations',COALESCE((SELECT jsonb_agg(jsonb_build_object('store',v.store_path,'selected',s.store_path,'inputs',i.inputs_path) ORDER BY i.position)
     FROM handoff.prepared_inputs i JOIN deployment.generations v ON (v.provider_id,v.id)=(p,i.generation_id)
     LEFT JOIN deployment.generations s ON (s.provider_id,s.id)=(p,i.selected_id)
     WHERE (i.provider_id,i.move_id)=(p,move)),'[]'),
   'required',COALESCE((SELECT jsonb_agg(v.store_path ORDER BY l.position)
     FROM handoff.generations l JOIN deployment.generations v ON (v.provider_id,v.id)=(p,l.generation_id)
     WHERE (l.provider_id,l.move_id,l.purpose)=(p,move,'requested')),'[]'),
   'starting',COALESCE((SELECT jsonb_agg(jsonb_build_array(path,original_hash) ORDER BY position)
     FROM handoff.starting_files WHERE (provider_id,move_id)=(p,move)),'[]'))
 FROM handoff.moves m JOIN deployment.generations g ON (g.provider_id,g.id)=(p,m.generation_id)
 WHERE (m.provider_id,m.id)=(p,move)
$$;
CREATE VIEW public.provider_move AS
 SELECT m.handoff_id,r.commit_hash AS reviewed_commit,s.server_name AS source_node,d.server_name AS destination_node,
   c.public_request_id AS request_id,handoff.manifest(m.provider_id,m.id) AS generations,encode(m.evidence,'hex') AS evidence,
   m.id AS move_id,m.deployment_id,m.next_epoch,m.manual
 FROM handoff.moves m JOIN repository.revisions r ON m.reviewed_revision_id=r.id
 JOIN handoff.installations s ON (s.provider_id,s.id)=(m.provider_id,m.source_installation_id)
 JOIN handoff.installations d ON (d.provider_id,d.id)=(m.provider_id,m.destination_installation_id)
 LEFT JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(m.provider_id,m.deployment_id)
 WHERE m.provider_id=repository.provider();

CREATE FUNCTION handoff.step(p uuid,move uuid,who uuid,stage text,result text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  PERFORM FROM handoff.moves WHERE (provider_id,id)=(p,move) FOR NO KEY UPDATE;
  SELECT max(attempt_number) INTO n FROM handoff.steps
    WHERE (provider_id,move_id,installation_id,step_type)=(p,move,who,stage);
  IF n IS NOT NULL THEN
    IF EXISTS(SELECT FROM handoff.steps WHERE (provider_id,move_id,installation_id,step_type,attempt_number)=
      (p,move,who,stage,n) AND outcome='succeeded') THEN RETURN; END IF;
    IF result IS NOT NULL THEN
      UPDATE handoff.steps SET completed_at=clock_timestamp(),outcome=result WHERE
        (provider_id,move_id,installation_id,step_type,attempt_number)=(p,move,who,stage,n) AND completed_at IS NULL;
      IF FOUND THEN RETURN; END IF;
    ELSE
      UPDATE handoff.steps SET completed_at=clock_timestamp(),outcome='interrupted' WHERE
        (provider_id,move_id,installation_id,step_type,attempt_number)=(p,move,who,stage,n) AND completed_at IS NULL;
    END IF;
  END IF;
  INSERT INTO handoff.steps(provider_id,move_id,installation_id,step_type,attempt_number,completed_at,outcome)
    VALUES(p,move,who,stage,coalesce(n,0)+1,CASE WHEN result IS NOT NULL THEN clock_timestamp() END,result);
END $$;

CREATE FUNCTION handoff.prepare() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); s local.provider_handoff_source; auth local.authority; op uuid; dest uuid; run uuid;
  rev uuid; g uuid; move uuid; h uuid; x jsonb:=NEW.generations;
BEGIN
  SELECT * INTO STRICT s FROM local.provider_handoff_source WHERE (handoff_id,reviewed_commit,source_node,destination_node)=
    (NEW.handoff_id,NEW.reviewed_commit,NEW.source_node,NEW.destination_node);
  SELECT * INTO STRICT auth FROM local.authority WHERE provider_id=p AND mode='active' FOR UPDATE;
  UPDATE handoff.installations SET server_name=NEW.source_node WHERE (provider_id,id)=(p,auth.installation_id);
  INSERT INTO handoff.installations(provider_id,server_name) VALUES(p,NEW.destination_node) RETURNING id INTO dest;
  rev:=repository.provider_revision(NEW.reviewed_commit);
  g:=deployment.generation(p,x->>'proposed');
  IF NEW.request_id IS NOT NULL THEN
    SELECT operation_id INTO STRICT op FROM deployment.client_requests WHERE provider_id=p AND public_request_id=NEW.request_id;
  ELSE
    INSERT INTO deployment.operations(provider_id,kind,priority) VALUES(p,'deploy',20) RETURNING id INTO op;
    INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,scope) VALUES(p,op,'exact','fleet');
    PERFORM deployment.record_event(p,op,NULL,'accepted');
  END IF;
  INSERT INTO deployment.pinned_generations VALUES (p,op,g) ON CONFLICT DO NOTHING;
  IF NOT EXISTS (SELECT FROM deployment.pinned_generations WHERE (provider_id,deployment_id,generation_id)=(p,op,g)) THEN
    RAISE EXCEPTION 'The move would replace a reviewed generation' USING ERRCODE='23514';
  END IF;
  SELECT id INTO run FROM deployment.attempts WHERE (provider_id,operation_id)=(p,op) AND finished_at IS NULL;
  IF run IS NULL THEN
    run:=deployment.claim(p,op);
    IF run IS NULL THEN RAISE EXCEPTION 'Check the publisher and outstanding work before moving the service'; END IF;
    INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id) VALUES(p,run,rev);
  END IF;
  PERFORM deployment.stop_attempt(p,run,'paused');
  INSERT INTO handoff.moves(provider_id,deployment_id,source_installation_id,destination_installation_id,generation_id,
      base_revision_id,reviewed_revision_id,deadline,handoff_id,evidence,next_epoch,manual)
    VALUES(p,op,auth.installation_id,dest,g,repository.provider_revision(s.base_commit),rev,s.deadline,NEW.handoff_id,
        decode(NEW.evidence,'hex'),auth.ownership_epoch+1,coalesce(NEW.manual,false)) RETURNING id INTO move;
  INSERT INTO handoff.profile_links SELECT p,move,(pair->>0)::bigint,deployment.generation(p,pair->>1)
    FROM jsonb_array_elements(x->'numbered') pair;
  IF x->>'selected' IS NOT NULL THEN INSERT INTO handoff.selections VALUES(p,move,(x->>'selected')::bigint); END IF;
  INSERT INTO handoff.prepared_inputs SELECT p,move,deployment.generation(p,review->>'store'),
    deployment.generation(p,review->>'selected'),review->>'inputs',n FROM jsonb_array_elements(x->'preparations') WITH ORDINALITY i(review,n);
  INSERT INTO handoff.starting_files SELECT p,move,pair->>0,pair->>1,n FROM jsonb_array_elements(x->'starting') WITH ORDINALITY i(pair,n);
  INSERT INTO handoff.generations SELECT p,move,deployment.generation(p,path),'requested',n
    FROM jsonb_array_elements_text(x->'required') WITH ORDINALITY i(path,n);
  INSERT INTO handoff.generations(provider_id,move_id,generation_id,purpose)
    SELECT p,move,g,'proposed' UNION SELECT p,move,generation_id,'prepared' FROM handoff.prepared_inputs WHERE move_id=move
    UNION SELECT p,move,generation_id,'retained' FROM handoff.profile_links WHERE move_id=move
    UNION SELECT p,move,generation_id,'selected' FROM handoff.profile_links JOIN handoff.selections USING(provider_id,move_id,generation_number) WHERE move_id=move;
  IF handoff.manifest(p,move)<>x THEN RAISE EXCEPTION 'The saved generation list differs from the reviewed list'; END IF;
  h:=deployment.hold(p,op,'move','Waiting for the new installation to take responsibility.',NULL);
  INSERT INTO deployment.move_holds VALUES(p,h,move);
  INSERT INTO local.transfer_credentials(provider_id,move_id,credential_version,credential_hash,expires_at)
    VALUES(p,move,1,decode(s.token_hash,'hex'),s.deadline);
  UPDATE local.authority SET mode='buffering',move_id=move WHERE provider_id=p;
  PERFORM handoff.step(p,move,auth.installation_id,'prepare','succeeded');
  PERFORM handoff.step(p,move,auth.installation_id,'pause','succeeded');
  RETURN NEW;
END $$;
CREATE TRIGGER prepare_move INSTEAD OF INSERT ON public.provider_move FOR EACH ROW EXECUTE FUNCTION handoff.prepare();

-- Only a published generation carried by this move may be retried after
-- the branch advances. Unused preparations still need current review.
CREATE FUNCTION deployment.transferred_pin(op uuid) RETURNS text LANGUAGE sql STABLE AS $$
 SELECT g.store_path FROM local.provider_handoff_destination d
 JOIN handoff.moves m ON m.handoff_id=d.handoff_id AND m.provider_id=repository.provider()
 JOIN deployment.deployments dep ON (dep.provider_id,dep.operation_id)=(m.provider_id,op)
 JOIN deployment.pinned_generations pin ON (pin.provider_id,pin.deployment_id)=(m.provider_id,op)
 JOIN deployment.generations g ON (g.provider_id,g.id)=(m.provider_id,pin.generation_id)
 JOIN deployment.operations o ON (o.provider_id,o.id)=(m.provider_id,op)
 WHERE d.owned AND d.retired AND dep.generation_policy='exact' AND dep.scope IN ('servers','profile')
   AND o.accepted_at<=m.created_at AND EXISTS(SELECT FROM handoff.profile_links l
       WHERE (l.provider_id,l.move_id,l.generation_id)=(m.provider_id,m.id,g.id))
   AND EXISTS (SELECT FROM deployment.publications pub JOIN deployment.selections sel
      ON (sel.provider_id,sel.publication_id)=(m.provider_id,pub.id)
      WHERE (pub.provider_id,pub.operation_id,pub.generation_id)=(m.provider_id,op,g.id))
$$;

CREATE FUNCTION local.advance_source() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); m handoff.moves; who uuid;
BEGIN
  SELECT * INTO m FROM handoff.moves WHERE (provider_id,handoff_id)=(p,NEW.handoff_id) AND closed_at IS NULL;
  IF NOT FOUND THEN RETURN NEW; END IF;
  who:=m.source_installation_id;
  IF NEW.token_hash IS DISTINCT FROM OLD.token_hash THEN
    UPDATE local.transfer_credentials SET revoked_at=clock_timestamp() WHERE provider_id=p AND move_id=m.id
      AND consumed_at IS NULL AND revoked_at IS NULL;
    IF NEW.token_hash IS NOT NULL THEN
      INSERT INTO local.transfer_credentials(provider_id,move_id,credential_version,credential_hash,expires_at)
        VALUES(p,m.id,NEW.renewal_generation+1,decode(NEW.token_hash,'hex'),NEW.deadline);
    END IF;
  END IF;
  IF OLD.phase IS DISTINCT FROM NEW.phase THEN
    CASE NEW.phase
    WHEN 'transferred' THEN
      UPDATE local.transfer_credentials SET consumed_at=clock_timestamp() WHERE provider_id=p AND move_id=m.id
        AND credential_hash=decode(NEW.token_hash,'hex') AND consumed_at IS NULL AND revoked_at IS NULL AND expires_at>clock_timestamp();
      IF NOT FOUND THEN RAISE EXCEPTION 'Renew the credential for this move before transferring responsibility'; END IF;
      UPDATE local.authority SET mode='retired' WHERE (provider_id,installation_id,move_id,mode)=(p,who,m.id,'buffering')
        AND ownership_epoch+1=m.next_epoch;
      IF NOT FOUND THEN RAISE EXCEPTION 'Check the current installation and ownership number before transferring responsibility'; END IF;
      INSERT INTO handoff.receipts(provider_id,move_id,ownership_epoch) VALUES(p,m.id,m.next_epoch);
      PERFORM handoff.step(p,m.id,who,'transfer','succeeded');
    WHEN 'cancelled' THEN
      PERFORM handoff.step(p,m.id,who,'cancel','succeeded');
      UPDATE handoff.moves SET closed_at=clock_timestamp() WHERE provider_id=p AND id=m.id;
      UPDATE local.authority SET mode='active',move_id=NULL WHERE (provider_id,installation_id,move_id,mode)=(p,who,m.id,'buffering');
      IF NOT FOUND THEN RAISE EXCEPTION 'Check which installation owns this move before cancelling it'; END IF;
      PERFORM deployment.hold(p,m.deployment_id,'move',NULL,NULL);
      IF NOT EXISTS(SELECT FROM deployment.client_requests WHERE (provider_id,operation_id)=(p,m.deployment_id)) THEN
        UPDATE deployment.operations SET outcome='cancelled',completed_at=clock_timestamp() WHERE (provider_id,id)=(p,m.deployment_id);
      END IF;
    WHEN 'published' THEN PERFORM handoff.step(p,m.id,who,'publish','succeeded');
    WHEN 'publishing' THEN PERFORM handoff.step(p,m.id,who,'publish',NULL);
    ELSE NULL;
    END CASE;
  END IF;
  IF NEW.staged AND NOT OLD.staged THEN
    PERFORM handoff.step(p,m.id,who,'database','succeeded');
    PERFORM handoff.step(p,m.id,who,'copy','succeeded');
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER advance_source AFTER UPDATE ON local.provider_handoff_source
 FOR EACH ROW EXECUTE FUNCTION local.advance_source();

-- A manual move ends with retirement. A queued deployment remains
-- open until the worker has applied the rest of its original scope.
CREATE FUNCTION handoff.record_selection(ref text, selected bigint) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); m handoff.moves; publication uuid;
BEGIN
  SELECT * INTO STRICT m FROM handoff.moves WHERE (provider_id,handoff_id)=(p,ref);
  INSERT INTO deployment.publications(provider_id,operation_id,generation_id,base_revision_id,
      proposed_revision_id,confirmed_revision_id,confirmed_at)
    VALUES(p,m.deployment_id,m.generation_id,m.base_revision_id,m.reviewed_revision_id,m.reviewed_revision_id,clock_timestamp())
    RETURNING id INTO publication;
  INSERT INTO deployment.selections(provider_id,publication_id,generation_number) VALUES(p,publication,selected);
  RETURN true;
END $$;

CREATE FUNCTION local.advance_destination() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); m handoff.moves; who uuid; run uuid;
BEGIN
  IF NOT NEW.restored THEN RETURN NEW; END IF;
  SELECT * INTO STRICT m FROM handoff.moves WHERE (provider_id,handoff_id)=(p,NEW.handoff_id);
  who:=m.destination_installation_id;
  IF NEW.receipt_received AND NOT OLD.receipt_received THEN
    UPDATE local.authority SET ownership_epoch=m.next_epoch WHERE (provider_id,installation_id,move_id,mode)=(p,who,m.id,'paused')
      AND ownership_epoch+1=m.next_epoch;
    IF NOT FOUND THEN RAISE EXCEPTION 'The receipt does not follow the last ownership number for this installation'; END IF;
  END IF;
  IF NEW.owned AND NOT OLD.owned THEN
    IF NOT NEW.receipt_received THEN RAISE EXCEPTION 'Check the transfer receipt before opening this installation'; END IF;
    UPDATE local.authority SET mode='receiving' WHERE (provider_id,installation_id,move_id,ownership_epoch)=(p,who,m.id,m.next_epoch);
    IF NOT FOUND THEN RAISE EXCEPTION 'Check the local ownership number before opening this installation'; END IF;
    IF m.manual THEN
      INSERT INTO deployment.attempts(provider_id,operation_id,installation_id,attempt_number)
        SELECT p,m.deployment_id,who,max(attempt_number)+1 FROM deployment.attempts
          WHERE (provider_id,operation_id)=(p,m.deployment_id) RETURNING id INTO run;
      INSERT INTO deployment.attempt_inputs(provider_id,attempt_id,revision_id) VALUES(p,run,m.reviewed_revision_id);
    END IF;
    INSERT INTO handoff.receipts(provider_id,move_id,ownership_epoch,acknowledged_at) VALUES(p,m.id,m.next_epoch,clock_timestamp());
    PERFORM handoff.step(p,m.id,m.source_installation_id,stage,'succeeded') FROM unnest(ARRAY['database','copy','publish','transfer']) stage;
    PERFORM handoff.step(p,m.id,who,stage,'succeeded') FROM unnest(ARRAY['database','verify','select']) stage;
  END IF;
  IF NEW.retired AND NOT OLD.retired THEN
    UPDATE local.authority SET mode='active',move_id=NULL WHERE (provider_id,installation_id,move_id,mode)=(p,who,m.id,'receiving');
    IF NOT FOUND THEN RAISE EXCEPTION 'The new server has no ownership receipt for this move'; END IF;
    UPDATE handoff.installations SET retired_at=clock_timestamp() WHERE (provider_id,id)=(p,m.source_installation_id);
    UPDATE handoff.moves SET closed_at=clock_timestamp() WHERE (provider_id,id)=(p,m.id);
    PERFORM handoff.step(p,m.id,who,stage,'succeeded') FROM unnest(ARRAY['dns','forward','retire']) stage;
    PERFORM deployment.hold(p,m.deployment_id,'move',NULL,NULL);
    IF m.manual THEN
      SELECT id INTO STRICT run FROM deployment.attempts WHERE (provider_id,operation_id,installation_id)=(p,m.deployment_id,who)
        AND finished_at IS NULL;
      PERFORM deployment.stop_attempt(p,run,'succeeded');
      UPDATE deployment.operations SET completed_at=clock_timestamp(),outcome='succeeded' WHERE (provider_id,id)=(p,m.deployment_id);
    ELSE
      UPDATE deployment.operations SET priority=20 WHERE (provider_id,id)=(p,m.deployment_id);
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER advance_destination AFTER UPDATE ON local.provider_handoff_destination
 FOR EACH ROW EXECUTE FUNCTION local.advance_destination();
