-- One hosted endpoint serves a single provider. Its permanent ID is
-- copied with the history. A destination has no binding until restore.
CREATE TABLE repository.configuration (
  provider_id uuid PRIMARY KEY REFERENCES repository.providers,
  consumer_id uuid NOT NULL, provider_url identity.nonempty NOT NULL,
  provider_branch identity.nonempty NOT NULL, git_host identity.nonempty NOT NULL,
  FOREIGN KEY (provider_id,consumer_id) REFERENCES repository.consumers
);
CREATE FUNCTION repository.provider() RETURNS uuid LANGUAGE sql STABLE AS $$
 SELECT (SELECT provider_id FROM repository.configuration)
$$;
CREATE FUNCTION repository.issuer(host text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE issuer uuid;
BEGIN
  SELECT id INTO issuer FROM identity.issuers WHERE base_url='https://'||host;
  IF NOT FOUND THEN
    INSERT INTO identity.issuers(base_url,service_type) VALUES ('https://'||host,'gitlab')
      ON CONFLICT (base_url) DO UPDATE SET base_url=EXCLUDED.base_url RETURNING id INTO issuer;
  END IF;
  RETURN issuer;
END $$;

-- Login numbers are the identifiers used by the HTTP handlers. An account
-- has its own number and keeps it when the username changes.
ALTER TABLE identity.accounts ADD COLUMN login_number integer GENERATED ALWAYS AS IDENTITY UNIQUE;
ALTER TABLE identity.accounts ADD COLUMN created_at timestamptz NOT NULL DEFAULT clock_timestamp();
ALTER TABLE identity.accounts ADD COLUMN updated_at timestamptz NOT NULL DEFAULT clock_timestamp();
CREATE VIEW public.users AS
 SELECT a.login_number AS id,a.external_account_id::bigint AS gitlab_user_id,
        a.username::text,u.display_name::text AS name,m.role,a.created_at,a.updated_at,
        substr(i.base_url,9) AS gitlab_host
 FROM identity.accounts a JOIN identity.users u ON a.user_id=u.id JOIN identity.issuers i ON i.id=a.issuer_id
 JOIN identity.provider_memberships m ON m.user_id=u.id AND m.provider_id=repository.provider()
 WHERE u.disabled_at IS NULL;
CREATE FUNCTION identity.save_login() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); issuer uuid; person uuid; account uuid;
BEGIN
  IF TG_OP='INSERT' THEN
    issuer:=repository.issuer(NEW.gitlab_host);
    PERFORM FROM identity.issuers WHERE id=issuer FOR NO KEY UPDATE;
    SELECT id,user_id,login_number INTO account,person,NEW.id FROM identity.accounts
      WHERE issuer_id=issuer AND external_account_id=NEW.gitlab_user_id::text;
    IF person IS NULL THEN
      INSERT INTO identity.users(display_name) VALUES (NEW.name) RETURNING id INTO person;
      INSERT INTO identity.accounts(user_id,issuer_id,external_account_id,username)
        VALUES (person,issuer,NEW.gitlab_user_id::text,NEW.username) RETURNING id,login_number INTO account,NEW.id;
    END IF;
    INSERT INTO identity.provider_memberships VALUES (p,person,coalesce(NEW.role,'user')) ON CONFLICT DO NOTHING;
  ELSE
    IF OLD.gitlab_host<>NEW.gitlab_host OR OLD.gitlab_user_id<>NEW.gitlab_user_id THEN
      RAISE EXCEPTION 'Sign in with the account at the new issuer' USING ERRCODE='23514';
    END IF;
    SELECT id,user_id INTO STRICT account,person FROM identity.accounts WHERE login_number=NEW.id;
    UPDATE identity.provider_memberships SET role=NEW.role WHERE provider_id=p AND user_id=person;
  END IF;
  UPDATE identity.users SET display_name=NEW.name WHERE id=person;
  UPDATE identity.accounts SET username=NEW.username,updated_at=clock_timestamp() WHERE id=account;
  RETURN NEW;
END $$;
CREATE TRIGGER save_login INSTEAD OF INSERT OR UPDATE ON public.users FOR EACH ROW EXECUTE FUNCTION identity.save_login();

