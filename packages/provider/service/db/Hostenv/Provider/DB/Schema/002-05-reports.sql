CREATE VIEW deployment.pending_operations AS
 SELECT * FROM deployment.operations WHERE outcome IS NULL;

CREATE VIEW deployment.current_publisher AS
 SELECT s.provider_id,b.publisher,b.outcome,b.branch_revision_id
 FROM repository.sources s JOIN repository.consumers c ON (c.provider_id,c.id)=(s.provider_id,s.consumer_id)
 LEFT JOIN LATERAL (
   SELECT publisher,outcome,branch_revision_id FROM deployment.repository_observations o
   WHERE (o.provider_id,o.source_id)=(s.provider_id,s.id) ORDER BY o.observed_at DESC,o.id DESC LIMIT 1
 ) b ON true WHERE c.kind='provider' AND s.valid_until IS NULL
 AND EXISTS(SELECT FROM local.provider_worker WHERE singleton AND NOT check_requested);
CREATE VIEW deployment.deployment_history AS
 SELECT d.provider_id,d.operation_id,r.public_request_id,d.generation_policy,d.scope,o.outcome,
   a.id AS attempt_id,a.attempt_number,a.outcome AS attempt_outcome,pl.id AS plan_id,pl.plan_number,
   g.store_path,t.id AS target_id,t.server_name,t.profile_name,c.id AS confirmation_id,c.change_number,
   a.started_at,a.finished_at,o.accepted_number
 FROM deployment.deployments d JOIN deployment.operations o ON (o.provider_id,o.id)=(d.provider_id,d.operation_id)
 LEFT JOIN deployment.client_requests r ON (r.provider_id,r.operation_id)=(d.provider_id,d.operation_id)
 LEFT JOIN deployment.attempts a ON (a.provider_id,a.operation_id)=(d.provider_id,d.operation_id)
 LEFT JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.operation_id,ap.attempt_number)=(a.provider_id,a.operation_id,a.attempt_number)
 LEFT JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(ap.provider_id,ap.plan_id)
 LEFT JOIN deployment.targets t ON (t.provider_id,t.plan_id)=(pl.provider_id,pl.id)
 LEFT JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
 -- A retry may finish a target in the same plan. Only the attempt
 -- that recorded the confirmation owns that result.
 LEFT JOIN (deployment.confirmations c JOIN deployment.events ce
   ON (ce.provider_id,ce.id)=(c.provider_id,c.event_id))
   ON (c.provider_id,c.target_id,ce.operation_id,ce.attempt_number)=(t.provider_id,t.id,a.operation_id,a.attempt_number);
CREATE VIEW deployment.confirmed_profiles AS
 SELECT DISTINCT ON (t.provider_id,t.server_name,t.profile_name)
   t.provider_id,t.server_name,t.profile_name,t.id AS target_id,c.id AS confirmation_id,c.confirmed_at,c.change_number,
   pl.deployment_id,pl.generation_id,g.store_path,t.expected_store_path,t.action
 FROM deployment.targets t JOIN deployment.confirmations c ON (c.provider_id,c.target_id)=(t.provider_id,t.id)
 JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(t.provider_id,t.plan_id)
 JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
 ORDER BY t.provider_id,t.server_name,t.profile_name,c.change_number DESC;
