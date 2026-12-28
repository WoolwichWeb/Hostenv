CREATE TABLE handoff.installations (
  provider_id uuid REFERENCES repository.providers, id uuid DEFAULT gen_random_uuid(),
  server_name deployment.name NOT NULL, created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  retired_at timestamptz, PRIMARY KEY (provider_id,id)
);
CREATE TABLE deployment.attempts (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(),
  operation_id uuid NOT NULL, installation_id uuid NOT NULL,
  attempt_number deployment.number NOT NULL, started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  finished_at timestamptz, outcome text CHECK (outcome IN ('succeeded','failed','interrupted','paused','cancelled')),
  CHECK ((finished_at IS NULL)=(outcome IS NULL)),
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,operation_id,attempt_number),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,installation_id) REFERENCES handoff.installations
);
CREATE UNIQUE INDEX open_attempt ON deployment.attempts(provider_id,operation_id) WHERE finished_at IS NULL;
CREATE TABLE deployment.attempt_plans (
  provider_id uuid, operation_id uuid, attempt_number deployment.number, plan_id uuid NOT NULL,
  PRIMARY KEY (provider_id,operation_id,attempt_number),
  UNIQUE (provider_id,operation_id,attempt_number,plan_id),
  FOREIGN KEY (provider_id,operation_id,attempt_number) REFERENCES deployment.attempts(provider_id,operation_id,attempt_number),
  FOREIGN KEY (provider_id,operation_id,plan_id) REFERENCES deployment.plans(provider_id,deployment_id,id)
);
CREATE TABLE deployment.project_update_results (
  provider_id uuid, operation_id uuid, attempt_number deployment.number, project_id uuid,
  previous_revision_id uuid REFERENCES repository.revisions,
  proposed_revision_id uuid REFERENCES repository.revisions,
  outcome text NOT NULL CHECK (outcome IN ('succeeded','failed','unchanged')),
  explanation text, PRIMARY KEY (provider_id,operation_id,attempt_number,project_id),
  FOREIGN KEY (provider_id,operation_id,attempt_number) REFERENCES deployment.attempts(provider_id,operation_id,attempt_number),
  FOREIGN KEY (provider_id,operation_id,project_id) REFERENCES deployment.project_updates
);
CREATE TABLE deployment.events (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), operation_id uuid NOT NULL,
  attempt_number deployment.number, sequence_number deployment.number NOT NULL,
  occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  event_type text NOT NULL CHECK (event_type IN (
    'accepted','claimed','started','succeeded','failed','cancelled','interrupted','paused','released',
    'approved','rejected','superseded','retry','observed','confirmed','progress','selection','publication',
    'activation','verification','migration','retirement','dns','handoff','membership','result')),
  UNIQUE (provider_id,id,operation_id,attempt_number),
  actor_id uuid REFERENCES identity.users,
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,operation_id,sequence_number),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,operation_id,attempt_number) REFERENCES deployment.attempts(provider_id,operation_id,attempt_number)
);
CREATE INDEX attempt_events ON deployment.events(provider_id,operation_id,attempt_number,sequence_number);
CREATE TABLE deployment.target_events (
  provider_id uuid, event_id uuid, target_id uuid NOT NULL, requirement_number deployment.number,
  action text NOT NULL CHECK (action IN ('intended','succeeded','failed','skipped','unnecessary','confirmed','observed')),
  PRIMARY KEY (provider_id,event_id),
  operation_id uuid NOT NULL, attempt_number deployment.number NOT NULL, plan_id uuid NOT NULL,
  FOREIGN KEY (provider_id,event_id,operation_id,attempt_number) REFERENCES deployment.events(provider_id,id,operation_id,attempt_number),
  FOREIGN KEY (provider_id,operation_id,attempt_number,plan_id) REFERENCES deployment.attempt_plans(provider_id,operation_id,attempt_number,plan_id),
  FOREIGN KEY (provider_id,plan_id,target_id) REFERENCES deployment.targets(provider_id,plan_id,id),
  FOREIGN KEY (provider_id,target_id,requirement_number) REFERENCES deployment.requirements(provider_id,target_id,requirement_number)
);
CREATE INDEX target_results ON deployment.target_events(provider_id,target_id);
CREATE TABLE deployment.verification_results (
  provider_id uuid, event_id uuid, check_name identity.nonempty NOT NULL,
  result text NOT NULL CHECK (result IN ('passed','failed','skipped','unnecessary')), explanation text,
  PRIMARY KEY (provider_id,event_id),
  FOREIGN KEY (provider_id,event_id) REFERENCES deployment.target_events
);
CREATE TABLE deployment.migration_events (
  provider_id uuid, event_id uuid, source_server deployment.name NOT NULL,
  destination_server deployment.name NOT NULL, backup_id text, restored_snapshot_id text,
  PRIMARY KEY (provider_id,event_id),
  FOREIGN KEY (provider_id,event_id) REFERENCES deployment.target_events
);
CREATE TABLE deployment.failures (
  provider_id uuid, event_id uuid, failure_type identity.nonempty NOT NULL, explanation text NOT NULL,
  subject text, published_projects text[], rejected_projects text[],
  diagnostic jsonb, retryable boolean NOT NULL, next_step identity.nonempty NOT NULL,
  PRIMARY KEY (provider_id,event_id),
  FOREIGN KEY (provider_id,event_id) REFERENCES deployment.events
);
CREATE TABLE deployment.requirement_evidence (
  provider_id uuid, requirement_id uuid, event_id uuid,
  verified_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider_id,requirement_id,event_id),
  FOREIGN KEY (provider_id,requirement_id) REFERENCES deployment.requirements,
  FOREIGN KEY (provider_id,event_id) REFERENCES deployment.target_events
);
CREATE TABLE deployment.confirmations (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), target_id uuid NOT NULL, event_id uuid NOT NULL,
  confirmed_at timestamptz NOT NULL DEFAULT clock_timestamp(), change_number deployment.number NOT NULL,
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,event_id), UNIQUE (provider_id,target_id),
  UNIQUE (provider_id,change_number),
  FOREIGN KEY (provider_id,target_id) REFERENCES deployment.targets,
  FOREIGN KEY (provider_id,event_id) REFERENCES deployment.target_events
);
CREATE TABLE deployment.fulfilments (
  provider_id uuid, requirement_id uuid, confirmation_id uuid NOT NULL,
  accepted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider_id,requirement_id),
  FOREIGN KEY (provider_id,requirement_id) REFERENCES deployment.requirements,
  FOREIGN KEY (provider_id,confirmation_id) REFERENCES deployment.confirmations
);
CREATE TABLE deployment.holds (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), operation_id uuid NOT NULL,
  reason text NOT NULL CHECK (reason IN ('repository','ssh','access','move','review','cleanup','operator','publisher','ownership','inspection')),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(), released_at timestamptz, resolution_sequence deployment.number,
  recovery_sequence deployment.number CHECK (recovery_sequence IS NULL OR reason='operator'),
  CHECK ((released_at IS NULL)=(resolution_sequence IS NULL)),
  PRIMARY KEY (provider_id,id), FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  UNIQUE (provider_id,id,operation_id),
  FOREIGN KEY (provider_id,operation_id,recovery_sequence) REFERENCES deployment.events(provider_id,operation_id,sequence_number),
  FOREIGN KEY (provider_id,operation_id,resolution_sequence) REFERENCES deployment.events(provider_id,operation_id,sequence_number)
);
CREATE INDEX active_holds ON deployment.holds(provider_id,operation_id) WHERE released_at IS NULL;
CREATE UNIQUE INDEX active_recovery_hold ON deployment.holds(provider_id,operation_id)
 WHERE recovery_sequence IS NOT NULL AND released_at IS NULL;
