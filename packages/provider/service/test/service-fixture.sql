-- Synthetic records for the service tests. These helpers are installed
-- only in the test database, after the production schema has been checked.
CREATE SCHEMA fixture;
-- Simulate the end of the retry delay without waiting for the wall clock.
CREATE FUNCTION fixture.elapse_retry(fleet boolean) RETURNS void LANGUAGE sql AS $$
  UPDATE deployment.operations o SET eligible_at=now() FROM deployment.next_deliveries q
    WHERE (o.provider_id,o.id)=(q.provider_id,q.operation_id)
      AND (q.queue_number IS NULL)=$1 AND o.eligible_at>now();
  UPDATE deployment.provider_branch_deployment SET retry_at=now() WHERE $1 AND retry_at>now();
  UPDATE deployment.webhook_events SET available_at=now() WHERE NOT $1 AND available_at>now();
$$;
CREATE FUNCTION fixture.provider_id() RETURNS uuid LANGUAGE sql STABLE AS
  'SELECT provider_id FROM repository.configuration';
CREATE VIEW fixture.users AS
 SELECT a.login_number AS id,a.user_id AS person,substr(i.base_url,9) AS gitlab_host,
   a.external_account_id::bigint AS gitlab_user_id,a.username,u.display_name AS name,m.role
 FROM identity.accounts a JOIN identity.issuers i ON i.id=a.issuer_id JOIN identity.users u ON u.id=a.user_id
 JOIN identity.provider_memberships m ON m.user_id=u.id WHERE m.provider_id=fixture.provider_id();
CREATE VIEW fixture.sessions AS
 SELECT s.session_key AS id,a.login_number AS user_id,s.csrf_token,s.expires_at FROM identity.sessions s
 JOIN identity.accounts a ON a.user_id=s.user_id WHERE s.revoked_at IS NULL;
CREATE VIEW fixture.gitlab_tokens AS
 SELECT c.connection_number AS id,a.login_number AS user_id,NULL::integer AS project_id,
   substr(i.base_url,9) AS git_host,identity.pgp_sym_decrypt(k.access_token,current_setting('hostenv.credential_key')) AS token,
   identity.pgp_sym_decrypt(k.refresh_token,current_setting('hostenv.credential_key')) AS refresh_token,
   k.scopes,k.expires_at,k.oauth_redirect_uri,c.id AS connection_id
 FROM identity.connections c JOIN identity.accounts a ON a.id=c.account_id JOIN identity.issuers i ON i.id=a.issuer_id
 JOIN identity.credentials k ON k.connection_id=c.id
 UNION ALL SELECT h.id,h.user_id,h.project_id,p.git_host,NULL,NULL,NULL,NULL,NULL,NULL
 FROM repository.hook_owners h JOIN public.projects p ON (p.provider_id,p.id)=(h.provider_id,h.project_id);
CREATE FUNCTION fixture.add_user(host text,external bigint,login text,display_name text,role_name text)
 RETURNS void LANGUAGE plpgsql AS $$
DECLARE person uuid;
BEGIN
  INSERT INTO identity.users(display_name) VALUES(display_name) RETURNING id INTO person;
  INSERT INTO identity.issuers(base_url,service_type) VALUES('https://'||host,'gitlab') ON CONFLICT DO NOTHING;
  INSERT INTO identity.accounts(user_id,issuer_id,external_account_id,username)
    SELECT person,id,external,login FROM identity.issuers WHERE base_url='https://'||host;
  INSERT INTO identity.provider_memberships VALUES(fixture.provider_id(),person,role_name);
END $$;
CREATE FUNCTION fixture.add_project(org text,project text,git_host text,repo_id bigint,repo_url text,
    repo_path text,flake_input text,webhook_address text DEFAULT NULL) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE p uuid:=fixture.provider_id(); pr uuid; consumer uuid; repo uuid; number integer;
BEGIN
  INSERT INTO identity.issuers(base_url,service_type) VALUES('https://'||git_host,'gitlab') ON CONFLICT DO NOTHING;
  INSERT INTO repository.repositories(issuer_id,external_repository_id)
    SELECT id,repo_id FROM identity.issuers WHERE base_url='https://'||git_host
    ON CONFLICT(issuer_id,external_repository_id) DO UPDATE SET external_repository_id=excluded.external_repository_id RETURNING id INTO repo;
  INSERT INTO repository.repository_paths(repository_id,path) VALUES(repo,repo_path) ON CONFLICT DO NOTHING;
  INSERT INTO repository.projects(provider_id,organisation,name,flake_input,webhook_address)
    VALUES(p,org,project,flake_input,webhook_address) RETURNING id,registration_number INTO pr,number;
  INSERT INTO repository.consumers(provider_id,kind,project_id) VALUES(p,'project',pr) RETURNING id INTO consumer;
  INSERT INTO repository.sources(provider_id,consumer_id,repository_id,branch,flake_root,clone_url)
    VALUES(p,consumer,repo,'main','.',repo_url);
  RETURN number;