CREATE VIEW deployment.server_status AS
 WITH latest AS (
   SELECT DISTINCT ON (t.provider_id,t.server_name,t.profile_name)
     t.provider_id,t.server_name,t.profile_name,t.id AS target_id,g.store_path AS configured_generation,
     a.outcome AS latest_outcome,a.id AS attempt_id
   FROM deployment.targets t JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(t.provider_id,t.plan_id)
   JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
   JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.plan_id)=(pl.provider_id,pl.id)
   JOIN deployment.attempts a ON (a.provider_id,a.operation_id,a.attempt_number)=(ap.provider_id,ap.operation_id,ap.attempt_number)
   ORDER BY t.provider_id,t.server_name,t.profile_name,a.started_at DESC,a.attempt_number DESC,a.id DESC
 )
 SELECT l.*, c.store_path AS confirmed_generation,c.confirmed_at,
   CASE WHEN c.target_id IS DISTINCT FROM l.target_id THEN coalesce(last_failure.explanation,pending_dns.explanation) END AS failure,
   obs.observed_at,obs.outcome AS server_outcome,
   CASE WHEN obs.outcome='reachable' THEN coalesce(prof.outcome,'unknown') ELSE 'unknown' END AS profile_outcome,
   prof.installed_path,prof.running_path,obs.running_system_path,
   CASE WHEN c.target_id IS DISTINCT FROM l.target_id THEN coalesce(last_failure.failure_type,pending_dns.failure_type) END AS failure_type
 FROM latest l LEFT JOIN deployment.confirmed_profiles c USING(provider_id,server_name,profile_name)
 LEFT JOIN LATERAL (
    SELECT f.explanation,f.failure_type FROM deployment.target_events te JOIN deployment.failures f USING(provider_id,event_id)
    JOIN deployment.events e ON (e.provider_id,e.id)=(te.provider_id,te.event_id)
    WHERE (te.provider_id,te.target_id)=(l.provider_id,l.target_id) ORDER BY e.sequence_number DESC LIMIT 1
 ) last_failure ON true
 -- A separate application check cannot resolve a DNS failure from the
 -- server deployment. Show it while the same generation still needs DNS.
 LEFT JOIN LATERAL (
    SELECT f.explanation,f.failure_type FROM deployment.targets t
    JOIN deployment.plans pl ON (pl.provider_id,pl.id)=(t.provider_id,t.plan_id)
    JOIN deployment.generations g ON (g.provider_id,g.id)=(pl.provider_id,pl.generation_id)
    JOIN deployment.pending_operations o ON (o.provider_id,o.id)=(pl.provider_id,pl.deployment_id)
    JOIN deployment.requirements r ON (r.provider_id,r.target_id)=(t.provider_id,t.id)
    JOIN deployment.target_events te ON (te.provider_id,te.target_id,te.requirement_number)=(r.provider_id,r.target_id,r.requirement_number)
    JOIN deployment.failures f ON (f.provider_id,f.event_id)=(te.provider_id,te.event_id)
    JOIN deployment.events e ON (e.provider_id,e.id)=(te.provider_id,te.event_id)
    WHERE (t.provider_id,t.server_name,t.profile_name,g.store_path)=(l.provider_id,l.server_name,l.profile_name,l.configured_generation)
      AND r.requirement_type='dns' AND NOT EXISTS (SELECT FROM deployment.requirement_evidence re
        WHERE (re.provider_id,re.requirement_id)=(r.provider_id,r.id))
    ORDER BY o.accepted_number DESC,e.sequence_number DESC LIMIT 1
 ) pending_dns ON last_failure.explanation IS NULL AND c.target_id IS DISTINCT FROM l.target_id
 LEFT JOIN LATERAL (
    SELECT * FROM deployment.server_observations so WHERE (so.provider_id,so.server_name)=(l.provider_id,l.server_name)
      AND (so.outcome<>'reachable' OR EXISTS (SELECT FROM deployment.profile_observations po
        WHERE (po.provider_id,po.observation_id,po.profile_name)=(l.provider_id,so.id,l.profile_name)))
    ORDER BY so.observed_at DESC,so.id DESC LIMIT 1
 ) obs ON true
 LEFT JOIN deployment.profile_observations prof ON (prof.provider_id,prof.observation_id,prof.profile_name)=(l.provider_id,obs.id,l.profile_name);
CREATE VIEW deployment.pending_approvals AS
 SELECT h.provider_id,h.operation_id,h.id AS hold_id,h.reason,r.id AS review_id,
        r.subject_digest,r.requested_at,k.fingerprint,e.server_name,e.hostname,e.port
 FROM deployment.holds h JOIN deployment.reviews r ON (r.provider_id,r.hold_id)=(h.provider_id,h.id)
 LEFT JOIN deployment.ssh_reviews sr ON (sr.provider_id,sr.review_id)=(r.provider_id,r.id)
 LEFT JOIN deployment.ssh_host_keys k ON (k.provider_id,k.id)=(sr.provider_id,sr.host_key_id)
 LEFT JOIN deployment.ssh_endpoints e ON (e.provider_id,e.id)=(k.provider_id,k.endpoint_id)
 WHERE h.released_at IS NULL AND sr.superseded_at IS NULL AND NOT EXISTS (SELECT FROM deployment.review_decisions d
    WHERE (d.provider_id,d.review_id)=(r.provider_id,r.id));