ALTER TABLE identity.sessions ADD COLUMN session_key text UNIQUE NOT NULL;
ALTER TABLE identity.sessions ADD COLUMN csrf_token text NOT NULL;
ALTER TABLE identity.sessions ADD COLUMN created_at timestamptz NOT NULL DEFAULT clock_timestamp();
CREATE VIEW public.sessions AS
 SELECT s.session_key AS id,a.login_number AS user_id,s.csrf_token,s.expires_at,s.created_at
 FROM identity.sessions s JOIN identity.accounts a ON a.user_id=s.user_id WHERE s.revoked_at IS NULL;
CREATE FUNCTION identity.session_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    DELETE FROM repository.repository_approvals WHERE session_id=OLD.id;
    UPDATE identity.sessions SET revoked_at=clock_timestamp() WHERE session_key=OLD.id;
    RETURN OLD;
  END IF;
  INSERT INTO identity.sessions(user_id,expires_at,session_key,csrf_token)
    SELECT user_id,NEW.expires_at,NEW.id,NEW.csrf_token FROM identity.accounts WHERE login_number=NEW.user_id;
  RETURN NEW;
END $$;
CREATE TRIGGER session_change INSTEAD OF INSERT OR DELETE ON public.sessions FOR EACH ROW EXECUTE FUNCTION identity.session_change();
ALTER TABLE identity.workstations ADD COLUMN device text NOT NULL UNIQUE;
CREATE VIEW public.provider_workstation AS
 SELECT w.device,a.login_number AS user_id,w.expires_at FROM identity.workstations w
 JOIN identity.accounts a ON a.user_id=w.user_id WHERE w.revoked_at IS NULL;
CREATE FUNCTION identity.device_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    UPDATE identity.workstations SET revoked_at=clock_timestamp() WHERE device=OLD.device;
    RETURN OLD;
  END IF;
  INSERT INTO identity.workstations(user_id,device,name,expires_at)
    SELECT user_id,NEW.device,NEW.device,NEW.expires_at FROM identity.accounts WHERE login_number=NEW.user_id
    ON CONFLICT (device) DO UPDATE SET user_id=EXCLUDED.user_id,expires_at=EXCLUDED.expires_at,revoked_at=NULL;
  RETURN NEW;
END $$;
CREATE TRIGGER device_change INSTEAD OF INSERT OR UPDATE OR DELETE ON public.provider_workstation FOR EACH ROW EXECUTE FUNCTION identity.device_change();

-- PostgreSQL never stores the decryption key. The service supplies it on
-- its private connection from the protected GitLab credentials.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA identity;
ALTER TABLE identity.connections ADD COLUMN connection_number integer GENERATED ALWAYS AS IDENTITY UNIQUE;
ALTER TABLE identity.credentials ADD COLUMN scopes text NOT NULL;
ALTER TABLE identity.credentials ADD COLUMN oauth_redirect_uri text;
ALTER TABLE identity.credentials ADD COLUMN created_at timestamptz NOT NULL DEFAULT clock_timestamp();
ALTER TABLE identity.credentials ADD COLUMN updated_at timestamptz NOT NULL DEFAULT clock_timestamp();
CREATE VIEW identity.gitlab_connections AS
 SELECT c.connection_number AS id,a.login_number AS user_id,substr(i.base_url,9) AS git_host,
   identity.pgp_sym_decrypt(k.access_token,current_setting('hostenv.credential_key')) AS token,
   k.scopes,k.created_at,k.updated_at,
   identity.pgp_sym_decrypt(k.refresh_token,current_setting('hostenv.credential_key')) AS refresh_token,
   k.expires_at,k.oauth_redirect_uri
 FROM identity.credentials k JOIN identity.connections c ON c.id=k.connection_id
 JOIN identity.accounts a ON a.id=c.account_id JOIN identity.issuers i ON i.id=a.issuer_id
 JOIN identity.connection_periods cp ON cp.connection_id=c.id AND cp.revoked_at IS NULL;