CREATE TABLE deployment.hold_targets (
  provider_id uuid, hold_id uuid, target_id uuid,
  PRIMARY KEY (provider_id,hold_id,target_id),
  operation_id uuid NOT NULL, plan_id uuid NOT NULL,
  FOREIGN KEY (provider_id,hold_id,operation_id) REFERENCES deployment.holds(provider_id,id,operation_id),
  FOREIGN KEY (provider_id,operation_id,plan_id) REFERENCES deployment.plans(provider_id,deployment_id,id),
  FOREIGN KEY (provider_id,plan_id,target_id) REFERENCES deployment.targets(provider_id,plan_id,id)
);
CREATE TABLE deployment.repository_holds (
  provider_id uuid, hold_id uuid, consumer_id uuid NOT NULL,
  repository_id uuid NOT NULL REFERENCES repository.repositories, capability repository.capability NOT NULL,
  PRIMARY KEY (provider_id,hold_id),
  FOREIGN KEY (provider_id,hold_id) REFERENCES deployment.holds,
  FOREIGN KEY (provider_id,consumer_id) REFERENCES repository.consumers
);
CREATE TABLE deployment.cleanup_holds (
  provider_id uuid, hold_id uuid, requirement_id uuid NOT NULL,
  PRIMARY KEY (provider_id,hold_id),
  FOREIGN KEY (provider_id,hold_id) REFERENCES deployment.holds,
  FOREIGN KEY (provider_id,requirement_id) REFERENCES deployment.requirements
);
CREATE TABLE deployment.reviews (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), hold_id uuid NOT NULL,
  subject_digest deployment.digest NOT NULL, requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider_id,id), FOREIGN KEY (provider_id,hold_id) REFERENCES deployment.holds
);
CREATE TABLE deployment.review_decisions (
  provider_id uuid, review_id uuid, user_id uuid NOT NULL,
  decision text NOT NULL CHECK (decision IN ('approve','reject','cancel')),
  decided_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider_id,review_id),
  FOREIGN KEY (provider_id,review_id) REFERENCES deployment.reviews,
  FOREIGN KEY (provider_id,user_id) REFERENCES identity.provider_memberships
);
CREATE TABLE deployment.reassessments (
  provider_id uuid, target_id uuid, observation_id uuid,
  resolved_event_id uuid, PRIMARY KEY (provider_id,target_id,observation_id),
  FOREIGN KEY (provider_id,target_id) REFERENCES deployment.targets,
  FOREIGN KEY (provider_id,resolved_event_id) REFERENCES deployment.events
);
CREATE TABLE deployment.ssh_endpoints (
  provider_id uuid REFERENCES repository.providers, id uuid DEFAULT gen_random_uuid(),
  server_name deployment.name NOT NULL, hostname identity.nonempty NOT NULL, port integer NOT NULL CHECK(port BETWEEN 1 AND 65535),
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,server_name,hostname,port)
);
CREATE TABLE deployment.ssh_host_keys (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), endpoint_id uuid NOT NULL,
  algorithm identity.nonempty NOT NULL, fingerprint identity.nonempty NOT NULL, public_key identity.nonempty NOT NULL,
  observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,endpoint_id,algorithm,fingerprint),
  FOREIGN KEY (provider_id,endpoint_id) REFERENCES deployment.ssh_endpoints
);
CREATE TABLE deployment.ssh_reviews (
  provider_id uuid, review_id uuid, host_key_id uuid NOT NULL, superseded_at timestamptz,
  PRIMARY KEY (provider_id,review_id),
  FOREIGN KEY (provider_id,review_id) REFERENCES deployment.reviews,
  FOREIGN KEY (provider_id,host_key_id) REFERENCES deployment.ssh_host_keys
);
CREATE TABLE deployment.ssh_approvals (
  provider_id uuid, review_id uuid, withdrawn_at timestamptz,
  PRIMARY KEY (provider_id,review_id),
  FOREIGN KEY (provider_id,review_id) REFERENCES deployment.ssh_reviews,
  FOREIGN KEY (provider_id,review_id) REFERENCES deployment.review_decisions
);
CREATE TABLE deployment.repository_observations (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), source_id uuid NOT NULL,
  observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  outcome text NOT NULL CHECK (outcome IN ('present','absent','failed')),
  branch_revision_id uuid REFERENCES repository.revisions, checkout_revision_id uuid REFERENCES repository.revisions,
  modified boolean, publisher text CHECK (publisher IN ('local','service')), diagnostic jsonb,
  CHECK ((outcome='present')=(branch_revision_id IS NOT NULL) AND (outcome='present' OR publisher IS NULL)),
  PRIMARY KEY (provider_id,id), FOREIGN KEY (provider_id,source_id) REFERENCES repository.sources
);
ALTER TABLE deployment.reassessments ADD FOREIGN KEY(provider_id,observation_id)
  REFERENCES deployment.repository_observations;
