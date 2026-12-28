CREATE TABLE handoff.moves (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), deployment_id uuid NOT NULL,
  source_installation_id uuid NOT NULL, destination_installation_id uuid NOT NULL,
  generation_id uuid NOT NULL, base_revision_id uuid NOT NULL REFERENCES repository.revisions,
  reviewed_revision_id uuid NOT NULL REFERENCES repository.revisions,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(), deadline timestamptz NOT NULL,
  closed_at timestamptz,
  CHECK (source_installation_id<>destination_installation_id),
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,deployment_id),
  attempt_number deployment.number NOT NULL,
  FOREIGN KEY (provider_id,deployment_id,attempt_number) REFERENCES deployment.attempts(provider_id,operation_id,attempt_number),
  FOREIGN KEY (provider_id,deployment_id) REFERENCES deployment.deployments,
  FOREIGN KEY (provider_id,source_installation_id) REFERENCES handoff.installations,
  FOREIGN KEY (provider_id,destination_installation_id) REFERENCES handoff.installations,
  FOREIGN KEY (provider_id,generation_id) REFERENCES deployment.generations
);
CREATE UNIQUE INDEX open_move ON handoff.moves(provider_id) WHERE closed_at IS NULL;
CREATE TABLE deployment.move_holds (
  provider_id uuid, hold_id uuid, move_id uuid NOT NULL,
  PRIMARY KEY (provider_id,hold_id),
  FOREIGN KEY (provider_id,hold_id) REFERENCES deployment.holds,
  FOREIGN KEY (provider_id,move_id) REFERENCES handoff.moves
);
CREATE TABLE handoff.steps (
  provider_id uuid, move_id uuid, installation_id uuid,
  step_type text CHECK (step_type IN ('prepare','pause','database','copy','verify','publish','transfer','select','dns','forward','retire','cancel')),
  attempt_number deployment.number, started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  completed_at timestamptz, outcome text CHECK (outcome IN ('succeeded','failed','interrupted')),
  CHECK ((completed_at IS NULL)=(outcome IS NULL)),
  PRIMARY KEY (provider_id,move_id,installation_id,step_type,attempt_number),
  FOREIGN KEY (provider_id,move_id) REFERENCES handoff.moves,
  FOREIGN KEY (provider_id,installation_id) REFERENCES handoff.installations
);
CREATE TABLE handoff.generations (
  provider_id uuid, move_id uuid, generation_id uuid,
  purpose text CHECK (purpose IN ('selected','retained','prepared','requested','proposed','confirmed')),
  PRIMARY KEY (provider_id,move_id,generation_id,purpose),
  FOREIGN KEY (provider_id,move_id) REFERENCES handoff.moves,
  FOREIGN KEY (provider_id,generation_id) REFERENCES deployment.generations
);
CREATE INDEX move_generations ON handoff.generations(provider_id,generation_id);
CREATE TABLE handoff.profile_links (
  provider_id uuid, move_id uuid, generation_number deployment.number, generation_id uuid NOT NULL,
  PRIMARY KEY (provider_id,move_id,generation_number),
  FOREIGN KEY (provider_id,move_id) REFERENCES handoff.moves,
  FOREIGN KEY (provider_id,generation_id) REFERENCES deployment.generations
);
CREATE TABLE handoff.selections (
  provider_id uuid, move_id uuid, generation_number deployment.number NOT NULL,
  PRIMARY KEY (provider_id,move_id),
  FOREIGN KEY (provider_id,move_id,generation_number) REFERENCES handoff.profile_links
);
CREATE TABLE handoff.verifications (
  provider_id uuid, move_id uuid, installation_id uuid,
  copy_number deployment.number, subject identity.nonempty,
  expected_digest deployment.digest, observed_digest deployment.digest,
  verified_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  outcome text NOT NULL CHECK (outcome IN ('verified','different','unavailable')), diagnostic jsonb,
  PRIMARY KEY (provider_id,move_id,installation_id,copy_number,subject),
  FOREIGN KEY (provider_id,move_id) REFERENCES handoff.moves,
  FOREIGN KEY (provider_id,installation_id) REFERENCES handoff.installations
);
CREATE TABLE handoff.receipts (
  provider_id uuid, move_id uuid, ownership_epoch deployment.number NOT NULL,
  issued_at timestamptz NOT NULL DEFAULT clock_timestamp(), acknowledged_at timestamptz,
  PRIMARY KEY (provider_id,move_id), UNIQUE (provider_id,ownership_epoch),
  FOREIGN KEY (provider_id,move_id) REFERENCES handoff.moves
);

