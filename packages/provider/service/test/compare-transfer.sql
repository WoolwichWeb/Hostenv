-- Compare the full rows separately from the service's own inventory,
-- including the inventory itself. Only digests go into the test output.
SELECT handoff.require_catalogue();
DO $$
DECLARE table_name text; populated boolean;
BEGIN
  FOR table_name IN SELECT relation_name FROM handoff.table_policy WHERE transfer LOOP
    EXECUTE format('SELECT EXISTS(SELECT FROM %s)',table_name) INTO populated;
    IF NOT populated THEN RAISE EXCEPTION 'Add a shared record in % to transfer.sql before assessing the move',table_name; END IF;
  END LOOP;
  IF EXISTS(SELECT FROM local.provider_handoff_destination) THEN
    IF NOT (SELECT restored AND NOT owned AND handoff_id='move-1' FROM local.provider_handoff_destination)
     OR NOT (SELECT state='closed' FROM local.provider_queue_state)
     OR NOT EXISTS(SELECT FROM local.authority a JOIN handoff.moves m ON (a.provider_id,a.move_id,a.installation_id)=
       (m.provider_id,m.id,m.destination_installation_id) WHERE a.mode='paused' AND a.ownership_epoch=m.next_epoch-1)
     THEN RAISE EXCEPTION 'The restore replaced the destination reservation or authority'; END IF;
    FOR table_name IN SELECT relation_name FROM handoff.table_policy WHERE NOT transfer
      AND relation_name NOT IN ('local.schema_version','local.provider_handoff_destination','local.provider_queue_state','local.authority') LOOP
      EXECUTE format('SELECT EXISTS(SELECT FROM %s)',table_name) INTO populated;
      IF populated THEN RAISE EXCEPTION 'The restore copied local records in % to the destination',table_name; END IF;
    END LOOP;
  ELSE
    FOR table_name IN SELECT relation_name FROM handoff.table_policy WHERE NOT transfer AND relation_name<>'local.provider_handoff_destination' LOOP
      EXECUTE format('SELECT EXISTS(SELECT FROM %s)',table_name) INTO populated;
      IF NOT populated THEN RAISE EXCEPTION 'Exercise the local records of % before copying the database',table_name; END IF;
    END LOOP;
  END IF;
END $$;
SELECT format('SELECT %L,encode(sha256(convert_to(to_jsonb(r)::text,''UTF8'')),''hex'') FROM %s r ORDER BY 2',relation_name,relation_name)
 FROM handoff.table_policy WHERE transfer ORDER BY relation_name
\gexec