END $$;
CREATE FUNCTION fixture.add_hook(number integer,secret text,external text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE p uuid:=fixture.provider_id(); consumer uuid; repo uuid; hook uuid;
BEGIN
  SELECT c.id,s.repository_id INTO STRICT consumer,repo FROM repository.consumers c JOIN repository.projects pr
    ON (pr.provider_id,pr.id)=(c.provider_id,c.project_id) JOIN repository.sources s ON (s.provider_id,s.consumer_id)=(c.provider_id,c.id)
    WHERE c.provider_id=p AND pr.registration_number=number AND s.valid_until IS NULL;
  INSERT INTO repository.webhooks(provider_id,repository_id,external_hook_id,endpoint,secret_reference)
    VALUES(p,repo,coalesce(external,'fixture-'||number),'fixture-'||number,'fixture') RETURNING id INTO hook;
  INSERT INTO repository.hook_registrations(provider_id,project_id,secret,webhook_id,hook_id) VALUES(p,number,secret,external,hook);
  INSERT INTO repository.subscriptions(provider_id,webhook_id,consumer_id,event_type,ref,purpose,automatic)
    SELECT p,hook,consumer,kind,'*','project',true FROM unnest(ARRAY['push','tag_push']) kind;
END $$;
CREATE VIEW fixture.provider_request AS
 SELECT c.public_request_id AS id,c.operation_id,c.submitted_at AS submitted,cfg.provider_url,cfg.provider_branch,
   (SELECT min(started_at) FROM deployment.attempts a WHERE (a.provider_id,a.operation_id)=(c.provider_id,c.operation_id)) AS started,
   o.outcome='succeeded' AS success,rr.message AS result,r.commit_hash AS proposed_commit,
   (SELECT h.reason FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(c.provider_id,c.operation_id)
     AND h.released_at IS NULL AND h.reason IN ('cleanup','operator') LIMIT 1) AS pause,
   (SELECT h.id FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(c.provider_id,c.operation_id)
     AND h.released_at IS NULL AND h.reason='ssh' LIMIT 1) AS pending_ssh,
   prep.public_name AS prepared_generation
 FROM deployment.client_requests c JOIN repository.configuration cfg USING(provider_id)
 JOIN deployment.operations o ON (o.provider_id,o.id)=(c.provider_id,c.operation_id)
 LEFT JOIN deployment.request_results rr ON (rr.provider_id,rr.operation_id)=(c.provider_id,c.operation_id)
 LEFT JOIN deployment.preparations prep ON (prep.provider_id,prep.operation_id)=(c.provider_id,c.operation_id)
 LEFT JOIN deployment.update_proposals pub ON (pub.provider_id,pub.operation_id)=(c.provider_id,c.operation_id)
 LEFT JOIN repository.revisions r ON r.id=pub.revision_id;
CREATE VIEW fixture.provider_move AS
 SELECT m.handoff_id,r.commit_hash AS reviewed_commit,c.public_request_id AS request_id,g.store_path AS proposed
 FROM handoff.moves m JOIN repository.revisions r ON m.reviewed_revision_id=r.id
 JOIN deployment.generations g ON (g.provider_id,g.id)=(m.provider_id,m.generation_id)
 LEFT JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(m.provider_id,m.deployment_id);
CREATE VIEW fixture.provider_attempt AS
 SELECT a.run_number AS id,cfg.provider_url,cfg.provider_branch,r.commit_hash AS revision,i.queue_number AS event_id,
   i.delivery_number AS delivery_generation,c.public_request_id AS request_id,a.started_at,a.finished_at,
   (SELECT jsonb_build_object('tag',f.failure_type,'contents',f.explanation)
      FROM deployment.failures f JOIN deployment.events e ON (e.provider_id,e.id)=(f.provider_id,f.event_id)
      WHERE (e.provider_id,e.operation_id,e.attempt_number)=(a.provider_id,a.operation_id,a.attempt_number)
      ORDER BY e.sequence_number DESC LIMIT 1) AS failure,
   a.provider_id,a.operation_id,a.id AS attempt_id,a.attempt_number
 FROM deployment.attempts a JOIN deployment.attempt_inputs i ON (i.provider_id,i.attempt_id)=(a.provider_id,a.id)
 JOIN repository.configuration cfg ON cfg.provider_id=a.provider_id
 JOIN repository.revisions r ON r.id=i.revision_id
 LEFT JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(a.provider_id,a.operation_id)
 WHERE a.provider_id=fixture.provider_id();
CREATE VIEW fixture.provider_request_output AS
 SELECT c.public_request_id AS request,e.sequence_number AS sequence,m.message
 FROM deployment.messages m JOIN deployment.events e ON (e.provider_id,e.id)=(m.provider_id,m.event_id)
 JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(e.provider_id,e.operation_id)
 WHERE m.provider_id=fixture.provider_id();
CREATE VIEW fixture.provider_progress AS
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
 LEFT JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.operation_id,ap.attempt_number)=(a.provider_id,a.operation_id,a.attempt_number)
 LEFT JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(a.provider_id,ap.plan_id)
 LEFT JOIN repository.revisions base ON base.id=pl.base_revision_id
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
 WHERE pr.provider_id=fixture.provider_id();