CREATE FUNCTION identity.save_credential() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE owner_id uuid; conn uuid; secret text:=current_setting('hostenv.credential_key');
BEGIN
  SELECT a.id INTO STRICT owner_id FROM identity.accounts a JOIN identity.issuers i ON i.id=a.issuer_id
    WHERE a.login_number=NEW.user_id AND i.base_url='https://'||NEW.git_host FOR NO KEY UPDATE OF a;
  IF TG_OP='INSERT' THEN
    INSERT INTO identity.connections(account_id) VALUES (owner_id) ON CONFLICT (account_id) DO NOTHING;
  END IF;
  SELECT id,connection_number INTO STRICT conn,NEW.id FROM identity.connections WHERE account_id=owner_id FOR UPDATE;
  IF TG_OP='INSERT' THEN
    UPDATE identity.connection_periods SET revoked_at=clock_timestamp() WHERE connection_id=conn AND revoked_at IS NULL;
    INSERT INTO identity.connection_periods(connection_id) VALUES (conn);
  ELSIF NOT EXISTS(SELECT FROM identity.connection_periods WHERE connection_id=conn AND revoked_at IS NULL) THEN
    RAISE EXCEPTION 'Sign in to renew the withdrawn connection' USING ERRCODE='23514';
  END IF;
  INSERT INTO identity.credentials(connection_id,access_token,refresh_token,expires_at,scopes,oauth_redirect_uri,created_at,updated_at)
    VALUES (conn,identity.pgp_sym_encrypt(NEW.token,secret),identity.pgp_sym_encrypt(NEW.refresh_token,secret),
      NEW.expires_at,NEW.scopes,NEW.oauth_redirect_uri,coalesce(NEW.created_at,clock_timestamp()),coalesce(NEW.updated_at,clock_timestamp()))
    ON CONFLICT (connection_id) DO UPDATE SET
      access_token=EXCLUDED.access_token,refresh_token=EXCLUDED.refresh_token,expires_at=EXCLUDED.expires_at,
      renewal_version=identity.credentials.renewal_version+1,scopes=EXCLUDED.scopes,
      oauth_redirect_uri=EXCLUDED.oauth_redirect_uri,created_at=EXCLUDED.created_at,updated_at=EXCLUDED.updated_at;
  RETURN NEW;
END $$;
CREATE TRIGGER save_credential INSTEAD OF INSERT OR UPDATE ON identity.gitlab_connections
 FOR EACH ROW EXECUTE FUNCTION identity.save_credential();

-- A role change and its record commit together. An HTTP sign-in can
-- refresh the username without recording a second grant of the same role.
CREATE TABLE deployment.access_events (
  provider_id uuid, event_id uuid, user_id uuid REFERENCES identity.users,
  role text CHECK (role IN ('admin','user')), grant_id uuid, withdrawn boolean NOT NULL,
  CHECK ((user_id IS NOT NULL AND grant_id IS NULL AND withdrawn=(role IS NULL))
      OR (user_id IS NULL AND grant_id IS NOT NULL AND role IS NULL)),
  PRIMARY KEY(provider_id,event_id),
  FOREIGN KEY(provider_id,event_id) REFERENCES deployment.events,
  FOREIGN KEY(provider_id,grant_id) REFERENCES repository.access_grants
);
CREATE TRIGGER keep_access_events BEFORE UPDATE OR DELETE ON deployment.access_events
  FOR EACH ROW EXECUTE FUNCTION deployment.retain_history();
CREATE FUNCTION deployment.record_access() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p uuid; op uuid; ev uuid; person uuid; permission uuid; new_role text; withdrawn boolean; actor uuid;
BEGIN
  IF TG_TABLE_NAME='provider_memberships' THEN
    IF TG_OP='UPDATE' AND OLD.role=NEW.role THEN RETURN NULL; END IF;
    withdrawn:=TG_OP='DELETE';
    IF withdrawn THEN p:=OLD.provider_id; person:=OLD.user_id;
    ELSE p:=NEW.provider_id; person:=NEW.user_id; new_role:=NEW.role; END IF;
  ELSE
    IF TG_OP='UPDATE' AND OLD.revoked_at IS NOT DISTINCT FROM NEW.revoked_at THEN RETURN NULL; END IF;
    p:=NEW.provider_id; permission:=NEW.id; withdrawn:=NEW.revoked_at IS NOT NULL;
    IF NOT withdrawn THEN actor:=NEW.granted_by; END IF;
  END IF;
  INSERT INTO deployment.operations(provider_id,kind,completed_at,outcome)
    VALUES(p,'admin',clock_timestamp(),'succeeded') RETURNING id INTO op;
  ev:=deployment.record_event(p,op,NULL,'membership',actor);
  INSERT INTO deployment.access_events VALUES(p,ev,person,new_role,permission,withdrawn);
  RETURN NULL;
END $$;
CREATE TRIGGER membership_history AFTER INSERT OR UPDATE OR DELETE ON identity.provider_memberships
  FOR EACH ROW EXECUTE FUNCTION deployment.record_access();
CREATE TRIGGER grant_history AFTER INSERT OR UPDATE OF revoked_at ON repository.access_grants
  FOR EACH ROW EXECUTE FUNCTION deployment.record_access();
