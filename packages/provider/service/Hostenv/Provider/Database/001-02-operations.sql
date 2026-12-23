CREATE TABLE deployment.change_counters (
  provider_id uuid PRIMARY KEY REFERENCES repository.providers,
  last_number deployment.number NOT NULL
);
CREATE TABLE deployment.changes (
  provider_id uuid REFERENCES repository.providers, change_number deployment.number,
  changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  kind identity.nonempty NOT NULL, public_id identity.nonempty NOT NULL,
  action text NOT NULL CHECK (action IN ('added','changed','removed')),
  PRIMARY KEY (provider_id,change_number)
);
-- A transaction keeps the row lock until commit. Sequence values or times
-- allocated outside this lock could be observed in the opposite order.
CREATE FUNCTION deployment.changed(p uuid, item text, ref text, verb text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  INSERT INTO deployment.change_counters VALUES(p,1)
    ON CONFLICT (provider_id) DO UPDATE SET last_number=deployment.change_counters.last_number+1
    RETURNING last_number INTO n;
  INSERT INTO deployment.changes(provider_id,change_number,kind,public_id,action)
    VALUES (p,n,item,ref,verb);
  PERFORM pg_notify('hostenv_operations',p::text);
  RETURN n;
END $$;
CREATE TABLE deployment.operations (
  provider_id uuid REFERENCES repository.providers, id uuid DEFAULT gen_random_uuid(),
  kind text NOT NULL CHECK (kind IN ('deploy','preview','prepare','publish','update','restore','check','admin')),
  accepted_at timestamptz NOT NULL DEFAULT clock_timestamp(), accepted_number deployment.number NOT NULL,
  priority integer NOT NULL DEFAULT 0, eligible_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz, outcome text CHECK (outcome IN ('succeeded','failed','cancelled','superseded')),
  CHECK ((completed_at IS NULL)=(outcome IS NULL)),
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,accepted_number)
);
CREATE INDEX ready_order ON deployment.operations(provider_id,priority DESC,eligible_at,accepted_at,id) WHERE outcome IS NULL;
CREATE INDEX next_retry ON deployment.operations(provider_id,eligible_at) WHERE outcome IS NULL;
CREATE FUNCTION deployment.order_operation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP='INSERT' THEN
    NEW.accepted_number:=deployment.changed(NEW.provider_id,'operation',NEW.id::text,'added');
  ELSE
    IF OLD.outcome IS NOT NULL OR (OLD.provider_id,OLD.id,OLD.kind,OLD.accepted_at,OLD.accepted_number)
        IS DISTINCT FROM (NEW.provider_id,NEW.id,NEW.kind,NEW.accepted_at,NEW.accepted_number) THEN
      RAISE EXCEPTION 'A completed operation or its accepted inputs cannot change' USING ERRCODE='23514';
    END IF;
    PERFORM deployment.changed(NEW.provider_id,'operation',NEW.id::text,'changed');
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER order_operation BEFORE INSERT OR UPDATE ON deployment.operations
  FOR EACH ROW EXECUTE FUNCTION deployment.order_operation();
CREATE TABLE deployment.client_requests (
  provider_id uuid, operation_id uuid,
  public_request_id identity.nonempty NOT NULL, user_id uuid NOT NULL,
  submitted_revision_id uuid REFERENCES repository.revisions,
  submitted_at timestamptz NOT NULL DEFAULT clock_timestamp(), request_digest deployment.digest NOT NULL,
  PRIMARY KEY (provider_id,operation_id), UNIQUE (provider_id,public_request_id),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,user_id) REFERENCES identity.provider_memberships
);
CREATE TABLE deployment.delivery_operations (
  provider_id uuid, delivery_id uuid, subscription_id uuid, operation_id uuid,
  PRIMARY KEY (provider_id,delivery_id,subscription_id,operation_id),
  FOREIGN KEY (provider_id,delivery_id) REFERENCES repository.deliveries,
  FOREIGN KEY (provider_id,subscription_id) REFERENCES repository.subscriptions,
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations
);
CREATE INDEX operation_deliveries ON deployment.delivery_operations(provider_id,operation_id);
CREATE TABLE deployment.delivery_decisions (
  provider_id uuid, delivery_id uuid, subscription_id uuid,
  reason identity.nonempty NOT NULL, decided_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider_id,delivery_id,subscription_id),
  FOREIGN KEY (provider_id,delivery_id) REFERENCES repository.deliveries,
  FOREIGN KEY (provider_id,subscription_id) REFERENCES repository.subscriptions
);
CREATE TABLE deployment.operation_dependencies (
  provider_id uuid, operation_id uuid, prerequisite_id uuid,
  PRIMARY KEY (provider_id,operation_id,prerequisite_id),
  CHECK (operation_id<>prerequisite_id),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,prerequisite_id) REFERENCES deployment.operations
);
CREATE INDEX dependants ON deployment.operation_dependencies(provider_id,prerequisite_id);
CREATE FUNCTION deployment.check_dependency() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  PERFORM FROM repository.providers WHERE id=NEW.provider_id FOR NO KEY UPDATE;
  IF EXISTS (WITH RECURSIVE ancestors(id) AS (
    SELECT NEW.prerequisite_id UNION
    SELECT d.prerequisite_id FROM deployment.operation_dependencies d
    JOIN ancestors a ON a.id=d.operation_id WHERE d.provider_id=NEW.provider_id)
    SELECT FROM ancestors WHERE id=NEW.operation_id) THEN
    RAISE EXCEPTION 'This prerequisite would create a dependency cycle' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER dependency BEFORE INSERT ON deployment.operation_dependencies
  FOR EACH ROW EXECUTE FUNCTION deployment.check_dependency();