CREATE VIEW deployment.unchecked AS
 SELECT s.provider_id,s.operation_id,s.queue_number,s.delivery_number,d.delivery_id,d.subscription_id,r.commit_hash AS pushed_revision
 FROM deployment.scheduled_checks s JOIN deployment.operations o ON (o.provider_id,o.id)=(s.provider_id,s.operation_id)
 JOIN deployment.delivery_operations d ON (d.provider_id,d.operation_id)=(s.provider_id,s.operation_id)
 LEFT JOIN repository.pushes push ON (push.provider_id,push.delivery_id)=(s.provider_id,d.delivery_id)
 LEFT JOIN repository.revisions r ON r.id=push.after_revision_id
 WHERE o.kind='check' AND o.outcome IS NULL;
-- Coalesce adjacent checks, but finish each deployment (including a
-- retry or a service check) before starting the next queue generation.
CREATE VIEW deployment.next_deliveries AS
 WITH pending AS (
   SELECT s.*,o.kind,min(s.delivery_number) FILTER (WHERE o.kind='deploy' OR s.delivery_number=0)
     OVER (PARTITION BY s.provider_id,s.queue_number) AS first_deployment
   FROM deployment.scheduled_checks s JOIN deployment.operations o
     ON (o.provider_id,o.id)=(s.provider_id,s.operation_id)
   WHERE o.outcome IS NULL AND NOT (o.kind='check' AND EXISTS
      (SELECT FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(o.provider_id,o.id)
         AND h.reason='review' AND h.released_at IS NULL))
 )
 SELECT DISTINCT ON (provider_id,queue_number) provider_id,operation_id,queue_number,delivery_number
 FROM pending WHERE first_deployment IS NULL OR delivery_number<=first_deployment
 ORDER BY provider_id,queue_number,kind='deploy',delivery_number DESC;
CREATE VIEW deployment.delivery_work AS
 SELECT q.provider_id,d.operation_id,q.queue_number,q.delivery_number,r.commit_hash AS pushed_revision
 FROM deployment.scheduled_checks q JOIN deployment.delivery_operations original
   ON (original.provider_id,original.operation_id)=(q.provider_id,q.operation_id)
 JOIN deployment.delivery_operations d
   ON (d.provider_id,d.delivery_id,d.subscription_id)=(q.provider_id,original.delivery_id,original.subscription_id)
 LEFT JOIN repository.pushes push ON (push.provider_id,push.delivery_id)=(d.provider_id,d.delivery_id)
 LEFT JOIN repository.revisions r ON r.id=push.after_revision_id;
CREATE VIEW deployment.delivery_blocks AS
 SELECT w.provider_id,w.operation_id,b.reason FROM deployment.scheduled_checks w
 JOIN deployment.webhook_events e ON (e.provider_id,e.id)=(w.provider_id,w.queue_number)
 CROSS JOIN LATERAL (VALUES
   ('ssh',e.waiting_for_host_key), ('cleanup',e.waiting_for_cleanup),
   ('review',e.move_review_generation=e.generation), ('repository',e.waiting_for_access),
   ('retry',e.available_at>now())) AS b(reason,blocked) WHERE b.blocked
 UNION ALL
 SELECT w.provider_id,w.operation_id,b.reason FROM deployment.scheduled_checks w
 JOIN deployment.provider_branch_deployment f ON f.provider_id=w.provider_id AND w.queue_number IS NULL
 CROSS JOIN LATERAL (VALUES
   ('ssh',f.ssh_hold_id IS NOT NULL), ('cleanup',f.waiting_for_cleanup),
   ('retry',f.retry_at>now())) AS b(reason,blocked) WHERE b.blocked;
