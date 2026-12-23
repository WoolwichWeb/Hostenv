-- Shared identities have no provider prefix. All other foreign keys carry
-- the provider, including references to installations that have retired.
CREATE SCHEMA identity;
CREATE SCHEMA repository;
CREATE SCHEMA deployment;
CREATE SCHEMA handoff;
CREATE SCHEMA local;

CREATE DOMAIN identity.nonempty AS text CHECK (btrim(VALUE) <> '');
CREATE DOMAIN deployment.digest AS bytea CHECK (octet_length(VALUE) = 32);
CREATE DOMAIN deployment.number AS bigint CHECK (VALUE > 0);
CREATE DOMAIN deployment.name AS text
  CHECK (VALUE ~ '^[a-zA-Z0-9_-]+([.][a-zA-Z0-9_-]+)*$');
CREATE DOMAIN deployment.store_path AS text
  CHECK (VALUE ~ '^/[^[:cntrl:]]+/[^/[:space:]]+$' AND VALUE !~ '/[.][.]?(/|$)');
CREATE DOMAIN repository.commit_hash AS text CHECK (VALUE ~ '^([a-f0-9]{40}|[a-f0-9]{64})$');
CREATE DOMAIN repository.capability AS text CHECK (VALUE IN ('read','publish','hooks'));

