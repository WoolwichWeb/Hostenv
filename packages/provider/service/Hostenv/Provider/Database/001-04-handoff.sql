CREATE TABLE handoff.moves (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), deployment_id uuid NOT NULL,
  source_installation_id uuid NOT NULL, destination_installation_id uuid NOT NULL,
  generation_id uuid NOT NULL, base_revision_id uuid NOT NULL REFERENCES repository.revisions,
  reviewed_revision_id uuid NOT NULL REFERENCES repository.revisions,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(), deadline timestamptz NOT NULL,
  closed_at timestamptz,
  CHECK (source_installation_id<>destination_installation_id),
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,deployment_id),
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