CREATE VIEW deployment.blocked_operations AS
 SELECT o.provider_id,o.id AS operation_id,b.reason,b.related_id
 FROM deployment.pending_operations o CROSS JOIN LATERAL (
   SELECT h.reason,h.id FROM deployment.holds h WHERE (h.provider_id,h.operation_id)=(o.provider_id,o.id) AND h.released_at IS NULL
   UNION ALL SELECT 'cleanup',h.id FROM deployment.holds h WHERE h.provider_id=o.provider_id
     AND h.reason='cleanup' AND h.released_at IS NULL AND h.operation_id<>o.id
   UNION ALL SELECT b.reason,NULL::uuid FROM deployment.delivery_blocks b
     WHERE (b.provider_id,b.operation_id)=(o.provider_id,o.id)
   UNION ALL SELECT 'active',a.id FROM deployment.attempts a
     WHERE (a.provider_id,a.operation_id)=(o.provider_id,o.id) AND a.finished_at IS NULL
   UNION ALL SELECT 'dependency',d.prerequisite_id FROM deployment.operation_dependencies d
     JOIN deployment.operations p ON (p.provider_id,p.id)=(d.provider_id,d.prerequisite_id)
     WHERE (d.provider_id,d.operation_id)=(o.provider_id,o.id) AND p.outcome IS DISTINCT FROM 'succeeded'
   UNION ALL SELECT 'retry',NULL::uuid WHERE o.eligible_at>now()
   UNION ALL SELECT 'ownership',NULL::uuid WHERE NOT EXISTS (
     SELECT FROM local.authority a WHERE a.provider_id=o.provider_id AND a.mode='active')
   UNION ALL SELECT 'publisher',NULL::uuid WHERE o.kind NOT IN ('check','preview','admin') AND NOT EXISTS (
     SELECT FROM deployment.current_publisher p WHERE p.provider_id=o.provider_id AND p.publisher='service')
   UNION ALL SELECT 'writer',r.id FROM local.worker_runs r WHERE r.provider_id=o.provider_id AND r.changes_provider
     AND r.stopped_at IS NULL AND o.kind NOT IN ('check','preview')
 ) b(reason,related_id);
CREATE VIEW deployment.eligible_operations AS
 SELECT o.* FROM deployment.pending_operations o WHERE o.eligible_at<=now()
 AND NOT EXISTS (SELECT FROM deployment.blocked_operations b WHERE (b.provider_id,b.operation_id)=(o.provider_id,o.id))
 ORDER BY o.provider_id,o.priority DESC,o.eligible_at,o.accepted_at,o.id;
CREATE VIEW deployment.open_preparations AS
 SELECT r.provider_id,r.id,r.public_name,g.store_path,r.starting_revision_id FROM deployment.preparations r
 JOIN deployment.generations g ON (g.provider_id,g.id)=(r.provider_id,r.generation_id)
 WHERE r.consumed_at IS NULL AND r.withdrawn_at IS NULL AND (r.expires_at IS NULL OR r.expires_at>statement_timestamp());

-- Only a selection made by the operation that consumed the review
-- turns its identifier into an alias for a published generation.
CREATE VIEW deployment.published_preparations AS
 SELECT DISTINCT r.provider_id,r.public_name,g.store_path,pub.confirmed_revision_id
 FROM deployment.preparations r
 JOIN deployment.publications pub ON (pub.provider_id,pub.operation_id,pub.generation_id)=(r.provider_id,r.accepting_operation_id,r.generation_id)
 JOIN deployment.selections sel ON (sel.provider_id,sel.publication_id)=(pub.provider_id,pub.id)
 JOIN deployment.generations g ON (g.provider_id,g.id)=(pub.provider_id,pub.generation_id);
CREATE VIEW public.projects AS
 SELECT p.provider_id,p.registration_number AS id,p.organisation::text AS org,p.name::text AS project,substr(i.base_url,9) AS git_host,
   CASE WHEN r.external_repository_id ~ '^[0-9]+$' THEN r.external_repository_id::bigint END AS repo_id,s.clone_url AS repo_url,rp.path::text AS repo_path,
   p.flake_input,p.webhook_address,p.created_at,p.updated_at
 FROM repository.projects p JOIN repository.consumers c ON (c.provider_id,c.project_id)=(p.provider_id,p.id)
 JOIN repository.sources s ON (s.provider_id,s.consumer_id)=(p.provider_id,c.id) AND s.valid_until IS NULL
 JOIN repository.repositories r ON r.id=s.repository_id JOIN identity.issuers i ON i.id=r.issuer_id
 JOIN LATERAL (SELECT path FROM repository.repository_paths WHERE repository_id=r.id AND valid_from<=s.valid_from ORDER BY valid_from DESC LIMIT 1) rp ON true
 WHERE p.retired_at IS NULL;

