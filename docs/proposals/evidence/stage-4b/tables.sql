-- Only the empty, disposable copy of the Stage 4a schema in run.sh.
-- Assemble the proposed tables before loading any test data.
\if :{?pilot}
\else
\echo Use the Stage 4b evidence runner to prepare an isolated database.
\quit
\endif
SET client_min_messages='warning';
SELECT format('DROP FUNCTION IF EXISTS %s CASCADE',p.oid::regprocedure)
FROM pg_proc p WHERE pronamespace::regnamespace::text IN ('public','deployment','identity','local','handoff','repository') AND NOT EXISTS(SELECT FROM pg_depend WHERE classid='pg_proc'::regclass AND objid=p.oid AND deptype='e') \gexec
SELECT format('DROP VIEW IF EXISTS %I.%I CASCADE',schemaname,viewname) FROM pg_views WHERE schemaname='public' \gexec
SET search_path=deployment,public;
DROP TABLE changes,accepted_preparations,request_sources,plan_inputs,repository.project_consumers CASCADE;
ALTER TABLE repository.consumers ADD COLUMN project_id uuid,
 ADD CHECK ((kind='project')=(project_id IS NOT NULL)),
 ADD FOREIGN KEY(provider_id,project_id) REFERENCES repository.projects(provider_id,id),
 ADD UNIQUE (provider_id,project_id);
ALTER TABLE identity.accounts ADD UNIQUE (user_id,id);
ALTER TABLE client_requests ADD COLUMN source_id uuid NOT NULL, ADD COLUMN account_id uuid NOT NULL,
 ADD COLUMN requested_generation_name identity.nonempty,
 ADD FOREIGN KEY (provider_id,source_id) REFERENCES repository.sources(provider_id,id),
 ADD FOREIGN KEY (user_id,account_id) REFERENCES identity.accounts(user_id,id),
 ALTER COLUMN submitted_revision_id SET NOT NULL;
ALTER TABLE deployments ADD COLUMN initiating_consumer_id uuid,
 ADD FOREIGN KEY (provider_id,initiating_consumer_id) REFERENCES repository.consumers(provider_id,id);
ALTER TABLE request_results ADD COLUMN result_sequence deployment.number NOT NULL, ADD FOREIGN KEY(provider_id,operation_id,result_sequence) REFERENCES events(provider_id,operation_id,sequence_number);
ALTER TABLE plans ADD COLUMN base_revision_id uuid REFERENCES repository.revisions;
ALTER TABLE pinned_generations ADD UNIQUE(provider_id,deployment_id,generation_id);
ALTER TABLE project_update_results DROP COLUMN attempt_id CASCADE, ADD COLUMN operation_id uuid, ADD COLUMN attempt_number deployment.number;
ALTER TABLE preparations ADD COLUMN accepting_operation_id uuid,
 ADD CHECK ((accepting_operation_id IS NULL) = (consumed_at IS NULL)),
 ADD UNIQUE (provider_id, accepting_operation_id),
 ADD FOREIGN KEY (provider_id, accepting_operation_id, generation_id)
 REFERENCES pinned_generations (provider_id, deployment_id, generation_id);
ALTER TABLE project_update_results ADD PRIMARY KEY (provider_id,operation_id,attempt_number,project_id),
 ADD FOREIGN KEY (provider_id,operation_id,attempt_number) REFERENCES attempts(provider_id,operation_id,attempt_number),
 ADD FOREIGN KEY (provider_id,operation_id,project_id) REFERENCES project_updates(provider_id,operation_id,project_id);
ALTER TABLE plans ADD UNIQUE (provider_id,deployment_id,id);
DROP TABLE attempt_plans CASCADE;
CREATE TABLE attempt_plans (
 provider_id uuid, operation_id uuid, attempt_number deployment.number, plan_id uuid NOT NULL,
 PRIMARY KEY (provider_id,operation_id,attempt_number),
 UNIQUE (provider_id,operation_id,attempt_number,plan_id),
 FOREIGN KEY (provider_id,operation_id,attempt_number) REFERENCES attempts(provider_id,operation_id,attempt_number),
 FOREIGN KEY (provider_id,operation_id,plan_id) REFERENCES plans(provider_id,deployment_id,id)
);
ALTER TABLE holds DROP COLUMN resolution_event_id,
 ADD COLUMN resolution_sequence deployment.number,
 ADD CHECK ((released_at IS NULL)=(resolution_sequence IS NULL)),
 ADD FOREIGN KEY (provider_id,operation_id,resolution_sequence) REFERENCES events(provider_id,operation_id,sequence_number),
 ADD UNIQUE(provider_id,id,operation_id);
ALTER TABLE targets ADD UNIQUE(provider_id,plan_id,id);
ALTER TABLE hold_targets ADD COLUMN operation_id uuid NOT NULL, ADD COLUMN plan_id uuid NOT NULL,
 ADD FOREIGN KEY (provider_id,hold_id,operation_id) REFERENCES holds(provider_id,id,operation_id),
 ADD FOREIGN KEY (provider_id,operation_id,plan_id) REFERENCES plans(provider_id,deployment_id,id),
 ADD FOREIGN KEY (provider_id,plan_id,target_id) REFERENCES targets(provider_id,plan_id,id);

ALTER TABLE events ADD UNIQUE (provider_id,id,operation_id,attempt_number);
ALTER TABLE target_events ADD COLUMN operation_id uuid NOT NULL, ADD COLUMN attempt_number deployment.number NOT NULL,
 ADD COLUMN plan_id uuid NOT NULL,
 ADD FOREIGN KEY (provider_id,event_id,operation_id,attempt_number) REFERENCES events(provider_id,id,operation_id,attempt_number),
 ADD FOREIGN KEY (provider_id,operation_id,attempt_number,plan_id) REFERENCES attempt_plans(provider_id,operation_id,attempt_number,plan_id),
 ADD FOREIGN KEY (provider_id,plan_id,target_id) REFERENCES targets(provider_id,plan_id,id);
RESET search_path;
INSERT INTO local.schema_version(version) VALUES(2);