-- No shared record may reference a local table.
CREATE TABLE local.authority (
  provider_id uuid PRIMARY KEY, installation_id uuid NOT NULL, ownership_epoch deployment.number NOT NULL,
  mode text NOT NULL DEFAULT 'paused' CHECK (mode IN ('paused','active','buffering','receiving','retired')),
  move_id uuid,
  FOREIGN KEY (provider_id,installation_id) REFERENCES handoff.installations,
  FOREIGN KEY (provider_id,move_id) REFERENCES handoff.moves
);
CREATE TABLE local.worker_runs (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), installation_id uuid NOT NULL,
  attempt_id uuid NOT NULL, changes_provider boolean NOT NULL,
  started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  last_heartbeat timestamptz NOT NULL DEFAULT clock_timestamp(), stopped_at timestamptz,
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,attempt_id),
  FOREIGN KEY (provider_id,installation_id) REFERENCES handoff.installations,
  FOREIGN KEY (provider_id,attempt_id) REFERENCES deployment.attempts
);
CREATE UNIQUE INDEX one_writer ON local.worker_runs(provider_id)
  WHERE changes_provider AND stopped_at IS NULL;
CREATE TABLE local.forwarding_queue (
  provider_id uuid, delivery_id uuid DEFAULT gen_random_uuid(),
  move_id uuid NOT NULL, webhook_id uuid NOT NULL, external_delivery_id identity.nonempty NOT NULL,
  event_type text NOT NULL CHECK (event_type IN ('push','tag_push','other')),
  received_at timestamptz NOT NULL DEFAULT clock_timestamp(), acknowledged_at timestamptz,
  PRIMARY KEY (provider_id,delivery_id), UNIQUE (provider_id,webhook_id,external_delivery_id),
  FOREIGN KEY (provider_id,move_id) REFERENCES handoff.moves,
  FOREIGN KEY (provider_id,webhook_id) REFERENCES repository.webhooks
);
CREATE INDEX waiting_to_forward ON local.forwarding_queue(provider_id,move_id,received_at)
  WHERE acknowledged_at IS NULL;
CREATE TABLE local.forwarded_pushes (
  provider_id uuid, delivery_id uuid, ref identity.nonempty NOT NULL,
  before_commit repository.commit_hash, after_commit repository.commit_hash,
  PRIMARY KEY (provider_id,delivery_id),
  FOREIGN KEY (provider_id,delivery_id) REFERENCES local.forwarding_queue
);
CREATE TABLE local.transfer_credentials (
  provider_id uuid, move_id uuid, credential_version deployment.number, credential_hash deployment.digest NOT NULL,
  expires_at timestamptz NOT NULL, consumed_at timestamptz, revoked_at timestamptz,
  CHECK (num_nonnulls(consumed_at,revoked_at)<=1),
  PRIMARY KEY (provider_id,move_id,credential_version),
  FOREIGN KEY (provider_id,move_id) REFERENCES handoff.moves
);
CREATE UNIQUE INDEX usable_credential ON local.transfer_credentials(provider_id,move_id)
  WHERE consumed_at IS NULL AND revoked_at IS NULL;