-- Keep the consuming project's identity separate from the path and
-- identity of a dependency it may read.
CREATE VIEW repository.active_reads AS
 SELECT g.provider_id,cfg.provider_url::text,coalesce(review.input_name,pr.flake_input,'') AS consumer,substr(i.base_url,9) AS git_host,
   rp.path::text AS repo_path,CASE WHEN r.external_repository_id ~ '^[0-9]+$' THEN r.external_repository_id::bigint END AS repo_id,c.connection_number AS connection_id,a.username,
   ch.consumer_repo,ch.external_consumer_id AS consumer_id,ch.checked_at,ch.problem,ch.retry_at,g.id AS grant_id
 FROM repository.access_grants g JOIN repository.grant_checks ch ON (ch.provider_id,ch.grant_id)=(g.provider_id,g.id)
 JOIN repository.configuration cfg ON cfg.provider_id=g.provider_id
 JOIN repository.repositories r ON r.id=g.repository_id JOIN identity.issuers i ON i.id=r.issuer_id
 JOIN repository.repository_paths rp ON (rp.repository_id,rp.id)=(r.id,g.approved_path_id)
 JOIN identity.connections c ON c.id=g.connection_id
 JOIN identity.accounts a ON a.id=c.account_id AND a.issuer_id=i.id
 JOIN repository.consumers pc ON (pc.provider_id,pc.id)=(g.provider_id,g.consumer_id)
 LEFT JOIN repository.reviewed_projects review ON (review.provider_id,review.consumer_id)=(g.provider_id,g.consumer_id)
 LEFT JOIN repository.projects pr ON (pr.provider_id,pr.id)=(pc.provider_id,pc.project_id)
 WHERE g.revoked_at IS NULL AND rp.valid_until IS NULL AND pr.retired_at IS NULL AND g.capability='read';

-- A retained pin authorises only its original restricted deployment.
-- The current selection must be the move or a subsequent confirmed
-- publication. A retry cannot select the retained generation again.
CREATE VIEW deployment.transferred_pins AS
 SELECT m.provider_id,dep.operation_id,pin.generation_id,g.store_path,active.store_path AS selected_path,
   active.generation_number,active.commit_hash AS reviewed_commit,coalesce(c.submitted_revision_id,rev.id) AS revision_id,
   m.source_installation_id
 FROM handoff.moves m JOIN local.provider_handoff_destination d USING(handoff_id)
 JOIN handoff.receipts receipt ON (receipt.provider_id,receipt.move_id,receipt.ownership_epoch)=(m.provider_id,m.id,m.next_epoch)
 JOIN local.authority a ON (a.provider_id,a.installation_id,a.ownership_epoch)=(m.provider_id,m.destination_installation_id,m.next_epoch)
 JOIN handoff.selections s ON (s.provider_id,s.move_id)=(m.provider_id,m.id)
 JOIN handoff.profile_links current_link ON (current_link.provider_id,current_link.move_id,current_link.generation_number,current_link.generation_id)
   =(m.provider_id,m.id,s.generation_number,m.generation_id)
 JOIN LATERAL (
   SELECT g.store_path,b.generation_id,sel.generation_number,r.commit_hash
   FROM deployment.selections sel
   JOIN deployment.publications b ON (b.provider_id,b.id)=(sel.provider_id,sel.publication_id)
   JOIN deployment.generations g ON (g.provider_id,g.id)=(b.provider_id,b.generation_id)
   JOIN repository.revisions r ON r.id=b.confirmed_revision_id
   WHERE sel.provider_id=m.provider_id AND sel.generation_number>=s.generation_number
   ORDER BY sel.selected_at DESC,sel.generation_number DESC LIMIT 1
 ) active ON active.generation_number>s.generation_number OR active.generation_id=m.generation_id
 JOIN deployment.pinned_generations pin ON pin.provider_id=m.provider_id AND pin.generation_id<>m.generation_id AND pin.generation_id<>active.generation_id
 JOIN deployment.generations g ON (g.provider_id,g.id)=(pin.provider_id,pin.generation_id)
 JOIN deployment.deployments dep ON (dep.provider_id,dep.operation_id)=(pin.provider_id,pin.deployment_id)
 JOIN deployment.operations o ON (o.provider_id,o.id)=(dep.provider_id,dep.operation_id)
 LEFT JOIN deployment.client_requests c ON (c.provider_id,c.operation_id)=(dep.provider_id,dep.operation_id)
 LEFT JOIN deployment.scheduled_checks q ON (q.provider_id,q.operation_id)=(dep.provider_id,dep.operation_id)
 LEFT JOIN deployment.provider_publication pub ON (pub.provider_id,pub.event_id,pub.generation)=(q.provider_id,q.queue_number,q.delivery_number)
 JOIN repository.revisions reviewed ON reviewed.id=m.reviewed_revision_id
 LEFT JOIN repository.revisions rev ON (rev.repository_id,rev.commit_hash)=(reviewed.repository_id,pub.deploy_commit)
 WHERE m.closed_at IS NOT NULL AND a.mode='active' AND receipt.acknowledged_at IS NOT NULL
   AND d.owned AND d.retired AND d.receipt_received AND d.reviewed_commit=reviewed.commit_hash
   AND EXISTS (SELECT FROM handoff.profile_links l WHERE (l.provider_id,l.move_id,l.generation_id)=(m.provider_id,m.id,g.id))
   AND ((dep.generation_policy='exact' AND dep.scope IN ('servers','profile') AND o.accepted_at<=m.created_at
         AND EXISTS (SELECT FROM deployment.publications b JOIN deployment.selections sel
           ON (sel.provider_id,sel.publication_id)=(b.provider_id,b.id)
           WHERE (b.provider_id,b.operation_id,b.generation_id,b.confirmed_revision_id)
             =(m.provider_id,dep.operation_id,g.id,c.submitted_revision_id)))
     OR (dep.scope='project' AND c.operation_id IS NULL AND pub.scope IN ('Servers','OneProfile')
         AND pub.requested_generation=g.store_path AND rev.id IS NOT NULL));

