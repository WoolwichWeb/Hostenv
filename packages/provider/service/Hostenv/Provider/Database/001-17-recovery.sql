-- Restore the complete database and close the queue in one transaction.
-- A backup cannot establish ownership after a transfer.
CREATE FUNCTION local.pause_restore() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM handoff.require_catalogue();
  UPDATE local.provider_queue_state SET state='closed' WHERE state='open';
  IF NOT FOUND THEN RAISE EXCEPTION 'Resolve the recorded move with the other installation before resuming this backup.'; END IF;
  UPDATE local.authority SET mode='paused' WHERE mode='active' AND move_id IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'This backup has no active owner. Check the latest ownership receipt.'; END IF;
  UPDATE local.provider_worker SET publisher=NULL,revision='',checked_at=NULL,check_requested=true,
    recheck_at=NULL,local_since=clock_timestamp();
END $$;

-- The operator supplies the original checkout binding and the last known
-- epoch, having checked that no other installation can still publish.
CREATE FUNCTION local.resume_restore(binding text, root text, epoch bigint) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE p uuid:=repository.provider();
BEGIN
  PERFORM FROM local.provider_queue_state WHERE state='closed' FOR UPDATE;
  IF NOT FOUND OR NOT EXISTS (SELECT FROM local.webhook_queue_checkout
        WHERE installation_id=binding AND checkout_path=root) THEN RETURN false; END IF;
  UPDATE local.authority a SET mode='active'
    WHERE a.provider_id=p AND a.mode='paused' AND a.move_id IS NULL AND a.ownership_epoch=epoch
    AND NOT EXISTS (SELECT FROM handoff.receipts r WHERE r.provider_id=p AND r.ownership_epoch>epoch)
    AND NOT EXISTS (SELECT FROM handoff.moves m WHERE m.provider_id=p AND m.closed_at IS NULL);
  IF NOT FOUND THEN RETURN false; END IF;
  UPDATE local.provider_queue_state SET state='open';
  PERFORM deployment.changed(p,'ownership',p::text,'changed');
  RETURN true;
END $$;
