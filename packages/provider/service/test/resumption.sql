-- Try each release in the restored database, then leave the actual
-- transfer untouched for the initiating request and worker race.
BEGIN;
DO $$
DECLARE p uuid:=repository.provider(); op uuid; delivery uuid; reason text;
BEGIN
  SELECT operation_id INTO STRICT op FROM provider_request WHERE id='two';
  SELECT operation_id INTO STRICT delivery FROM deployment.scheduled_checks;
  FOREACH reason IN ARRAY ARRAY['operator','repository','cleanup','ssh'] LOOP
    IF deployment.claim(p,op) IS NOT NULL THEN
      RAISE EXCEPTION 'A transferred request ran before the % hold was resolved',reason;
    END IF;
    PERFORM deployment.hold(p,op,reason,NULL,NULL);
  END LOOP;
  IF deployment.claim(p,op) IS NULL THEN RAISE EXCEPTION 'The released request could not start'; END IF;
  IF deployment.claim(p,delivery) IS NOT NULL THEN RAISE EXCEPTION 'A paused delivery started after transfer'; END IF;
  UPDATE webhook_events SET waiting_for_host_key=false,ssh_hold_id=NULL;
  IF deployment.claim(p,delivery) IS NOT NULL THEN RAISE EXCEPTION 'An SSH decision released a clean-up hold'; END IF;
  UPDATE webhook_events SET waiting_for_cleanup=false;
  IF deployment.claim(p,delivery) IS NOT NULL THEN RAISE EXCEPTION 'Clean-up bypassed the cancelled move review'; END IF;
  UPDATE webhook_events SET move_review_generation=NULL,cancelled_destination=NULL;
  IF deployment.claim(p,delivery) IS NULL THEN RAISE EXCEPTION 'The approved delivery remained paused'; END IF;
END $$;
ROLLBACK;