-- The installation can reserve a destination before it knows the provider
-- UUID. These records are never in the provider's transfer archive.
CREATE TABLE local.schema_version (
  version integer PRIMARY KEY CHECK(version>0), installed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE local.webhook_queue_checkout (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
  installation_id text NOT NULL, checkout_path text NOT NULL
);
CREATE TABLE local.provider_queue_state (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
  state text NOT NULL CHECK(state IN ('open','buffering','closed','receiving'))
);
CREATE TABLE local.provider_handoff_destination (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton), handoff_id text NOT NULL, reviewed_commit text NOT NULL,
  restored boolean NOT NULL DEFAULT false, token_hash text, ownership_hash text,
  owned boolean NOT NULL DEFAULT false, renewal_generation bigint NOT NULL DEFAULT 0,
  retirement_source text, retirement_destination text, retired boolean NOT NULL DEFAULT false,
  retirement_retry_at timestamptz, retirement_error text NOT NULL DEFAULT '', receipt_received boolean NOT NULL DEFAULT false
);
CREATE TABLE local.provider_handoff_source (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
  handoff_id text NOT NULL, provider_url text NOT NULL, provider_branch text NOT NULL,
  source_node text NOT NULL, destination_node text NOT NULL CHECK(source_node<>destination_node),
  base_commit text NOT NULL, reviewed_commit text NOT NULL, deadline timestamptz NOT NULL,
  phase text NOT NULL CHECK(phase IN ('preparing','publishing','published','transferred','cancelled')),
  token_hash text, operator_detail text NOT NULL DEFAULT '', next_check_at timestamptz,
  ownership_proof text, staged boolean NOT NULL DEFAULT false, branch_tip text,
  renewal_generation bigint NOT NULL DEFAULT 0, trigger_event bigint, trigger_generation bigint,
  drain_completed boolean NOT NULL DEFAULT false, preparation_error text NOT NULL DEFAULT '',
  CHECK ((phase='cancelled')=(token_hash IS NULL))
);
CREATE TABLE local.provider_key_advice (
  provider_url text, branch text, public_key text NOT NULL, reason text NOT NULL, key_file text,
  PRIMARY KEY(provider_url,branch)
);
CREATE TABLE local.provider_ssh_success (connection text PRIMARY KEY, checked_at timestamptz NOT NULL);
CREATE TABLE local.provider_repository_check (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton), request bigint NOT NULL,
  success jsonb, failure jsonb, historical boolean NOT NULL DEFAULT false, retry_at timestamptz
);
CREATE TABLE local.oauth_states (
  state text PRIMARY KEY, git_host text NOT NULL, expires_at timestamptz NOT NULL, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE local.provider_worker (
  singleton boolean PRIMARY KEY CHECK(singleton), heartbeat timestamptz NOT NULL DEFAULT now(),
  status text NOT NULL DEFAULT '', revision text NOT NULL DEFAULT '', local_since timestamptz, wake timestamptz,
  recheck_at timestamptz, publisher text, checked_at timestamptz, check_requested boolean NOT NULL DEFAULT false
);

CREATE TABLE identity.initial_admin_claim (
  provider_id uuid REFERENCES repository.providers,
  singleton boolean DEFAULT true CHECK(singleton), claimed_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(provider_id,singleton)
);
CREATE TABLE repository.provider_git_account (
  provider_id uuid REFERENCES repository.providers,
  provider_url text, user_id integer NOT NULL REFERENCES identity.accounts(login_number),
  PRIMARY KEY(provider_id,provider_url)
);
CREATE TABLE repository.repository_approvals (
  provider_id uuid REFERENCES repository.providers,
  provider_url text, consumer text, git_host text, repo_path text, session_id text NOT NULL REFERENCES identity.sessions(session_key),
  selection text NOT NULL, revision text NOT NULL, mode text NOT NULL, retry_at timestamptz NOT NULL,
  consumer_repo text NOT NULL DEFAULT '', consumer_id bigint NOT NULL DEFAULT 0,
  PRIMARY KEY(provider_id,provider_url,consumer,git_host,repo_path,consumer_repo,consumer_id)
);
CREATE TABLE repository.repository_inputs (
  provider_id uuid REFERENCES repository.providers,
  provider_url text, source_key text, inputs jsonb NOT NULL,
  PRIMARY KEY(provider_id,provider_url,source_key)
);
CREATE TABLE repository.hook_registrations (
  provider_id uuid REFERENCES repository.providers,
  id integer GENERATED BY DEFAULT AS IDENTITY, project_id integer, provider_host text, provider_repo_id text,
  webhook_id text, webhook_url text, secret text NOT NULL, created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(), provider_url text, provider_webhook_user_id integer REFERENCES identity.accounts(login_number),
  update_target text, update_token_id integer, update_retry_at timestamptz, update_error text,
  possible_webhook_urls text[] NOT NULL DEFAULT '{}',
  PRIMARY KEY(provider_id,id), UNIQUE(provider_id,project_id), UNIQUE(provider_id,provider_host,provider_repo_id),
  FOREIGN KEY(provider_id,project_id) REFERENCES repository.projects(provider_id,registration_number),
  CHECK ((project_id IS NOT NULL AND provider_host IS NULL AND provider_repo_id IS NULL) OR
         (project_id IS NULL AND provider_host IS NOT NULL AND provider_repo_id IS NOT NULL))
);
CREATE UNIQUE INDEX webhooks_provider_url ON repository.hook_registrations(provider_id,provider_host,provider_url)
 WHERE provider_url IS NOT NULL;
CREATE TABLE deployment.webhook_events (
  provider_id uuid REFERENCES repository.providers,
  id bigint GENERATED BY DEFAULT AS IDENTITY, project_id integer NOT NULL, generation bigint NOT NULL DEFAULT 1,
  available_at timestamptz NOT NULL DEFAULT now(), waiting_for_host_key boolean NOT NULL DEFAULT false,
  ssh_hold_id uuid, FOREIGN KEY(provider_id,ssh_hold_id) REFERENCES deployment.holds, cancelled_destination text, move_review_generation bigint,
  waiting_for_cleanup boolean NOT NULL DEFAULT false, failure text, failure_details text,
  waiting_for_access boolean NOT NULL DEFAULT false, access_scope text,
  PRIMARY KEY(provider_id,id), UNIQUE(provider_id,project_id),
  FOREIGN KEY(provider_id,project_id) REFERENCES repository.projects(provider_id,registration_number)
);
CREATE INDEX webhook_events_available ON deployment.webhook_events(provider_id,available_at,id);
CREATE TABLE deployment.webhook_event_push (
  provider_id uuid, event_id bigint,
  ref text, before_commit text, after_commit text, generation bigint NOT NULL,
  PRIMARY KEY(provider_id,event_id,ref,before_commit,after_commit),
  FOREIGN KEY(provider_id,event_id) REFERENCES deployment.webhook_events ON DELETE CASCADE
);
CREATE TABLE deployment.provider_publication (
  provider_id uuid, singleton boolean CHECK(singleton),
  event_id bigint NOT NULL, generation bigint NOT NULL, provider_url text NOT NULL, provider_branch text NOT NULL,
  base_commit text NOT NULL, proposed_commit text NOT NULL, deploy_commit text,
  scope text NOT NULL CHECK(scope IN ('PublishOnly','WholeFleet','Servers','OneProfile')),
  profile_name deployment.name, expected_server deployment.name,
  CHECK((scope='OneProfile')=(profile_name IS NOT NULL) AND (scope='OneProfile')=(expected_server IS NOT NULL)),
  requested_generation deployment.store_path, allow_dropped_webhook_hosts boolean NOT NULL DEFAULT false,
  PRIMARY KEY(provider_id,singleton), UNIQUE(provider_id,event_id),
  FOREIGN KEY(provider_id,event_id) REFERENCES deployment.webhook_events ON DELETE CASCADE
);
CREATE TABLE deployment.provider_published_push (
  provider_id uuid REFERENCES repository.providers,
  repository_host text, repository_id text, ref text, before_commit text, after_commit text,
  PRIMARY KEY(provider_id,repository_host,repository_id,ref,before_commit,after_commit)
);
CREATE TABLE deployment.provider_branch_deployment (
  provider_id uuid REFERENCES repository.providers, singleton boolean CHECK(singleton),
  provider_url text NOT NULL, provider_branch text NOT NULL, seen_commit text NOT NULL, attempted_commit text,
  deployed_commit text, status text NOT NULL DEFAULT '', details text NOT NULL DEFAULT '', retry_at timestamptz,
  delivery_generation bigint NOT NULL DEFAULT 0, ssh_hold_id uuid, FOREIGN KEY(provider_id,ssh_hold_id) REFERENCES deployment.holds, waiting_for_cleanup boolean NOT NULL DEFAULT false, access_scope text,
  PRIMARY KEY(provider_id,singleton)
);
CREATE TABLE deployment.provider_project_deployment (
  provider_id uuid REFERENCES repository.providers, singleton boolean CHECK(singleton),
  event_id bigint NOT NULL, status text NOT NULL, details text NOT NULL DEFAULT '',generation bigint,
  PRIMARY KEY(provider_id,singleton)
);
CREATE TABLE deployment.provider_project_manual_notice (
  provider_id uuid, event_id bigint,generation bigint,project_id integer NOT NULL, details text NOT NULL,
  PRIMARY KEY(provider_id,event_id,generation),FOREIGN KEY(provider_id,project_id) REFERENCES repository.projects(provider_id,registration_number)
);
CREATE TABLE handoff.provider_cancelled_destination (
  provider_id uuid REFERENCES repository.providers, node deployment.name,
  PRIMARY KEY(provider_id,node)
);
CREATE TABLE handoff.provider_forwarded_delivery (
  provider_id uuid REFERENCES repository.providers, handoff_id text,delivery_id uuid,
  PRIMARY KEY(provider_id,handoff_id,delivery_id)
);

CREATE TABLE deployment.publication_servers (
  provider_id uuid, event_id bigint, position deployment.number, server_name deployment.name NOT NULL,
  PRIMARY KEY(provider_id,event_id,position), UNIQUE(provider_id,event_id,server_name),
  FOREIGN KEY(provider_id,event_id) REFERENCES deployment.provider_publication(provider_id,event_id) ON DELETE CASCADE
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
  result_sequence deployment.number NOT NULL,
  FOREIGN KEY (provider_id,operation_id,result_sequence) REFERENCES deployment.events(provider_id,operation_id,sequence_number),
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
ALTER TABLE deployment.attempts ADD COLUMN run_number bigint GENERATED ALWAYS AS IDENTITY;
ALTER TABLE deployment.attempts ADD UNIQUE(provider_id,run_number);
CREATE TABLE deployment.attempt_inputs (
  provider_id uuid, attempt_id uuid, revision_id uuid NOT NULL REFERENCES repository.revisions,
  queue_number bigint, delivery_number bigint,
  -- Retain the result on the exact attempt after retiring its queue row.
  delivery_result text CHECK(delivery_result IN ('deployed','shared','unchanged','manual','replaced')),
  notice text, covered_queue bigint, covered_generation bigint, covered_revision repository.commit_hash,
  CHECK(delivery_result IS NULL OR delivery_number IS NOT NULL),
  CHECK((delivery_result IS NOT DISTINCT FROM 'manual')=(notice IS NOT NULL)),
  CHECK((delivery_result IS NOT DISTINCT FROM 'shared')=(covered_queue IS NOT NULL)),
  CHECK((covered_queue IS NOT NULL)=(covered_generation IS NOT NULL)),
  CHECK((covered_queue IS NOT NULL)=(covered_revision IS NOT NULL)),
  PRIMARY KEY(provider_id,attempt_id),
  FOREIGN KEY(provider_id,attempt_id) REFERENCES deployment.attempts
);
-- Keep the order of the targets in each reviewed deployment. The operation
-- library replays the same events to reconcile an interrupted profile switch.
ALTER TABLE deployment.targets ADD COLUMN position integer;
ALTER TABLE deployment.targets ADD UNIQUE(provider_id,plan_id,position);
CREATE TABLE deployment.progress (
  provider_id uuid, event_id uuid, sequence bigint GENERATED ALWAYS AS IDENTITY,
  tag text NOT NULL CHECK(tag IN ('DeploymentPlanned','DeploymentStarted','SelectionNotMade','ProfileInspected',
    'ActivationStarted','Activated','VerificationFinished','ApplicationVerified','RestorePrepared','RestoreConfirmed',
    'MigrationAccepted','MigrationCompleted','TargetConfirmed','TargetFailed','StepCompleted','RetiredDnsRecord',
    'InspectionFailed','DnsCompleted')),
  PRIMARY KEY(provider_id,event_id), UNIQUE(provider_id,sequence),
  FOREIGN KEY(provider_id,event_id) REFERENCES deployment.events
);
CREATE TABLE deployment.step_results (
  provider_id uuid, event_id uuid, step identity.nonempty NOT NULL,
  PRIMARY KEY(provider_id,event_id), FOREIGN KEY(provider_id,event_id) REFERENCES deployment.progress
);
CREATE TABLE deployment.retired_records (
  provider_id uuid, event_id uuid, hostname identity.nonempty NOT NULL, destination identity.nonempty NOT NULL,
  PRIMARY KEY(provider_id,event_id), FOREIGN KEY(provider_id,event_id) REFERENCES deployment.progress
);
CREATE TABLE deployment.inspections (
  provider_id uuid, event_id uuid, observation_id uuid NOT NULL,
  PRIMARY KEY(provider_id,event_id), FOREIGN KEY(provider_id,event_id) REFERENCES deployment.progress,
  FOREIGN KEY(provider_id,observation_id) REFERENCES deployment.server_observations
);
CREATE TABLE deployment.snapshots (
  provider_id uuid, event_id uuid, position deployment.number, volume text NOT NULL, snapshot text NOT NULL,
  PRIMARY KEY(provider_id,event_id,position), FOREIGN KEY(provider_id,event_id) REFERENCES deployment.migration_events
);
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
ALTER TABLE repository.hook_registrations ADD COLUMN hook_id uuid;
ALTER TABLE repository.hook_registrations ADD FOREIGN KEY(provider_id,hook_id) REFERENCES repository.webhooks;
CREATE TABLE deployment.scheduled_checks (
  provider_id uuid, operation_id uuid, queue_number bigint, delivery_number bigint NOT NULL,
  initiating_consumer_id uuid,
  FOREIGN KEY(provider_id,initiating_consumer_id) REFERENCES repository.consumers,
  PRIMARY KEY(provider_id,operation_id), FOREIGN KEY(provider_id,operation_id) REFERENCES deployment.operations
);
CREATE INDEX queued_checks ON deployment.scheduled_checks(provider_id,queue_number,delivery_number);
-- Use the same delivery identifier when the old installation forwards a
-- notification. Keep a local sequence solely for draining a bounded batch.
ALTER TABLE local.forwarding_queue ADD COLUMN arrival bigint GENERATED ALWAYS AS IDENTITY, ADD UNIQUE(provider_id,arrival);
ALTER TABLE local.forwarding_queue ADD COLUMN project_number integer;
