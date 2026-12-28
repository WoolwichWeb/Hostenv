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
  UNIQUE (user_id,id), UNIQUE (issuer_id,external_account_id)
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
  renewal_pending boolean NOT NULL DEFAULT false,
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
  PRIMARY KEY (provider_id,id)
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
  project_id uuid,
  CHECK ((kind='project')=(project_id IS NOT NULL)),
  UNIQUE (provider_id,project_id),
  FOREIGN KEY (provider_id,project_id) REFERENCES repository.projects,
  PRIMARY KEY (provider_id,id)
);
CREATE UNIQUE INDEX configuration_consumer ON repository.consumers(provider_id) WHERE kind='provider';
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
  PRIMARY KEY (provider_id,delivery_id),
  FOREIGN KEY (provider_id,delivery_id) REFERENCES repository.deliveries
);
-- One hosted endpoint serves a single provider. Its permanent ID is
-- copied with the history. A destination has no binding until restore.
CREATE TABLE repository.configuration (
  provider_id uuid PRIMARY KEY REFERENCES repository.providers,
  consumer_id uuid NOT NULL, provider_url identity.nonempty NOT NULL,
  provider_branch identity.nonempty NOT NULL, git_host identity.nonempty NOT NULL,
  FOREIGN KEY (provider_id,consumer_id) REFERENCES repository.consumers
);
ALTER TABLE identity.accounts ADD COLUMN login_number integer GENERATED ALWAYS AS IDENTITY UNIQUE;
ALTER TABLE identity.accounts ADD COLUMN created_at timestamptz NOT NULL DEFAULT clock_timestamp();
ALTER TABLE identity.accounts ADD COLUMN updated_at timestamptz NOT NULL DEFAULT clock_timestamp();
ALTER TABLE identity.sessions ADD COLUMN session_key text UNIQUE NOT NULL;
ALTER TABLE identity.sessions ADD COLUMN csrf_token text NOT NULL;
ALTER TABLE identity.sessions ADD COLUMN created_at timestamptz NOT NULL DEFAULT clock_timestamp();
ALTER TABLE identity.workstations ADD COLUMN device text NOT NULL UNIQUE;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA identity;
ALTER TABLE identity.connections ADD COLUMN connection_number integer GENERATED ALWAYS AS IDENTITY UNIQUE;
ALTER TABLE identity.credentials ADD COLUMN scopes text NOT NULL;
ALTER TABLE identity.credentials ADD COLUMN oauth_redirect_uri text;
ALTER TABLE identity.credentials ADD COLUMN created_at timestamptz NOT NULL DEFAULT clock_timestamp();
ALTER TABLE identity.credentials ADD COLUMN updated_at timestamptz NOT NULL DEFAULT clock_timestamp();
ALTER TABLE repository.projects ADD COLUMN registration_number integer GENERATED BY DEFAULT AS IDENTITY;
ALTER TABLE repository.projects ADD UNIQUE(provider_id,registration_number);
ALTER TABLE repository.projects ADD COLUMN flake_input text;
CREATE UNIQUE INDEX active_project_name ON repository.projects(provider_id,organisation,name) WHERE retired_at IS NULL;
CREATE UNIQUE INDEX project_input ON repository.projects(provider_id,flake_input) WHERE retired_at IS NULL;
ALTER TABLE repository.projects ADD COLUMN webhook_address text CHECK (webhook_address ~ '^project-[0-9a-f]{48}$');
ALTER TABLE repository.projects ADD UNIQUE(provider_id,webhook_address);
ALTER TABLE repository.projects ADD COLUMN created_at timestamptz NOT NULL DEFAULT clock_timestamp();
ALTER TABLE repository.projects ADD COLUMN updated_at timestamptz NOT NULL DEFAULT clock_timestamp();
ALTER TABLE repository.sources ADD COLUMN clone_url text;
CREATE TABLE repository.hook_owners (
  provider_id uuid, project_id integer, user_id integer REFERENCES identity.accounts(login_number),
  id integer GENERATED ALWAYS AS IDENTITY,
  PRIMARY KEY (provider_id,project_id), UNIQUE(provider_id,id),
  FOREIGN KEY (provider_id,project_id) REFERENCES repository.projects(provider_id,registration_number)
);
CREATE TABLE repository.reviewed_projects (
  provider_id uuid, input_name identity.nonempty, repository_id uuid REFERENCES repository.repositories,
  consumer_id uuid NOT NULL, PRIMARY KEY(provider_id,input_name,repository_id),
  UNIQUE(provider_id,consumer_id), FOREIGN KEY(provider_id,consumer_id) REFERENCES repository.consumers
);
CREATE TABLE repository.grant_checks (
  provider_id uuid, grant_id uuid, consumer_repo text NOT NULL, external_consumer_id bigint NOT NULL,
  checked_at timestamptz, problem text, retry_at timestamptz,
  PRIMARY KEY (provider_id,grant_id),
  FOREIGN KEY (provider_id,grant_id) REFERENCES repository.access_grants
);
