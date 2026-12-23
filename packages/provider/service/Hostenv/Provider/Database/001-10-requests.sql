-- The transport supplies an already parsed version 1 task. Store the facts
-- used to execute it, and build the wire representation at the boundary.
CREATE TABLE deployment.request_sources (
  provider_id uuid, operation_id uuid, source_id uuid NOT NULL,
  account_id uuid NOT NULL REFERENCES identity.accounts,
  PRIMARY KEY(provider_id,operation_id),
  FOREIGN KEY(provider_id,operation_id) REFERENCES deployment.client_requests,
  FOREIGN KEY(provider_id,source_id) REFERENCES repository.sources
);
CREATE TABLE deployment.previews (
  provider_id uuid, operation_id uuid, server_name deployment.name, profile_name deployment.name,
  PRIMARY KEY(provider_id,operation_id),
  FOREIGN KEY(provider_id,operation_id) REFERENCES deployment.client_requests
);
CREATE TABLE deployment.update_requests (
  provider_id uuid, operation_id uuid, preview boolean NOT NULL,
  PRIMARY KEY(provider_id,operation_id),
  FOREIGN KEY(provider_id,operation_id) REFERENCES deployment.client_requests
);
CREATE TABLE deployment.update_inputs (
  provider_id uuid, operation_id uuid, position deployment.number, input_name deployment.name NOT NULL,
  PRIMARY KEY(provider_id,operation_id,position),
  FOREIGN KEY(provider_id,operation_id) REFERENCES deployment.update_requests
);
CREATE TABLE deployment.request_results (
  provider_id uuid, operation_id uuid, message text NOT NULL,
  PRIMARY KEY(provider_id,operation_id),
  FOREIGN KEY(provider_id,operation_id) REFERENCES deployment.client_requests
);
CREATE TABLE deployment.update_proposals (
  provider_id uuid, operation_id uuid, revision_id uuid NOT NULL REFERENCES repository.revisions,
  PRIMARY KEY(provider_id,operation_id),
  FOREIGN KEY(provider_id,operation_id) REFERENCES deployment.update_requests
);
CREATE TABLE deployment.messages (
  provider_id uuid, event_id uuid, message text NOT NULL,
  PRIMARY KEY(provider_id,event_id),
  FOREIGN KEY(provider_id,event_id) REFERENCES deployment.events
);
CREATE TABLE deployment.hold_explanations (
  provider_id uuid, hold_id uuid, explanation identity.nonempty NOT NULL,
  PRIMARY KEY(provider_id,hold_id), FOREIGN KEY(provider_id,hold_id) REFERENCES deployment.holds
);
CREATE TABLE deployment.waiting_connections (
  provider_id uuid, hold_id uuid, position deployment.number, server_name deployment.name NOT NULL,
  destination identity.nonempty NOT NULL,
  PRIMARY KEY(provider_id,hold_id,position), FOREIGN KEY(provider_id,hold_id) REFERENCES deployment.holds
);
CREATE TABLE deployment.connection_arguments (
  provider_id uuid, hold_id uuid, connection_number deployment.number, position deployment.number,
  argument text NOT NULL, PRIMARY KEY(provider_id,hold_id,connection_number,position),
  FOREIGN KEY(provider_id,hold_id,connection_number) REFERENCES deployment.waiting_connections
);
DO $$
DECLARE relation text;
BEGIN
  FOREACH relation IN ARRAY ARRAY['request_sources','previews','update_requests','update_inputs','request_results',
    'update_proposals','messages','hold_explanations','waiting_connections','connection_arguments'] LOOP
    EXECUTE format('CREATE TRIGGER retain_history BEFORE UPDATE OR DELETE ON deployment.%I
      FOR EACH ROW EXECUTE FUNCTION deployment.retain_history()',relation);
  END LOOP;
END $$;

CREATE FUNCTION deployment.generation(p uuid, path text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE g uuid;
BEGIN
  IF path IS NULL THEN RETURN NULL; END IF;
  INSERT INTO deployment.generations(provider_id,store_path,entry_point) VALUES(p,path,'deploy')
    ON CONFLICT DO NOTHING RETURNING id INTO g;
  IF NOT FOUND THEN SELECT id INTO STRICT g FROM deployment.generations WHERE provider_id=p AND store_path=path; END IF;
  RETURN g;
END $$;

-- Rebuild the review from the typed rows. This is the same value that
-- the local publisher reads from the immutable preparation in the store.
CREATE VIEW deployment.preparation_inputs AS
 SELECT r.provider_id,r.id,r.operation_id,r.expires_at,
   jsonb_build_object('store',g.store_path,'selected',prior.store_path,'revision',r.checkout_status,
     'hashes',coalesce((SELECT jsonb_agg(jsonb_build_array(f.path,encode(f.original_hash,'hex')) ORDER BY input_position)
       FROM deployment.preparation_files f WHERE (f.provider_id,f.preparation_id)=(r.provider_id,r.id) AND f.input_position IS NOT NULL),'[]'),
     'files',coalesce((SELECT jsonb_agg(f.path ORDER BY publication_position) FROM deployment.preparation_files f
       WHERE (f.provider_id,f.preparation_id)=(r.provider_id,r.id) AND f.publication_position IS NOT NULL),'[]')) AS inputs
 FROM deployment.preparations r JOIN deployment.generations g ON (g.provider_id,g.id)=(r.provider_id,r.generation_id)
 LEFT JOIN deployment.generations prior ON (prior.provider_id,prior.id)=(r.provider_id,r.starting_generation_id);

-- Store the inputs to each review independently, including absent files.
-- A repeat of the same prepare request must keep its public identifier.
CREATE FUNCTION deployment.prepare(request text, saved jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); op uuid; rev uuid; g uuid; review uuid:=gen_random_uuid();
  label text; branch_name text;
BEGIN
  SELECT c.operation_id,c.submitted_revision_id,cfg.provider_branch INTO STRICT op,rev,branch_name
    FROM deployment.client_requests c JOIN deployment.operations o ON (o.provider_id,o.id)=(p,c.operation_id)
    JOIN repository.configuration cfg ON cfg.provider_id=p
    JOIN repository.revisions r ON r.id=c.submitted_revision_id
    WHERE (c.provider_id,c.public_request_id,o.kind)=(p,request,'prepare') AND split_part(saved->>'revision',E'\n',1)='# branch.oid '||r.commit_hash
    FOR NO KEY UPDATE OF o;
  g:=deployment.generation(p,saved->>'store');
  SELECT public_name INTO label FROM deployment.preparations WHERE (provider_id,operation_id)=(p,op);
  IF FOUND THEN
    IF NOT EXISTS(SELECT FROM deployment.preparation_inputs WHERE (provider_id,operation_id,inputs)=(p,op,saved)) THEN
      RAISE EXCEPTION 'The generation changed while recovering review %. Prepare it again', request USING ERRCODE='23514';
    END IF;
    RETURN label;
  END IF;
  label:=regexp_replace(saved->>'store','^.*/','');
  IF EXISTS(SELECT FROM deployment.preparations WHERE (provider_id,generation_id)=(p,g)) THEN
    label:=review::text||'-hostenv-provider';
    UPDATE deployment.preparations SET withdrawn_at=clock_timestamp()
      WHERE (provider_id,generation_id)=(p,g) AND withdrawn_at IS NULL AND consumed_at IS NULL;
  END IF;
  INSERT INTO deployment.preparations(provider_id,id,operation_id,generation_id,public_name,branch,starting_generation_id,starting_revision_id,checkout_status)
    VALUES(p,review,op,g,label,branch_name,deployment.generation(p,saved->>'selected'),rev,saved->>'revision');
  INSERT INTO deployment.preparation_files(provider_id,preparation_id,path,originally_present,original_hash,input_position,publication_position)
    SELECT p,review,path,hash IS NOT NULL,decode(hash,'hex'),input_position,publication_position FROM (
      SELECT pair->>0 AS path,pair->>1 AS hash,input_position FROM jsonb_array_elements(saved->'hashes') WITH ORDINALITY AS a(pair,input_position)
    ) original FULL JOIN jsonb_array_elements_text(saved->'files') WITH ORDINALITY AS published(path,publication_position) USING(path);
  INSERT INTO deployment.generation_revisions VALUES(p,g,'provider',rev) ON CONFLICT DO NOTHING;
  RETURN label;
END $$;

CREATE FUNCTION deployment.close_preparation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP='DELETE' OR OLD.consumed_at IS NOT NULL OR OLD.withdrawn_at IS NOT NULL OR
     (to_jsonb(OLD)-ARRAY['consumed_at','withdrawn_at','expires_at'])<>
     (to_jsonb(NEW)-ARRAY['consumed_at','withdrawn_at','expires_at']) OR
     (OLD.expires_at IS NOT NULL AND (NEW.expires_at IS NULL OR NEW.expires_at>OLD.expires_at)) THEN
    RAISE EXCEPTION 'Preserve the original review and prepare a new generation' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER keep_preparation BEFORE UPDATE OR DELETE ON deployment.preparations
 FOR EACH ROW EXECUTE FUNCTION deployment.close_preparation();

CREATE VIEW deployment.open_preparations AS
 SELECT r.provider_id,r.id,r.public_name,g.store_path,r.starting_revision_id FROM deployment.preparations r
 JOIN deployment.generations g ON (g.provider_id,g.id)=(r.provider_id,r.generation_id)
 WHERE r.consumed_at IS NULL AND r.withdrawn_at IS NULL AND (r.expires_at IS NULL OR r.expires_at>statement_timestamp());

-- Only a selection made by the operation that consumed the review
-- turns its identifier into an alias for a published generation.
CREATE VIEW deployment.published_preparations AS
 SELECT DISTINCT r.provider_id,r.public_name,g.store_path,pub.confirmed_revision_id
 FROM deployment.preparations r JOIN deployment.accepted_preparations a
   ON (a.provider_id,a.preparation_id)=(r.provider_id,r.id)
 JOIN deployment.publications pub ON (pub.provider_id,pub.operation_id,pub.generation_id)=(r.provider_id,a.operation_id,r.generation_id)
 JOIN deployment.selections sel ON (sel.provider_id,sel.publication_id)=(pub.provider_id,pub.id)
 JOIN deployment.generations g ON (g.provider_id,g.id)=(pub.provider_id,pub.generation_id);

CREATE FUNCTION deployment.consume_review() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  UPDATE deployment.preparations SET consumed_at=clock_timestamp()
   WHERE (provider_id,id)=(NEW.provider_id,NEW.preparation_id) AND consumed_at IS NULL AND withdrawn_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Prepare the generation again before accepting this request' USING ERRCODE='23514'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER accept_review AFTER INSERT ON deployment.accepted_preparations FOR EACH ROW EXECUTE FUNCTION deployment.consume_review();

CREATE FUNCTION deployment.submit(request text, login integer, url text, branch_name text, revision text, task jsonb, store text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
  p uuid:=repository.provider(); who uuid; account uuid; original deployment.client_requests; src uuid;
  digest bytea:=sha256(convert_to(jsonb_build_array(url,branch_name,revision,task)::text,'UTF8'));
  op uuid; rev uuid; scope_name text; target jsonb;
  kind text:=CASE task->>'tag' WHEN 'PrepareReview' THEN 'prepare' ELSE lower(task->>'tag') END;
  node text; profile text; saved text; inputs jsonb; review uuid; published boolean;
BEGIN
  SELECT a.user_id,a.id INTO STRICT who,account FROM identity.accounts a
    JOIN identity.provider_memberships m ON m.user_id=a.user_id AND m.provider_id=p
    JOIN identity.users u ON u.id=a.user_id AND u.disabled_at IS NULL
    WHERE a.login_number=login AND m.role='admin';
  PERFORM FROM repository.providers WHERE id=p FOR NO KEY UPDATE;
  SELECT * INTO original FROM deployment.client_requests WHERE provider_id=p AND public_request_id=request;
  IF FOUND THEN RETURN original.user_id=who AND original.request_digest=digest; END IF;
  SELECT s.id INTO STRICT src FROM repository.configuration cfg JOIN repository.sources s USING(provider_id,consumer_id)
    WHERE cfg.provider_id=p AND cfg.provider_url=url AND cfg.provider_branch=branch_name AND s.valid_until IS NULL;
  rev:=repository.provider_revision(revision);
  IF kind='deploy' THEN
    saved:=task#>>'{contents,0}';
    SELECT id INTO review FROM deployment.open_preparations
      WHERE (provider_id,public_name,store_path,starting_revision_id)=(p,saved,store,rev);
    published:=EXISTS(SELECT FROM deployment.published_preparations
      WHERE (provider_id,public_name,store_path,confirmed_revision_id)=(p,saved,store,rev));
    IF saved IS NOT NULL AND review IS NULL AND NOT published AND EXISTS (
      SELECT FROM deployment.preparations r WHERE (r.provider_id,r.public_name)=(p,saved))
      AND NOT EXISTS(SELECT FROM deployment.publications pub JOIN deployment.selections sel
        ON (sel.provider_id,sel.publication_id)=(p,pub.id)
        JOIN deployment.generations g ON (g.provider_id,g.id)=(p,pub.generation_id)
        WHERE pub.provider_id=p AND g.store_path=store AND pub.confirmed_revision_id=rev)
    THEN RETURN false; END IF;
  END IF;
  INSERT INTO deployment.operations(provider_id,kind,priority) VALUES(p,kind,10) RETURNING id INTO op;
  INSERT INTO deployment.client_requests(provider_id,operation_id,public_request_id,user_id,submitted_revision_id,request_digest)
    VALUES (p,op,request,who,rev,digest);
  INSERT INTO deployment.request_sources VALUES(p,op,src,account);
  IF kind IN ('preview','deploy') OR task->>'tag'='PrepareReview' THEN
    target:=CASE WHEN kind<>'deploy' THEN task->'contents' ELSE task#>'{contents,1}' END;
    CASE target->>'tag'
      WHEN 'Server' THEN scope_name:='servers'; node:=target->>'contents';
      WHEN 'Environment' THEN scope_name:='profile'; profile:=target#>>'{contents,0}'; node:=target#>>'{contents,1}';
      WHEN 'Fleet' THEN scope_name:='fleet';
      ELSE RAISE EXCEPTION 'Choose a server, profile or the whole fleet' USING ERRCODE='23514';
    END CASE;
    IF kind<>'deploy' THEN
      INSERT INTO deployment.previews VALUES(p,op,node,profile);
    ELSE
      IF review IS NULL AND NOT published AND saved IS DISTINCT FROM regexp_replace(store,'^.*/','') THEN
        RAISE EXCEPTION 'Use the store path for the reviewed generation' USING ERRCODE='23514';
      END IF;
      INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,reviewed_revision_id,scope)
        VALUES(p,op,CASE WHEN saved IS NULL THEN 'at_revision' ELSE 'exact' END,
          CASE WHEN saved IS NULL THEN rev END,scope_name);
      IF saved IS NOT NULL THEN INSERT INTO deployment.pinned_generations VALUES(p,op,deployment.generation(p,store)); END IF;
      IF review IS NOT NULL THEN INSERT INTO deployment.accepted_preparations VALUES(p,op,review); END IF;
      IF scope_name='servers' THEN INSERT INTO deployment.requested_servers VALUES(p,op,node); END IF;
      IF scope_name='profile' THEN INSERT INTO deployment.requested_profiles VALUES(p,op,profile,node); END IF;
    END IF;
  ELSIF kind='update' THEN
    inputs:=task#>'{contents,1}';
    INSERT INTO deployment.update_requests VALUES(p,op,(task#>>'{contents,0}')::boolean);
    INSERT INTO deployment.update_inputs SELECT p,op,n,name FROM jsonb_array_elements_text(inputs) WITH ORDINALITY AS i(name,n);
    INSERT INTO deployment.project_updates(provider_id,operation_id,project_id)
      SELECT p,op,id FROM repository.projects WHERE provider_id=p AND retired_at IS NULL
        AND (inputs='[]' OR inputs ? flake_input);
  ELSIF kind<>'prepare' THEN
    RAISE EXCEPTION 'Use a supported provider request' USING ERRCODE='23514';
  END IF;
  PERFORM deployment.record_event(p,op,NULL,'accepted',who);
  RETURN true;
END $$;

CREATE FUNCTION deployment.pending_connections(p uuid, hold uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
 SELECT jsonb_agg(jsonb_build_array(w.server_name,w.destination,COALESCE((
   SELECT jsonb_agg(a.argument ORDER BY a.position) FROM deployment.connection_arguments a
    WHERE (a.provider_id,a.hold_id,a.connection_number)=(p,hold,w.position)),'[]')) ORDER BY w.position)
 FROM deployment.waiting_connections w WHERE (w.provider_id,w.hold_id)=(p,hold)
$$;

CREATE FUNCTION deployment.task(p uuid, op uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
 WITH fields AS (
   SELECT o.kind,a.operation_id IS NOT NULL AS scoped,coalesce(a.server_name,s.server_name,r.expected_server_name) AS node,coalesce(a.profile_name,r.profile_name) AS profile,
     CASE WHEN d.generation_policy='exact' THEN regexp_replace(g.store_path,'^.*/','') END AS saved,u.preview
   FROM deployment.operations o
   LEFT JOIN deployment.previews a ON (a.provider_id,a.operation_id)=(p,op)
   LEFT JOIN deployment.update_requests u ON (u.provider_id,u.operation_id)=(p,op)
   LEFT JOIN deployment.deployments d ON (d.provider_id,d.operation_id)=(p,op)
   LEFT JOIN deployment.requested_servers s ON (s.provider_id,s.deployment_id)=(p,op)
   LEFT JOIN deployment.requested_profiles r ON (r.provider_id,r.deployment_id)=(p,op)
   LEFT JOIN deployment.pinned_generations pin ON (pin.provider_id,pin.deployment_id)=(p,op)
   LEFT JOIN deployment.generations g ON (g.provider_id,g.id)=(p,pin.generation_id)
   WHERE (o.provider_id,o.id)=(p,op)
 ), args AS (
   SELECT *,CASE WHEN profile IS NOT NULL THEN jsonb_build_object('tag','Environment','contents',jsonb_build_array(profile,node))
     WHEN node IS NOT NULL THEN jsonb_build_object('tag','Server','contents',node)
     ELSE jsonb_build_object('tag','Fleet') END AS target FROM fields
 )
 SELECT CASE kind
   WHEN 'prepare' THEN CASE WHEN scoped THEN jsonb_build_object('tag','PrepareReview','contents',target)
      ELSE jsonb_build_object('tag','Prepare') END
   WHEN 'preview' THEN jsonb_build_object('tag','Preview','contents',target)
   WHEN 'deploy' THEN jsonb_build_object('tag','Deploy','contents',jsonb_build_array(saved,target))
   WHEN 'update' THEN jsonb_build_object('tag','Update','contents',jsonb_build_array(preview,
      coalesce((SELECT jsonb_agg(input_name ORDER BY position) FROM deployment.update_inputs
        WHERE provider_id=p AND operation_id=op),'[]')))
 END FROM args
$$;

CREATE VIEW public.provider_request AS
 SELECT c.public_request_id AS id,a.login_number AS user_id,s.clone_url AS provider_url,s.branch AS provider_branch,
   r.commit_hash AS revision,deployment.task(c.provider_id,c.operation_id) AS task,c.submitted_at AS submitted,
   (SELECT min(started_at) FROM deployment.attempts WHERE (provider_id,operation_id)=(c.provider_id,c.operation_id)) AS started,
   o.outcome='succeeded' AS success,rr.message AS result,proposed.commit_hash AS proposed_commit,
   (SELECT e.explanation FROM deployment.holds h JOIN deployment.hold_explanations e ON (e.provider_id,e.hold_id)=(h.provider_id,h.id)
     WHERE (h.provider_id,h.operation_id)=(c.provider_id,c.operation_id) AND h.released_at IS NULL AND h.reason IN ('cleanup','operator')) AS pause,
   (SELECT deployment.pending_connections(h.provider_id,h.id) FROM deployment.holds h
     WHERE (h.provider_id,h.operation_id)=(c.provider_id,c.operation_id) AND h.released_at IS NULL AND reason='ssh') AS pending_ssh,
   (SELECT jsonb_build_array(g.store_path,jsonb_agg(jsonb_build_object('serverName',t.server_name,'profileName',t.profile_name) ORDER BY t.server_name,t.profile_name))
      FROM deployment.plans pl JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
      JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(pl.provider_id,pl.id)
      WHERE (pl.provider_id,pl.deployment_id)=(c.provider_id,c.operation_id)
        AND EXISTS (SELECT FROM deployment.requirements req JOIN deployment.fulfilments f ON
          (f.provider_id,f.requirement_id)=(req.provider_id,req.id) WHERE (req.provider_id,req.target_id)=(t.provider_id,t.id))
      GROUP BY g.store_path ORDER BY max(pl.plan_number) DESC LIMIT 1) AS covered,
   c.operation_id,o.accepted_number,
   (SELECT prep.public_name FROM deployment.preparations prep JOIN deployment.previews v USING(provider_id,operation_id)
      WHERE (prep.provider_id,prep.operation_id)=(c.provider_id,c.operation_id)) AS prepared_generation
 FROM deployment.client_requests c JOIN deployment.operations o ON (o.provider_id,o.id)=(c.provider_id,c.operation_id)
 JOIN deployment.request_sources rs ON (rs.provider_id,rs.operation_id)=(c.provider_id,c.operation_id)
 JOIN repository.sources s ON (s.provider_id,s.id)=(rs.provider_id,rs.source_id)
 JOIN identity.accounts a ON a.id=rs.account_id
 JOIN repository.revisions r ON r.id=c.submitted_revision_id
 LEFT JOIN deployment.request_results rr ON (rr.provider_id,rr.operation_id)=(c.provider_id,c.operation_id)
 LEFT JOIN deployment.update_proposals pr ON (pr.provider_id,pr.operation_id)=(c.provider_id,c.operation_id)
 LEFT JOIN repository.revisions proposed ON proposed.id=pr.revision_id
 WHERE c.provider_id=repository.provider();

CREATE FUNCTION deployment.hold(p uuid, op uuid, why text, details text, connections jsonb) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE h uuid;
BEGIN
  PERFORM FROM deployment.operations WHERE (provider_id,id)=(p,op) FOR NO KEY UPDATE;
  FOR h IN SELECT id FROM deployment.holds WHERE (provider_id,operation_id,reason)=(p,op,why) AND released_at IS NULL LOOP
    UPDATE deployment.holds SET released_at=clock_timestamp(),resolution_event_id=deployment.record_event(p,op,NULL,'released')
      WHERE (provider_id,id)=(p,h);
  END LOOP;
  IF details IS NULL AND connections IS NULL THEN RETURN NULL; END IF;
  INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES(p,op,why) RETURNING id INTO h;
  IF details IS NOT NULL THEN INSERT INTO deployment.hold_explanations VALUES(p,h,details); END IF;
  INSERT INTO deployment.waiting_connections
    SELECT p,h,n,item->>0,item->>1 FROM jsonb_array_elements(connections) WITH ORDINALITY i(item,n);
  INSERT INTO deployment.connection_arguments
    SELECT p,h,n,k,arg FROM jsonb_array_elements(connections) WITH ORDINALITY i(item,n)
      CROSS JOIN LATERAL jsonb_array_elements_text(item->2) WITH ORDINALITY a(arg,k);
  PERFORM deployment.record_event(p,op,NULL,'paused');
  RETURN h;
END $$;
CREATE FUNCTION deployment.change_request() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); op uuid:=OLD.operation_id;
BEGIN
  IF NEW.pause IS DISTINCT FROM OLD.pause THEN PERFORM deployment.hold(p,op,'operator',NEW.pause,NULL); END IF;
  IF NEW.pending_ssh IS DISTINCT FROM OLD.pending_ssh THEN PERFORM deployment.hold(p,op,'ssh',NULL,NEW.pending_ssh); END IF;
  IF NEW.proposed_commit IS DISTINCT FROM OLD.proposed_commit THEN
    INSERT INTO deployment.update_proposals VALUES(p,op,repository.provider_revision(NEW.proposed_commit));
  END IF;
  IF OLD.success IS NULL AND NEW.success IS NOT NULL THEN
    UPDATE deployment.operations SET outcome=CASE WHEN NEW.success THEN 'succeeded' ELSE 'failed' END,completed_at=clock_timestamp()
      WHERE (provider_id,id)=(p,op) AND outcome IS NULL;
    IF FOUND THEN
      INSERT INTO deployment.request_results VALUES(p,op,NEW.result);
      PERFORM deployment.record_event(p,op,NULL,'result');
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER change_request INSTEAD OF UPDATE ON public.provider_request FOR EACH ROW EXECUTE FUNCTION deployment.change_request();

CREATE VIEW public.provider_request_output AS
 SELECT c.public_request_id AS request,e.sequence_number AS sequence,m.message
 FROM deployment.messages m JOIN deployment.events e ON (e.provider_id,e.id)=(m.provider_id,m.event_id)
 JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(e.provider_id,e.operation_id)
 WHERE m.provider_id=repository.provider();
CREATE FUNCTION deployment.send_message() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); op uuid; n bigint;
BEGIN
  SELECT operation_id INTO STRICT op FROM deployment.client_requests WHERE provider_id=p AND public_request_id=NEW.request;
  SELECT attempt_number INTO n FROM deployment.attempts WHERE (provider_id,operation_id)=(p,op) AND finished_at IS NULL;
  INSERT INTO deployment.messages VALUES(p,deployment.record_event(p,op,n,'progress'),NEW.message);
  RETURN NEW;
END $$;
CREATE TRIGGER send_message INSTEAD OF INSERT ON public.provider_request_output FOR EACH ROW EXECUTE FUNCTION deployment.send_message();
