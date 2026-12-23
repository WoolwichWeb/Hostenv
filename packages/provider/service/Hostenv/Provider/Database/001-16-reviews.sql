-- A comparison is specific to the outstanding jobs, connection, known
-- hosts entry and offered keys. Keep replaced comparisons for the audit.
CREATE FUNCTION deployment.ssh_scope(connection jsonb) RETURNS uuid[] LANGUAGE sql STABLE AS $$
 SELECT ARRAY(SELECT h.id FROM deployment.holds h
   WHERE h.provider_id=repository.provider() AND h.reason='ssh' AND h.released_at IS NULL
     AND deployment.pending_connections(h.provider_id,h.id) @> jsonb_build_array(connection)
   ORDER BY h.id)
$$;

CREATE FUNCTION deployment.compare_keys(connection jsonb, scoped uuid[], host text, port_number integer,
    offers jsonb, actor text, approved text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider(); endpoint uuid; person uuid; subject uuid; h uuid; k uuid;
        item jsonb; review uuid; standalone uuid; server text:=connection->>0;
BEGIN
  PERFORM FROM provider_queue_state WHERE state='open' FOR SHARE;
  IF NOT FOUND OR scoped IS DISTINCT FROM deployment.ssh_scope(connection) THEN RETURN false; END IF;
  IF actor IS NOT NULL THEN
    SELECT m.user_id INTO person FROM identity.sessions s JOIN identity.provider_memberships m USING(user_id)
      WHERE m.provider_id=p AND m.role='admin' AND s.session_key=actor AND s.revoked_at IS NULL
        AND s.expires_at>clock_timestamp() FOR SHARE;
    IF NOT FOUND OR NOT EXISTS(SELECT FROM jsonb_array_elements(offers) o WHERE o->>3=approved) THEN
      RETURN false;
    END IF;
  END IF;
  IF cardinality(scoped)=0 THEN
    IF person IS NULL THEN RETURN true; END IF;
    -- An administrator can review a server before any deployment.
    INSERT INTO deployment.operations(provider_id,kind) VALUES(p,'check') RETURNING id INTO standalone;
    PERFORM deployment.record_event(p,standalone,NULL,'accepted');
    scoped:=ARRAY[deployment.hold(p,standalone,'ssh',NULL,jsonb_build_array(connection))];
  END IF;
  INSERT INTO deployment.ssh_endpoints(provider_id,server_name,hostname,port) VALUES(p,server,host,port_number)
    ON CONFLICT DO NOTHING;
  SELECT id INTO STRICT endpoint FROM deployment.ssh_endpoints
    WHERE (provider_id,server_name,hostname,port)=(p,server,host,port_number) FOR UPDATE;
  FOREACH h IN ARRAY scoped LOOP
    SELECT operation_id INTO STRICT subject FROM deployment.holds WHERE (provider_id,id)=(p,h) AND released_at IS NULL FOR UPDATE;
    UPDATE deployment.ssh_reviews sr SET superseded_at=clock_timestamp()
      FROM deployment.reviews r, deployment.ssh_host_keys sk, deployment.ssh_endpoints e
      WHERE (sr.provider_id,sr.review_id)=(p,r.id) AND (r.provider_id,r.hold_id)=(p,h)
        AND (sk.provider_id,sk.id)=(p,sr.host_key_id) AND (e.provider_id,e.id)=(p,sk.endpoint_id)
        AND e.server_name=server AND sr.superseded_at IS NULL
        AND NOT EXISTS(SELECT FROM jsonb_array_elements(offers) o WHERE decode(o->>3,'hex')=r.subject_digest);
    FOR item IN SELECT value FROM jsonb_array_elements(offers) LOOP
      INSERT INTO deployment.ssh_host_keys(provider_id,endpoint_id,algorithm,fingerprint,public_key)
        VALUES(p,endpoint,item->>0,item->>1,item->>2) ON CONFLICT DO NOTHING;
      SELECT id INTO STRICT k FROM deployment.ssh_host_keys
        WHERE (provider_id,endpoint_id,algorithm,fingerprint,public_key)=(p,endpoint,item->>0,item->>1,item->>2);
      SELECT r.id INTO review FROM deployment.reviews r JOIN deployment.ssh_reviews s ON (s.provider_id,s.review_id)=(p,r.id)
        WHERE (r.provider_id,r.hold_id,r.subject_digest,s.host_key_id)=(p,h,decode(item->>3,'hex'),k) AND s.superseded_at IS NULL;
      IF NOT FOUND THEN
        INSERT INTO deployment.reviews(provider_id,hold_id,subject_digest) VALUES(p,h,decode(item->>3,'hex')) RETURNING id INTO review;
        INSERT INTO deployment.ssh_reviews(provider_id,review_id,host_key_id) VALUES(p,review,k);
        PERFORM deployment.changed(p,'review',review::text,'added');
      END IF;
      IF item->>3=approved AND person IS NOT NULL THEN
        UPDATE deployment.ssh_approvals a SET withdrawn_at=clock_timestamp()
          FROM deployment.ssh_reviews s, deployment.ssh_host_keys sk, deployment.ssh_endpoints e
          WHERE (a.provider_id,a.review_id)=(p,s.review_id) AND a.withdrawn_at IS NULL AND s.provider_id=p
            AND (sk.provider_id,sk.id)=(p,s.host_key_id) AND (e.provider_id,e.id)=(p,sk.endpoint_id)
            AND e.server_name=server AND sk.id<>k;
        INSERT INTO deployment.review_decisions(provider_id,review_id,user_id,decision) VALUES(p,review,person,'approve')
          ON CONFLICT DO NOTHING;
        INSERT INTO deployment.ssh_approvals(provider_id,review_id) VALUES(p,review) ON CONFLICT DO NOTHING;
        PERFORM deployment.changed(p,'review',review::text,'changed');
      END IF;
    END LOOP;
  END LOOP;
  IF standalone IS NOT NULL THEN
    PERFORM deployment.hold(p,standalone,'ssh',NULL,NULL);
    UPDATE deployment.operations SET outcome='succeeded',completed_at=clock_timestamp() WHERE (provider_id,id)=(p,standalone);
    PERFORM deployment.record_event(p,standalone,NULL,'result');
  END IF;
  RETURN true;
END $$;
