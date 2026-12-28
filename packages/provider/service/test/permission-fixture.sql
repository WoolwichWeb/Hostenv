CREATE VIEW fixture.repository_permissions AS SELECT * FROM repository.active_reads;

-- Seed an unrelated grant without going through the browser. Keep the
-- original permission and connection so the fixture can compare them.
CREATE FUNCTION fixture.other_permission(previous bigint, input text, owner text, owner_number bigint,
  path text, number bigint, failure text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE p uuid:=fixture.provider_id(); consumer uuid; project uuid; repo uuid; grant_key uuid; old record;
BEGIN
  SELECT g.connection_id,g.granted_by,r.issuer_id,a.git_host INTO STRICT old
    FROM repository.active_reads a JOIN repository.access_grants g ON (g.provider_id,g.id)=(a.provider_id,a.grant_id)
    JOIN repository.repositories r ON r.id=g.repository_id WHERE a.repo_id=previous;
  IF input='' THEN
    SELECT consumer_id INTO STRICT consumer FROM repository.configuration WHERE provider_id=p;
  ELSE
    INSERT INTO repository.projects(provider_id,organisation,name,flake_input) VALUES(p,'other',input,input) RETURNING id INTO project;
    INSERT INTO repository.consumers(provider_id,kind,project_id) VALUES(p,'project',project) RETURNING id INTO consumer;
  END IF;
  INSERT INTO repository.repositories(issuer_id,external_repository_id) VALUES(old.issuer_id,number::text)
    ON CONFLICT(issuer_id,external_repository_id) DO UPDATE SET external_repository_id=excluded.external_repository_id RETURNING id INTO repo;
  INSERT INTO repository.repository_paths(repository_id,path) VALUES(repo,path) ON CONFLICT DO NOTHING;
  INSERT INTO repository.access_grants(provider_id,consumer_id,repository_id,approved_path_id,connection_id,capability,granted_by)
    SELECT p,consumer,repo,id,old.connection_id,'read',old.granted_by FROM repository.repository_paths WHERE repository_id=repo AND valid_until IS NULL
    RETURNING id INTO grant_key;
  INSERT INTO repository.grant_checks(provider_id,grant_id,consumer_repo,external_consumer_id,checked_at,problem,retry_at)
    VALUES(p,grant_key,CASE WHEN owner='' THEN '' ELSE old.git_host||'/'||owner END,owner_number,now(),failure,CASE WHEN failure IS NOT NULL THEN now() END);
END $$;