CREATE TABLE deployment.supersessions (
  provider_id uuid, operation_id uuid, replacement_id uuid NOT NULL, user_id uuid NOT NULL,
  decided_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider_id,operation_id), CHECK (operation_id<>replacement_id),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,replacement_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,user_id) REFERENCES identity.provider_memberships
);
CREATE TABLE deployment.project_updates (
  provider_id uuid, operation_id uuid, project_id uuid,
  requested_revision_id uuid REFERENCES repository.revisions,
  PRIMARY KEY (provider_id,operation_id,project_id),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,project_id) REFERENCES repository.projects
);
CREATE TABLE deployment.generations (
  provider_id uuid REFERENCES repository.providers, id uuid DEFAULT gen_random_uuid(),
  store_path deployment.store_path NOT NULL, entry_point identity.nonempty NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,store_path)
);
CREATE TABLE deployment.generation_revisions (
  provider_id uuid, generation_id uuid, input_name identity.nonempty,
  revision_id uuid NOT NULL REFERENCES repository.revisions,
  PRIMARY KEY (provider_id,generation_id,input_name),
  FOREIGN KEY (provider_id,generation_id) REFERENCES deployment.generations
);
CREATE TABLE deployment.preparations (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), operation_id uuid NOT NULL,
  generation_id uuid NOT NULL, branch identity.nonempty NOT NULL,
  starting_generation_id uuid, starting_revision_id uuid REFERENCES repository.revisions,
  checkout_status text NOT NULL, public_name identity.nonempty NOT NULL, UNIQUE(provider_id,public_name), UNIQUE(provider_id,operation_id),
  prepared_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  consumed_at timestamptz, withdrawn_at timestamptz, expires_at timestamptz,
  CHECK (num_nonnulls(consumed_at,withdrawn_at)<=1 AND (consumed_at IS NULL OR consumed_at<expires_at OR expires_at IS NULL)),
  PRIMARY KEY (provider_id,id),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,generation_id) REFERENCES deployment.generations,
  FOREIGN KEY (provider_id,starting_generation_id) REFERENCES deployment.generations
);
CREATE INDEX prepared_generations ON deployment.preparations(provider_id,generation_id);
CREATE TABLE deployment.preparation_files (
  provider_id uuid, preparation_id uuid, path identity.nonempty,
  originally_present boolean NOT NULL, original_hash bytea CHECK (octet_length(original_hash) IN (20,32)),
  input_position integer, publication_position integer,
  CHECK (input_position IS NOT NULL OR publication_position IS NOT NULL),
  CHECK (input_position IS NOT NULL OR NOT originally_present),
  UNIQUE (provider_id,preparation_id,input_position), UNIQUE (provider_id,preparation_id,publication_position),
  CHECK (originally_present=(original_hash IS NOT NULL)),
  PRIMARY KEY (provider_id,preparation_id,path),
  FOREIGN KEY (provider_id,preparation_id) REFERENCES deployment.preparations
);
CREATE TABLE deployment.accepted_preparations (
  provider_id uuid, operation_id uuid, preparation_id uuid NOT NULL,
  PRIMARY KEY (provider_id,operation_id), UNIQUE (provider_id,preparation_id),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,preparation_id) REFERENCES deployment.preparations
);
CREATE TABLE deployment.publications (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), operation_id uuid NOT NULL, generation_id uuid NOT NULL,
  base_revision_id uuid REFERENCES repository.revisions,
  proposed_revision_id uuid NOT NULL REFERENCES repository.revisions,
  started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  confirmed_revision_id uuid REFERENCES repository.revisions, confirmed_at timestamptz,
  CHECK ((confirmed_revision_id IS NULL)=(confirmed_at IS NULL) AND confirmed_revision_id=proposed_revision_id),
  PRIMARY KEY (provider_id,id),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations,
  FOREIGN KEY (provider_id,generation_id) REFERENCES deployment.generations
);
CREATE INDEX publication_operation ON deployment.publications(provider_id,operation_id);
CREATE TABLE deployment.selections (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), publication_id uuid NOT NULL,
  generation_number deployment.number NOT NULL, selected_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider_id,id),
  FOREIGN KEY (provider_id,publication_id) REFERENCES deployment.publications
);
CREATE TABLE deployment.deployments (
  provider_id uuid, operation_id uuid,
  generation_policy text NOT NULL CHECK (generation_policy IN ('exact','at_revision','compatible')),
  reviewed_revision_id uuid REFERENCES repository.revisions,
  scope text NOT NULL CHECK (scope IN ('fleet','servers','profile','project')),
  build_policy text NOT NULL DEFAULT 'default' CHECK (build_policy IN ('default','local','remote')),
  verification_policy text NOT NULL DEFAULT 'required' CHECK (verification_policy IN ('required','stricter','skip')),
  migration_failure_policy text NOT NULL DEFAULT 'stop' CHECK (migration_failure_policy IN ('stop','continue')),
  CHECK ((generation_policy='at_revision')=(reviewed_revision_id IS NOT NULL)),
  PRIMARY KEY (provider_id,operation_id),
  FOREIGN KEY (provider_id,operation_id) REFERENCES deployment.operations
);
CREATE TABLE deployment.pinned_generations (
  provider_id uuid, deployment_id uuid, generation_id uuid NOT NULL,
  PRIMARY KEY (provider_id,deployment_id),
  FOREIGN KEY (provider_id,deployment_id) REFERENCES deployment.deployments,
  FOREIGN KEY (provider_id,generation_id) REFERENCES deployment.generations
);
CREATE INDEX retained_generations ON deployment.pinned_generations(provider_id,generation_id);
CREATE TABLE deployment.requested_servers (
  provider_id uuid, deployment_id uuid, server_name deployment.name,
  PRIMARY KEY (provider_id,deployment_id,server_name),
  FOREIGN KEY (provider_id,deployment_id) REFERENCES deployment.deployments
);
CREATE TABLE deployment.requested_profiles (
  provider_id uuid, deployment_id uuid, profile_name deployment.name NOT NULL,
  expected_server_name deployment.name,
  PRIMARY KEY (provider_id,deployment_id),
  FOREIGN KEY (provider_id,deployment_id) REFERENCES deployment.deployments
);
CREATE TABLE deployment.migration_overrides (
  provider_id uuid, deployment_id uuid, environment_name deployment.name,
  action text NOT NULL CHECK (action IN ('restore','skip','replace')),
  source_server_name deployment.name,
  PRIMARY KEY (provider_id,deployment_id,environment_name),
  FOREIGN KEY (provider_id,deployment_id) REFERENCES deployment.deployments
);
CREATE TABLE deployment.plans (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), deployment_id uuid NOT NULL,
  generation_id uuid NOT NULL, provider_revision_id uuid NOT NULL REFERENCES repository.revisions,
  plan_number deployment.number NOT NULL, evaluated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  supersedes_plan_id uuid, reason identity.nonempty NOT NULL,
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,deployment_id,plan_number),
  FOREIGN KEY (provider_id,deployment_id) REFERENCES deployment.deployments,
  FOREIGN KEY (provider_id,generation_id) REFERENCES deployment.generations,
  FOREIGN KEY (provider_id,supersedes_plan_id) REFERENCES deployment.plans
);
CREATE INDEX planned_generations ON deployment.plans(provider_id,generation_id);
CREATE TABLE deployment.targets (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), plan_id uuid NOT NULL,
  server_name deployment.name NOT NULL, profile_name deployment.name NOT NULL,
  action text NOT NULL CHECK (action IN ('install','retire','verify')),
  expected_store_path deployment.store_path,
  CHECK (action<>'install' OR expected_store_path IS NOT NULL),
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,plan_id,server_name,profile_name),
  FOREIGN KEY (provider_id,plan_id) REFERENCES deployment.plans
);
CREATE INDEX target_profiles ON deployment.targets(provider_id,server_name,profile_name);
CREATE TABLE deployment.requirements (
  provider_id uuid, id uuid DEFAULT gen_random_uuid(), target_id uuid NOT NULL,
  requirement_number deployment.number NOT NULL,
  requirement_type text NOT NULL CHECK (requirement_type IN ('activation','system','check','dns','migration','backup','restore','retirement','selection','verification')),
  subject identity.nonempty NOT NULL,
  PRIMARY KEY (provider_id,id), UNIQUE (provider_id,target_id,requirement_number),
  UNIQUE (provider_id,target_id,requirement_type,subject),
  FOREIGN KEY (provider_id,target_id) REFERENCES deployment.targets
);