CREATE UNIQUE INDEX pending_reassessment ON deployment.reassessments(provider_id,target_id)
  WHERE resolved_event_id IS NULL;
CREATE INDEX observed_source ON deployment.repository_observations(provider_id,source_id,observed_at DESC);
CREATE TABLE deployment.server_observations (
  provider_id uuid REFERENCES repository.providers, id uuid DEFAULT gen_random_uuid(),
  server_name deployment.name NOT NULL, observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  outcome text NOT NULL CHECK (outcome IN ('reachable','unreachable','failed')),
  running_system_path deployment.store_path, diagnostic jsonb,
  PRIMARY KEY (provider_id,id)
);
CREATE INDEX observed_server ON deployment.server_observations(provider_id,server_name,observed_at DESC);
CREATE TABLE deployment.profile_observations (
  provider_id uuid, observation_id uuid, profile_name deployment.name,
  outcome text NOT NULL CHECK (outcome IN ('installed','missing','unknown','failed')),
  installed_path deployment.store_path, running_path deployment.store_path, diagnostic jsonb,
  CHECK ((outcome='installed')=(installed_path IS NOT NULL)),
  PRIMARY KEY (provider_id,observation_id,profile_name),
  FOREIGN KEY (provider_id,observation_id) REFERENCES deployment.server_observations
);
CREATE TABLE deployment.health_observations (
  provider_id uuid, observation_id uuid, profile_name deployment.name, check_name identity.nonempty,
  result text NOT NULL CHECK (result IN ('passed','failed','skipped','unnecessary')), explanation text,
  PRIMARY KEY (provider_id,observation_id,profile_name,check_name),
  FOREIGN KEY (provider_id,observation_id,profile_name) REFERENCES deployment.profile_observations
);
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
