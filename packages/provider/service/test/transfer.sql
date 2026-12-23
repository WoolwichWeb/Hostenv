-- Give every shared relation data that must survive the actual archive.
-- The source's local records must never replace the destination's records.
SELECT repository.provider() AS p, repository.provider_revision(repeat('a',40)) AS rev,
 (SELECT id FROM identity.users WHERE display_name='Ada') AS admin,
 (SELECT id FROM repository.projects WHERE flake_input='example__shop') AS shop,
 (SELECT operation_id FROM provider_request WHERE id='one') AS first,
 (SELECT operation_id FROM provider_request WHERE id='two') AS second,
 (SELECT id FROM deployment.targets WHERE profile_name='shop') AS target,
 (SELECT id FROM deployment.requirements WHERE requirement_type='dns') AS dns,
 (SELECT id FROM handoff.moves WHERE handoff_id='move-1') AS move,
 (SELECT id FROM webhook_events) AS event \gset
\set url 'https://git.example.test/org/provider'
SET hostenv.credential_key='synthetic-test-key';
INSERT INTO initial_admin_claim DEFAULT VALUES;
INSERT INTO sessions(id,user_id,csrf_token,expires_at) VALUES ('admin',1,'token',now()+interval '1 hour');
INSERT INTO provider_workstation(device,user_id,expires_at) VALUES ('device',1,now()+interval '1 day');
INSERT INTO gitlab_tokens(user_id,git_host,token,scopes,refresh_token)
 VALUES(1,'git.example.test','test-only','api','refresh') RETURNING id AS connection \gset
INSERT INTO gitlab_tokens(user_id,project_id,git_host,token,scopes)
 SELECT 1,id,git_host,'test-only','api' FROM projects;
INSERT INTO provider_git_account(provider_url,user_id) VALUES(:'url',1);
INSERT INTO repository_permissions(provider_url,consumer,consumer_repo,consumer_id,git_host,repo_path,repo_id,connection_id,checked_at)
 VALUES(:'url','example__shop','git.example.test/example/shop',40,'git.example.test','lib/common',44,:connection,now());
INSERT INTO repository_approvals(provider_url,consumer,git_host,repo_path,session_id,selection,revision,mode,retry_at)
 VALUES(:'url','example__shop','git.example.test','example/other','admin','connection',repeat('a',40),'read',now());
INSERT INTO repository_inputs(provider_url,source_key,inputs) VALUES(:'url','shop','[]');

-- A review keeps its own inputs even when a second review of the same
-- store path replaces it. An expired review cannot be selected.
SELECT pg_temp.submit('review-first',1,'{"tag":"Prepare"}');
SELECT pg_temp.submit('review-second',1,'{"tag":"Prepare"}');
SELECT pg_temp.submit('review-expired',1,'{"tag":"Prepare"}');
SELECT jsonb_build_object('store','/nix/store/review-hostenv-provider','revision','# branch.oid '||repeat('a',40),
 'selected','/nix/store/v1','hashes',jsonb_build_array(jsonb_build_array('state.json',repeat('b',40)),
   jsonb_build_array('flake.lock',null)),'files',jsonb_build_array('state.json','generated/plan.json')) AS review \gset
SELECT deployment.prepare('review-first',:'review') AS original \gset
SELECT pg_temp.require(inputs=:'review'::jsonb,'The database could not reconstruct the reviewed inputs')
 FROM deployment.preparation_inputs;
SELECT deployment.prepare('review-second',jsonb_set(:'review','{hashes,0,1}',to_jsonb(repeat('c',40)))) AS replacement \gset
SELECT pg_temp.require(:'original'<>:'replacement' AND (SELECT count(DISTINCT original_hash)=2 FROM deployment.preparation_files),
 'A second preparation replaced the original review');
SELECT pg_temp.require(NOT pg_temp.submit('stale-review',1,jsonb_set(:'task','{contents,0}',to_jsonb(:'original'::text)),
 '/nix/store/review-hostenv-provider'),'Accepted a superseded review');
SELECT pg_temp.require(pg_temp.submit('use-review',1,jsonb_set(:'task','{contents,0}',to_jsonb(:'replacement'::text)),
 '/nix/store/review-hostenv-provider'),'Rejected a current review');
SELECT deployment.prepare('review-expired',jsonb_set(:'review','{store}','"/nix/store/old-hostenv-provider"')) AS expired \gset
UPDATE deployment.preparations SET expires_at=clock_timestamp() WHERE public_name=:'expired';
SELECT pg_temp.require(NOT pg_temp.submit('stale-prepare',1,jsonb_set(:'task','{contents,0}',to_jsonb(:'expired'::text)),
 '/nix/store/old-hostenv-provider'),'Accepted an expired review');