CREATE TABLE repository.providers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name identity.nonempty NOT NULL UNIQUE
);
CREATE TABLE identity.users (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  display_name identity.nonempty NOT NULL,
  disabled_at timestamptz
);
CREATE TABLE identity.issuers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  base_url identity.nonempty NOT NULL UNIQUE,
  service_type text NOT NULL CHECK (service_type IN ('gitlab','github'))
);
CREATE TABLE identity.accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES identity.users,
  issuer_id uuid NOT NULL REFERENCES identity.issuers,
  external_account_id identity.nonempty NOT NULL,
  username identity.nonempty NOT NULL,
  UNIQUE (issuer_id,external_account_id)
);
CREATE TABLE identity.connections (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL UNIQUE REFERENCES identity.accounts
);
CREATE TABLE identity.connection_periods (
  connection_id uuid REFERENCES identity.connections,
  authorised_at timestamptz DEFAULT clock_timestamp(),
  revoked_at timestamptz CHECK (revoked_at >= authorised_at),
  PRIMARY KEY (connection_id,authorised_at)
);
CREATE UNIQUE INDEX connection_open ON identity.connection_periods(connection_id) WHERE revoked_at IS NULL;
CREATE TABLE identity.credentials (
  connection_id uuid PRIMARY KEY REFERENCES identity.connections,
  access_token bytea NOT NULL,
  refresh_token bytea,
  expires_at timestamptz,
  renewal_version deployment.number NOT NULL DEFAULT 1
);
REVOKE ALL ON identity.credentials FROM PUBLIC;
CREATE TABLE identity.provider_memberships (
  provider_id uuid REFERENCES repository.providers,
  user_id uuid REFERENCES identity.users,
  role text NOT NULL CHECK (role IN ('admin','user')),
  PRIMARY KEY (provider_id,user_id)
);
CREATE TABLE identity.sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES identity.users,
  expires_at timestamptz NOT NULL,
  revoked_at timestamptz
);
CREATE TABLE identity.workstations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES identity.users,
  name identity.nonempty NOT NULL,
  authorised_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  expires_at timestamptz,
  revoked_at timestamptz
);
CREATE TABLE repository.projects (
  provider_id uuid REFERENCES repository.providers,
  id uuid DEFAULT gen_random_uuid(),
  organisation identity.nonempty NOT NULL,
  name identity.nonempty NOT NULL,
  retired_at timestamptz,
  PRIMARY KEY (provider_id,id),
  UNIQUE (provider_id,organisation,name)
);
CREATE TABLE repository.repositories (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  issuer_id uuid NOT NULL REFERENCES identity.issuers,
  external_repository_id identity.nonempty NOT NULL,
  UNIQUE (issuer_id,external_repository_id)
);
CREATE TABLE repository.repository_paths (
  repository_id uuid REFERENCES repository.repositories,
  id uuid DEFAULT gen_random_uuid(),
  path identity.nonempty NOT NULL,
  valid_from timestamptz NOT NULL DEFAULT clock_timestamp(),
  valid_until timestamptz CHECK (valid_until >= valid_from),
  PRIMARY KEY (repository_id,id)
);
CREATE UNIQUE INDEX current_path ON repository.repository_paths(repository_id) WHERE valid_until IS NULL;
CREATE INDEX path_period ON repository.repository_paths(path,valid_from);
CREATE TABLE repository.revisions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  repository_id uuid NOT NULL REFERENCES repository.repositories,
  commit_hash repository.commit_hash NOT NULL,
  UNIQUE (repository_id,commit_hash)
);
CREATE TABLE repository.consumers (
  provider_id uuid REFERENCES repository.providers,
  id uuid DEFAULT gen_random_uuid(),
  kind text NOT NULL CHECK (kind IN ('provider','project')),
  PRIMARY KEY (provider_id,id)
);
CREATE UNIQUE INDEX configuration_consumer ON repository.consumers(provider_id) WHERE kind='provider';
CREATE TABLE repository.project_consumers (
  provider_id uuid, consumer_id uuid, project_id uuid NOT NULL,
  PRIMARY KEY (provider_id,consumer_id),
  UNIQUE (provider_id,project_id),
  FOREIGN KEY (provider_id,consumer_id) REFERENCES repository.consumers,
  FOREIGN KEY (provider_id,project_id) REFERENCES repository.projects
);
CREATE TABLE repository.sources (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(),
  consumer_id uuid NOT NULL,
  repository_id uuid NOT NULL REFERENCES repository.repositories,
  branch identity.nonempty NOT NULL,
  flake_root identity.nonempty NOT NULL,
  valid_from timestamptz NOT NULL DEFAULT clock_timestamp(),
  valid_until timestamptz CHECK (valid_until >= valid_from),
  PRIMARY KEY (provider_id,id),
  FOREIGN KEY (provider_id,consumer_id) REFERENCES repository.consumers
);
CREATE UNIQUE INDEX current_source ON repository.sources(provider_id,consumer_id) WHERE valid_until IS NULL;
CREATE TABLE repository.access_grants (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(),
  consumer_id uuid NOT NULL,
  repository_id uuid NOT NULL, approved_path_id uuid NOT NULL,
  connection_id uuid NOT NULL REFERENCES identity.connections,
  capability repository.capability NOT NULL,
  granted_by uuid NOT NULL,
  granted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  revoked_at timestamptz CHECK (revoked_at >= granted_at),
  PRIMARY KEY (provider_id,id),
  FOREIGN KEY (provider_id,consumer_id) REFERENCES repository.consumers,
  FOREIGN KEY (repository_id,approved_path_id) REFERENCES repository.repository_paths,
  FOREIGN KEY (provider_id,granted_by) REFERENCES identity.provider_memberships
);
CREATE UNIQUE INDEX current_grant ON repository.access_grants(provider_id,consumer_id,repository_id,capability)
  WHERE revoked_at IS NULL;

-- The issuer row serialises a rename with a different repository taking
-- the old name. An old authorisation cannot follow either change.
CREATE FUNCTION repository.reserve_path() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE issuer uuid;
BEGIN
  SELECT i.id INTO STRICT issuer FROM identity.issuers i JOIN repository.repositories r ON r.issuer_id=i.id
    WHERE r.id=NEW.repository_id FOR UPDATE OF i;
  IF TG_OP='UPDATE' AND (OLD.valid_until IS NOT NULL OR NEW.valid_until IS NULL OR
      (NEW.repository_id,NEW.id,NEW.path,NEW.valid_from) IS DISTINCT FROM
      (OLD.repository_id,OLD.id,OLD.path,OLD.valid_from)) THEN
    RAISE EXCEPTION 'Close the current repository path before adding the new path' USING ERRCODE='23514';
  END IF;
  IF EXISTS (SELECT FROM repository.repository_paths p JOIN repository.repositories r ON r.id=p.repository_id
      WHERE (p.repository_id,p.id)<>(NEW.repository_id,NEW.id) AND
        (p.repository_id=NEW.repository_id OR (r.issuer_id=issuer AND p.path=NEW.path))
        AND tstzrange(p.valid_from,p.valid_until) && tstzrange(NEW.valid_from,NEW.valid_until)) THEN
    RAISE EXCEPTION 'The repository or path already has an assignment in that period' USING ERRCODE='23505';
  END IF;
  IF NEW.valid_until IS NOT NULL THEN
    UPDATE repository.access_grants SET revoked_at=NEW.valid_until
      WHERE repository_id=NEW.repository_id AND approved_path_id=NEW.id AND revoked_at IS NULL;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER path_assignment BEFORE INSERT OR UPDATE ON repository.repository_paths
  FOR EACH ROW EXECUTE FUNCTION repository.reserve_path();

