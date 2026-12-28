-- Represent a completed move with the project generation still available.
-- The test records the plans, selections and confirmations through the service.
INSERT INTO handoff.installations(provider_id,server_name)
  SELECT provider_id,'destination' FROM local.authority RETURNING id AS destination \gset
INSERT INTO handoff.moves(provider_id,deployment_id,attempt_number,source_installation_id,
    destination_installation_id,generation_id,base_revision_id,reviewed_revision_id,
    deadline,closed_at,handoff_id,evidence,next_epoch)
  SELECT b.provider_id,b.operation_id,1,a.installation_id,:'destination',b.generation_id,
    b.confirmed_revision_id,b.confirmed_revision_id,now()+interval '1 hour',now(),'retained',sha256('proof'::bytea),2
  FROM deployment.publications b JOIN deployment.selections s ON (s.provider_id,s.publication_id)=(b.provider_id,b.id)
  JOIN local.authority a ON a.provider_id=b.provider_id WHERE s.generation_number=10
  RETURNING id AS move \gset
INSERT INTO handoff.profile_links
  SELECT s.provider_id,:'move',s.generation_number,b.generation_id
  FROM deployment.selections s JOIN deployment.publications b ON (s.provider_id,s.publication_id)=(b.provider_id,b.id);
INSERT INTO handoff.selections SELECT provider_id,id,10 FROM handoff.moves;
INSERT INTO handoff.receipts(provider_id,move_id,ownership_epoch,acknowledged_at)
  SELECT provider_id,id,next_epoch,now() FROM handoff.moves;
INSERT INTO local.provider_handoff_destination(handoff_id,reviewed_commit,restored,owned,retired,receipt_received)
  VALUES ('retained',repeat('a',40),true,true,true,true);
UPDATE local.authority SET installation_id=:'destination',ownership_epoch=2;
UPDATE deployment.provider_publication SET requested_generation=(
  SELECT g.store_path FROM deployment.generations g
  JOIN handoff.profile_links l ON (l.provider_id,l.generation_id)=(g.provider_id,g.id)
  WHERE l.generation_number=1);