INSERT INTO webhooks(project_id,secret) SELECT id,'fixture' FROM projects;
SELECT hook_id AS hook,project_id FROM webhooks \gset
INSERT INTO provider_branch_deployment(singleton,provider_url,provider_branch,seen_commit) VALUES(true,:'url','main',repeat('a',40));
INSERT INTO provider_project_deployment(singleton,event_id,status,generation) VALUES(true,:event,'Waiting for review',1);
INSERT INTO provider_project_manual_notice(event_id,generation,project_id,details) VALUES(:event,1,:project_id,'Check the plan');
INSERT INTO provider_publication(singleton,event_id,generation,provider_url,provider_branch,base_commit,proposed_commit,targets)
 VALUES(true,:event,1,:'url','main',repeat('a',40),repeat('d',40),'{"tag":"Servers","contents":["node-a"]}');
INSERT INTO provider_published_push(repository_host,repository_id,ref,before_commit,after_commit)
 VALUES('git.example.test','40','refs/heads/main',repeat('a',40),repeat('b',40));
INSERT INTO webhook_event_push(event_id,ref,before_commit,after_commit,generation)
 VALUES(:event,'refs/heads/main',repeat('a',40),repeat('b',40),1);
SELECT deployment.schedule(delivery,consumer_project,subscription) FROM repository.receive(:'hook','a',NULL,'refs/heads/main',repeat('a',40),repeat('b',40),false,false,:project_id);
SELECT pg_temp.require(count(*)=0,'Duplicate push triggered work') FROM repository.receive(:'hook','a',NULL,'refs/heads/main',repeat('a',40),repeat('b',40),false,false,:project_id);
SELECT pg_temp.require(count(*)=0,'A service publication triggered work') FROM repository.receive(:'hook','own',NULL,'refs/heads/main',repeat('a',40),repeat('b',40),true,false,:project_id);
SELECT pg_temp.require(count(*)=0,'An in-flight push entered the paused queue') FROM repository.receive(:'hook','pending',NULL,'refs/heads/main',repeat('b',40),repeat('c',40),false,true,:project_id);
SELECT pg_temp.require(count(*)=1,'Lost the unacknowledged push') FROM local.forwarding_queue;
INSERT INTO provider_cancelled_destination(node) VALUES('node-c');
INSERT INTO provider_forwarded_delivery(handoff_id,delivery_id) VALUES('previous',7);
INSERT INTO oauth_states(state,git_host,expires_at) VALUES('state','git.example.test',now()+interval '1 hour');
INSERT INTO provider_key_advice(provider_url,branch,public_key,reason) VALUES(:'url','main','fixture','Check access');
INSERT INTO provider_repository_check(request) VALUES(1);
INSERT INTO provider_ssh_success VALUES('test',now());
INSERT INTO webhook_queue_checkout(installation_id,checkout_path) VALUES('source','/srv/example');

INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES(:'p',:'second','cleanup') RETURNING id AS cleanup \gset
INSERT INTO deployment.cleanup_holds VALUES(:'p',:'cleanup',:'dns');
INSERT INTO deployment.hold_targets VALUES(:'p',:'cleanup',:'target');
INSERT INTO deployment.holds(provider_id,operation_id,reason) VALUES(:'p',:'second','repository') RETURNING id AS access \gset
INSERT INTO deployment.repository_holds SELECT provider_id,:'access',consumer_id,repository_id,capability FROM repository.access_grants;
SELECT id AS ssh FROM deployment.holds WHERE operation_id=:'second' AND reason='ssh' AND released_at IS NULL \gset
INSERT INTO deployment.ssh_endpoints(provider_id,server_name,hostname,port) VALUES(:'p','node-a','example.test',22) RETURNING id AS endpoint \gset
INSERT INTO deployment.ssh_host_keys(provider_id,endpoint_id,algorithm,fingerprint,public_key)
 VALUES(:'p',:'endpoint','ssh-ed25519','key1','first'),(:'p',:'endpoint','ssh-ed25519','key2','replacement');
WITH keys AS (SELECT id,sha256(convert_to(public_key,'UTF8')) AS digest FROM deployment.ssh_host_keys),
reviews AS (
 INSERT INTO deployment.reviews(provider_id,hold_id,subject_digest) SELECT :'p',:'ssh',digest FROM keys RETURNING id,subject_digest
)
INSERT INTO deployment.ssh_reviews SELECT :'p',reviews.id,keys.id FROM reviews JOIN keys ON digest=subject_digest;
INSERT INTO deployment.review_decisions(provider_id,review_id,user_id,decision)
 SELECT :'p',s.review_id,:'admin','approve' FROM deployment.ssh_reviews s JOIN deployment.ssh_host_keys k ON s.host_key_id=k.id WHERE k.fingerprint='key1';