-- Local worker runs stay on their original installation. An interrupted
-- selection can follow a completed move only with its own recovery pause,
-- confirmed publication, receipt and retained profile.
CREATE VIEW deployment.recoverable_attempts AS
 SELECT a.provider_id,a.operation_id,a.installation_id,a.id,a.attempt_number,h.id AS hold_id
 FROM deployment.attempts a JOIN deployment.operations o ON (o.provider_id,o.id)=(a.provider_id,a.operation_id)
 JOIN local.authority l ON l.provider_id=a.provider_id
 JOIN repository.configuration cfg ON cfg.provider_id=a.provider_id
 LEFT JOIN local.worker_runs w ON (w.provider_id,w.attempt_id,w.installation_id)=(a.provider_id,a.id,a.installation_id)
 LEFT JOIN (deployment.holds h JOIN deployment.events e
   ON (e.provider_id,e.operation_id,e.sequence_number)=(h.provider_id,h.operation_id,h.recovery_sequence)
   AND h.reason='operator' AND h.released_at IS NULL AND e.event_type='paused')
   ON (e.provider_id,e.operation_id,e.attempt_number)=(a.provider_id,a.operation_id,a.attempt_number)
 WHERE l.mode='active' AND o.outcome IS NULL
   AND NOT EXISTS (SELECT FROM deployment.attempts later WHERE later.provider_id=a.provider_id
     AND later.operation_id=a.operation_id AND later.attempt_number>a.attempt_number)
   AND ((a.installation_id=l.installation_id AND w.id IS NOT NULL AND
         ((a.finished_at IS NULL AND w.stopped_at IS NULL) OR (a.outcome='interrupted' AND h.id IS NOT NULL)))
     OR (a.outcome='interrupted' AND h.id IS NOT NULL AND EXISTS (
       SELECT FROM deployment.transferred_pins pin JOIN deployment.publications b
         ON (b.provider_id,b.operation_id,b.generation_id,b.confirmed_revision_id)
           =(pin.provider_id,pin.operation_id,pin.generation_id,pin.revision_id)
       JOIN deployment.selections s ON (s.provider_id,s.publication_id)=(b.provider_id,b.id)
       JOIN deployment.attempt_plans ap ON (ap.provider_id,ap.operation_id,ap.plan_id)=(b.provider_id,b.operation_id,b.plan_id)
       WHERE (pin.provider_id,pin.operation_id,pin.source_installation_id,ap.attempt_number)
         =(a.provider_id,a.operation_id,a.installation_id,a.attempt_number))));