CREATE VIEW fixture.webhooks AS SELECT * FROM repository.hook_registrations;
-- Simulate automatic work arriving independently of the HTTP listener.
CREATE FUNCTION fixture.schedule(q bigint, generation bigint) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE p uuid:=fixture.provider_id(); n bigint; op uuid;
BEGIN
  INSERT INTO deployment.change_counters AS counter VALUES(p,1)
    ON CONFLICT (provider_id) DO UPDATE SET last_number=counter.last_number+1 RETURNING last_number INTO n;
  INSERT INTO deployment.operations(provider_id,kind,accepted_number) VALUES(p,'check',n) RETURNING id INTO op;
  INSERT INTO deployment.scheduled_checks(provider_id,operation_id,queue_number,delivery_number,initiating_consumer_id)
    SELECT p,op,q,$2,c.id FROM repository.consumers c LEFT JOIN repository.projects r
    ON (r.provider_id,r.id)=(c.provider_id,c.project_id) LEFT JOIN deployment.webhook_events e
    ON (e.provider_id,e.project_id)=(r.provider_id,r.registration_number)
    WHERE c.provider_id=p AND ((c.kind='provider' AND q IS NULL) OR e.id=q);
  IF NOT FOUND THEN RAISE EXCEPTION 'No consumer for queue %',q; END IF;
  INSERT INTO deployment.events(provider_id,operation_id,sequence_number,event_type) VALUES(p,op,1,'accepted');
  UPDATE local.provider_worker SET wake=clock_timestamp(),recheck_at=NULL;
  RETURN op;
END $$;
CREATE FUNCTION fixture.fleet(previous text DEFAULT NULL) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  INSERT INTO deployment.provider_branch_deployment AS f(provider_id,singleton,provider_url,provider_branch,seen_commit,retry_at,delivery_generation)
    SELECT provider_id,true,provider_url,provider_branch,coalesce(previous,''),now(),1 FROM repository.configuration
    ON CONFLICT (provider_id,singleton) DO UPDATE SET retry_at=now(),delivery_generation=f.delivery_generation+1 RETURNING delivery_generation INTO n;
  PERFORM fixture.schedule(NULL,n);
  RETURN n;
END $$;
CREATE FUNCTION fixture.await_keys(project_number integer,servers text[]) RETURNS void LANGUAGE plpgsql AS $$
DECLARE p uuid:=fixture.provider_id(); q bigint; op uuid; h uuid;
BEGIN
  INSERT INTO deployment.webhook_events(provider_id,project_id,waiting_for_host_key) VALUES(p,project_number,true) RETURNING id INTO q;
  op:=fixture.schedule(q,1);
  INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES(p,op,'ssh') RETURNING id INTO h;
  INSERT INTO deployment.waiting_connections(provider_id,hold_id,position,server_name,destination)
    SELECT p,h,n,name,'deploy@'||name||'.access.test' FROM unnest(servers) WITH ORDINALITY t(name,n);
  INSERT INTO deployment.connection_arguments(provider_id,hold_id,connection_number,position,argument)
    SELECT p,h,n,i,arg FROM unnest(servers) WITH ORDINALITY t(name,n) CROSS JOIN unnest(ARRAY['-p','2222']) WITH ORDINALITY a(arg,i);
  UPDATE deployment.webhook_events SET ssh_hold_id=h WHERE id=q;
END $$;