INSERT INTO deployment.ssh_approvals SELECT provider_id,review_id,clock_timestamp() FROM deployment.review_decisions;
SELECT pg_temp.require(count(*)=1 AND min(fingerprint)='key2','An old approval covered the replacement key') FROM deployment.pending_approvals;

INSERT INTO deployment.operation_dependencies VALUES(:'p',:'second',:'first');
INSERT INTO deployment.supersessions(provider_id,operation_id,replacement_id,user_id)
 SELECT :'p',a.operation_id,b.operation_id,:'admin' FROM provider_request a,provider_request b WHERE a.id='review-first' AND b.id='review-second';
BEGIN;
INSERT INTO deployment.operations(provider_id,kind) VALUES(:'p','deploy') RETURNING id AS restore_op \gset
INSERT INTO deployment.deployments(provider_id,operation_id,generation_policy,reviewed_revision_id,scope)
 VALUES(:'p',:'restore_op','at_revision',:'rev','servers');
INSERT INTO deployment.requested_servers VALUES(:'p',:'restore_op','node-a'),(:'p',:'restore_op','node-z');
INSERT INTO deployment.migration_overrides VALUES(:'p',:'restore_op','shop','restore','node-z');
SELECT deployment.record_event(:'p',:'restore_op',NULL,'accepted',:'admin');
COMMIT;
INSERT INTO deployment.reassessments SELECT :'p',:'target',id,NULL FROM deployment.repository_observations LIMIT 1;
INSERT INTO deployment.health_observations SELECT provider_id,observation_id,profile_name,'profile','failed','Profile not installed' FROM deployment.profile_observations;
SELECT deployment.progress_event(:run,'{"tag":"RestorePrepared","contents":[{"serverName":"node-a","profileName":"shop"},"node-z",[["files","snapshot-1"]]]}',null,null);
SELECT deployment.progress_event(:run,'{"tag":"StepCompleted","contents":"Checked the backup"}',null,null);
SELECT deployment.progress_event(:run,'{"tag":"RetiredDnsRecord","contents":["old.example.test","node-z"]}',null,null);

SELECT pg_temp.submit('update',1,'{"tag":"Update","contents":[false,["example__shop"]]}');
SELECT operation_id AS update_op FROM provider_request WHERE id='update' \gset
INSERT INTO deployment.update_proposals VALUES(:'p',:'update_op',:'rev');
INSERT INTO deployment.attempts(provider_id,operation_id,attempt_number,finished_at,outcome,installation_id)
 VALUES(:'p',:'update_op',1,clock_timestamp(),'failed',(SELECT installation_id FROM local.authority)) RETURNING id AS update_run \gset
INSERT INTO deployment.project_update_results VALUES(:'p',:'update_run',:'shop',:'rev',NULL,'failed','Evaluation failed');

-- A previous move has a receipt. An open move cannot have one yet.
INSERT INTO handoff.moves(provider_id,deployment_id,source_installation_id,destination_installation_id,generation_id,
 base_revision_id,reviewed_revision_id,deadline,closed_at,handoff_id,evidence,next_epoch)
 SELECT provider_id,:'first',destination_installation_id,source_installation_id,generation_id,base_revision_id,reviewed_revision_id,
 deadline,clock_timestamp(),'previous',evidence,1 FROM handoff.moves WHERE id=:'move' RETURNING id AS previous \gset
INSERT INTO handoff.receipts(provider_id,move_id,ownership_epoch,acknowledged_at) VALUES(:'p',:'previous',1,clock_timestamp());
INSERT INTO handoff.verifications(provider_id,move_id,installation_id,copy_number,subject,expected_digest,observed_digest,outcome)
 SELECT provider_id,id,source_installation_id,1,'closure',evidence,evidence,'verified' FROM handoff.moves WHERE id=:'previous';

-- The fleet request arrived before the first system confirmation.
SELECT operation_id AS overlap FROM provider_request WHERE task#>>'{contents,1,tag}'='Fleet' AND id<>'move' \gset
SELECT deployment.new_plan(:'p',:'overlap',generation_id,:'rev',NULL) AS plan FROM deployment.confirmed_profiles \gset
INSERT INTO deployment.targets(provider_id,plan_id,server_name,profile_name,action,expected_store_path)
 SELECT provider_id,:'plan',server_name,profile_name,action,expected_store_path FROM deployment.confirmed_profiles RETURNING id AS shared \gset
INSERT INTO deployment.requirements(provider_id,target_id,requirement_number,requirement_type,subject)
 SELECT provider_id,:'shared',requirement_number,requirement_type,subject FROM deployment.requirements
 WHERE target_id=(SELECT target_id FROM deployment.confirmed_profiles);
INSERT INTO deployment.fulfilments(provider_id,requirement_id,confirmation_id)
 SELECT r.provider_id,r.id,c.confirmation_id FROM deployment.requirements r CROSS JOIN deployment.confirmed_profiles c
 WHERE r.target_id=:'shared';