CREATE FUNCTION repository.check_grant() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (
    SELECT FROM repository.repository_paths p
    JOIN repository.repositories r ON r.id=p.repository_id
    JOIN identity.accounts a ON a.issuer_id=r.issuer_id
    JOIN identity.connections c ON c.account_id=a.id
    JOIN identity.connection_periods cp ON cp.connection_id=c.id
    JOIN identity.provider_memberships m ON m.provider_id=NEW.provider_id AND m.user_id=NEW.granted_by
    WHERE (p.repository_id,p.id,c.id)=(NEW.repository_id,NEW.approved_path_id,NEW.connection_id)
      AND p.valid_until IS NULL AND cp.revoked_at IS NULL AND m.role='admin'
    FOR SHARE OF p,cp,m) THEN
    RAISE EXCEPTION 'Review the account, issuer and current repository path before granting access' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER grant_subject BEFORE INSERT ON repository.access_grants
  FOR EACH ROW WHEN (NEW.revoked_at IS NULL) EXECUTE FUNCTION repository.check_grant();

CREATE TABLE repository.webhooks (
  provider_id uuid REFERENCES repository.providers, id uuid DEFAULT gen_random_uuid(),
  repository_id uuid NOT NULL REFERENCES repository.repositories,
  external_hook_id identity.nonempty NOT NULL, endpoint identity.nonempty NOT NULL,
  secret_reference identity.nonempty NOT NULL,
  enabled_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  disabled_at timestamptz CHECK (disabled_at>=enabled_at),
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,repository_id,external_hook_id)
);
CREATE TABLE repository.subscriptions (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(),
  webhook_id uuid NOT NULL, consumer_id uuid NOT NULL,
  event_type text NOT NULL CHECK (event_type IN ('push','tag_push')),
  ref identity.nonempty NOT NULL, purpose text NOT NULL CHECK (purpose IN ('project','provider')),
  automatic boolean NOT NULL, valid_from timestamptz NOT NULL DEFAULT clock_timestamp(),
  valid_until timestamptz CHECK (valid_until>=valid_from),
  PRIMARY KEY (provider_id,id),
  FOREIGN KEY (provider_id,webhook_id) REFERENCES repository.webhooks,
  FOREIGN KEY (provider_id,consumer_id) REFERENCES repository.consumers
);
CREATE UNIQUE INDEX current_subscription ON repository.subscriptions(provider_id,webhook_id,consumer_id,event_type,ref,purpose)
  WHERE valid_until IS NULL;
CREATE TABLE repository.deliveries (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(),
  webhook_id uuid NOT NULL, external_delivery_id identity.nonempty NOT NULL,
  received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  event_type text NOT NULL CHECK (event_type IN ('push','tag_push','other')), ignored_reason identity.nonempty,
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,webhook_id,external_delivery_id),
  FOREIGN KEY (provider_id,webhook_id) REFERENCES repository.webhooks
);
CREATE TABLE repository.pushes (
  provider_id uuid, delivery_id uuid, ref identity.nonempty NOT NULL,
  before_revision_id uuid REFERENCES repository.revisions,
  after_revision_id uuid REFERENCES repository.revisions,
  CHECK (before_revision_id IS NOT NULL OR after_revision_id IS NOT NULL),
  PRIMARY KEY (provider_id,delivery_id),
  FOREIGN KEY (provider_id,delivery_id) REFERENCES repository.deliveries
);
