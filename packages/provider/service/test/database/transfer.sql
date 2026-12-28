-- Include two plans linked by supersedes_plan_id in the shared copy.
SELECT provider_id AS p,operation_id AS op,submitted_revision_id AS rev
  FROM deployment.client_requests WHERE public_request_id='progress' \gset
INSERT INTO deployment.plans(provider_id,deployment_id,generation_id,provider_revision_id,plan_number,supersedes_plan_id,reason)
  SELECT provider_id,deployment_id,generation_id,provider_revision_id,plan_number+1,id,'Re-evaluated'
  FROM deployment.plans WHERE provider_id=:'p' AND deployment_id=:'op' AND plan_number=1;
INSERT INTO identity.connections(account_id) SELECT id FROM identity.accounts WHERE login_number=1 RETURNING id AS connection \gset
INSERT INTO identity.connection_periods(connection_id) VALUES(:'connection');
INSERT INTO identity.credentials(connection_id,access_token,scopes) VALUES(:'connection','test','api');
