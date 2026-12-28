# Exercise the approval flow against a local SSH fixture and the real queue.
ssh-keygen -q -t ed25519 -N "" -f "$scratch/first-key"
ssh-keygen -q -t ed25519 -N "" -f "$scratch/rotated-key"
ssh-keygen -q -t ed25519 -N "" -f "$scratch/later-key"
ssh-keygen -q -t rsa -b 2048 -N "" -f "$scratch/rsa-key"
cp "$scratch/first-key.pub" "$scratch/offered-key.pub"
printf 'ssh-ed25519,rsa-sha2-512,rsa-sha2-256\n' > "$scratch/host-key-algorithms"
printf '#!%s\n' "$BASH" > "$scratch/bin/ssh"
cat >> "$scratch/bin/ssh" <<'MOCK'
if [[ ${!#} =~ hostenv-provider-handoff\ --install-handoff-credentials\ ([0-9a-f]+)\ ([0-9a-f]+) ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  export HOME="$WEBHOOK_TEST_DIR/destination-home"
  exec "$WEBHOOK_TEST_SERVICE" --install-handoff-credentials "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" --config "$WEBHOOK_TEST_DIR/destination.json"
fi
if [[ -e "$WEBHOOK_TEST_DIR/test-worker-handoff" && "$*" != *"@wrong.test"* && ${!#} == true ]]; then
  exit 0
fi
if [[ ${!#} =~ hostenv-provider-handoff\ (--publish-handoff|--prepare-transfer|--transfer-handoff|--recover-handoff-receipt)\ ([0-9a-f]+)\ ([0-9a-f]+)\ ([a-z0-9-]+) ]]; then
  [[ " $* " == *" $(cat "$WEBHOOK_TEST_DIR/handoff-source-address") "* ]] || exit 2
  if [[ ${BASH_REMATCH[1]} == --transfer-handoff && -e "$WEBHOOK_TEST_DIR/interrupt-before-takeover" ]]; then
    exit 255
  fi
  if [[ ${BASH_REMATCH[1]} == --transfer-handoff && -e "$WEBHOOK_TEST_DIR/lose-ownership-receipt" ]]; then
    "$WEBHOOK_TEST_SERVICE" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" --config "$WEBHOOK_TEST_DIR/handoff-source.json" >/dev/null || exit $?
    exit 255
  fi
  exec "$WEBHOOK_TEST_SERVICE" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" --config "$WEBHOOK_TEST_DIR/handoff-source.json"
fi
if [[ ${!#} =~ hostenv-provider-handoff\ (--restore-handoff-snapshot|--import-handoff-checkout)\ ([0-9a-f]+)\ ([0-9a-f]+) ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  # The source has test-only views. Install them before comparing schemas,
  # as additional view dependencies can change the order of a schema dump.
  if [[ ${BASH_REMATCH[1]} == --restore-handoff-snapshot && -n ${HOSTENV_HANDOFF_FIXTURES:-} ]]; then
    DB=(psql -h "$WEBHOOK_TEST_DIR" -d hostenv_destination_retry -X -v ON_ERROR_STOP=1 -qAt)
    if [[ $("${DB[@]}" -c "SELECT to_regnamespace('fixture') IS NULL") == t ]]; then
      PGOPTIONS="-csearch_path=fixture,public,local,deployment,repository,identity,handoff" \
        "${DB[@]}" -1 -f "$HOSTENV_HANDOFF_FIXTURES/service-fixture.sql" -f "$HOSTENV_HANDOFF_FIXTURES/permission-fixture.sql" </dev/null || exit 1
    fi
  fi
  exec "$WEBHOOK_TEST_SERVICE" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" --config "$WEBHOOK_TEST_DIR/destination.json"
fi
if [[ ${!#} =~ hostenv-provider-handoff\ --restore-private-handoff-ticket\ ([0-9a-f]+)\ ([0-9a-f]+) ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  exec "$WEBHOOK_TEST_SERVICE" --restore-private-handoff-ticket "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" --config "$WEBHOOK_TEST_DIR/destination.json"
fi
if [[ ${!#} == *'hostenv-provider-handoff --finish-handoff-delivery'* ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  if [[ -e "$WEBHOOK_TEST_DIR/interrupt-finish" ]]; then
    echo 'Final confirmation interrupted.' >&2
    exit 255
  fi
  exec "$WEBHOOK_TEST_SERVICE" --finish-handoff-delivery --config "$WEBHOOK_TEST_DIR/destination.json"
fi
if [[ ${!#} == *'hostenv-provider-handoff --receive-handoff-delivery'* ]]; then
  [[ " $* " == *' deploy@handoff-node.test '* ]] || exit 2
  "$WEBHOOK_TEST_SERVICE" --receive-handoff-delivery --config "$WEBHOOK_TEST_DIR/destination.json" || exit $?
  if [[ -e "$WEBHOOK_TEST_DIR/lose-delivery-receipt" ]]; then
    rm "$WEBHOOK_TEST_DIR/lose-delivery-receipt"
    exit 255
  fi
  exit 0
fi
if [[ "$*" == *"@node3.hosting.test"* && -e "$WEBHOOK_TEST_DIR/deny-node3" && $1 != -G ]]; then
  echo 'Permission denied (publickey).' >&2
  exit 255
fi
if [[ "$*" != *"@discovery.test"* && ! -e "$WEBHOOK_TEST_DIR/offered-key.pub" ]] || [[ -e "$WEBHOOK_TEST_DIR/test-worker-handoff" ]]; then
  source "$WEBHOOK_TEST_DIR/ssh-core"
fi
host=backend.test
for arg in "$@"; do
  case "$arg" in
    *@*.access.test|*@pending.test|*@discovery.test|*@wrong.test) host=${arg#*@} ;;
  esac
done
if [[ $1 == -G ]]; then
  printf 'hostname %s\nport 2222\nuserknownhostsfile %s/.ssh/known_hosts\n' "$host" "$HOME"
  printf 'identityfile ~/.ssh/id_rsa\nidentityfile ~/.ssh/id_ed25519\n'
  printf 'hostkeyalgorithms %s\n' "$(cat "$WEBHOOK_TEST_DIR/host-key-algorithms")"
elif [[ "$host" == *.access.test ]]; then
  echo "$host" >> "$WEBHOOK_TEST_DIR/checks"
  if [[ -e "$WEBHOOK_TEST_DIR/offline-$host" ]]; then
    echo 'Connection timed out' >&2
    exit 255
  fi
  if ! grep -Fq "[$host]:2222 $(cut -d' ' -f1,2 "$WEBHOOK_TEST_DIR/first-key.pub")" "$HOME/.ssh/known_hosts"; then
    if grep -Fq "[$host]:2222 " "$HOME/.ssh/known_hosts"; then echo 'REMOTE HOST IDENTIFICATION HAS CHANGED' >&2; fi
    echo 'Host key verification failed.' >&2
    exit 255
  fi
  if [[ ! -e "$WEBHOOK_TEST_DIR/allow-$host" ]]; then
    echo 'Permission denied (publickey).' >&2
    exit 255
  fi
elif [[ "$host" != backend.test ]] && ! grep -Fq "[$host]:2222 $(cut -d' ' -f1,2 < "$WEBHOOK_TEST_DIR/pending-key.pub")" "$HOME/.ssh/known_hosts" 2>/dev/null; then
  printf 'Host key verification failed.\n' >&2
  exit 255
elif ! grep -Fq "$(cut -d' ' -f2 < "$WEBHOOK_TEST_DIR/offered-key.pub")" "$HOME/.ssh/known_hosts" 2>/dev/null; then
  if [[ -e "$HOME/.ssh/known_hosts" ]]; then printf "REMOTE HOST IDENTIFICATION HAS CHANGED\n" >&2; fi
  printf 'Host key verification failed.\n' >&2
  exit 255
elif [[ -e "$WEBHOOK_TEST_DIR/ssh-auth-fails" ]]; then
  printf 'Permission denied (publickey).\n' >&2
  exit 255
fi
source "$WEBHOOK_TEST_DIR/ssh-core"
MOCK
printf '#!%s\n' "$BASH" > "$scratch/bin/ssh-keyscan"
cat >> "$scratch/bin/ssh-keyscan" <<'MOCK'
case "$*" in
  '-T 4 -p 2222 -t ed25519,ecdsa,rsa backend.test') offered=offered-key ;;
  '-T 4 -p 2222 -t ed25519,ecdsa,rsa '*.access.test) offered=first-key ;;
  '-T 4 -p 2222 -t ed25519,ecdsa,rsa pending.test'|'-T 4 -p 2222 -t ed25519,ecdsa,rsa discovery.test'|'-T 4 -p 2222 -t ed25519,ecdsa,rsa wrong.test') offered=pending-key ;;
  *) exit 1 ;;
esac
while read -r kind raw comment; do
  printf '[%s]:2222 %s %s\n' "$7" "$kind" "$raw"
done < <(cat "$WEBHOOK_TEST_DIR/rsa-key.pub" "$WEBHOOK_TEST_DIR/$offered.pub")
MOCK
chmod +x "$scratch/bin/ssh" "$scratch/bin/ssh-keyscan"
jq '. + {hostenvHostname:"hosting.test", nodes:{node1:{provider:{deployPublicKeys:["ssh-ed25519 existing-operator"]}}}, nodeConnections:{node1:{hostname:"backend.test",sshOpts:["-p","2222"]}}}
  | .environments |= with_entries(select(.value.node == "node1"))' \
  "$scratch/candidate-plan.json" > "$scratch/ssh-plan"
cp "$scratch/ssh-plan" "$scratch/candidate-plan.json"

keys_url=http://localhost/ui/host-keys
first=$(ssh-keygen -lf "$scratch/first-key.pub" | cut -d' ' -f2)
rsa=$(ssh-keygen -lf "$scratch/rsa-key.pub" | cut -d' ' -f2)
rotated=$(ssh-keygen -lf "$scratch/rotated-key.pub" | cut -d' ' -f2)
later=$(ssh-keygen -lf "$scratch/later-key.pub" | cut -d' ' -f2)
read_review() {
  local pair
  pair=$(node - "$scratch/response" "$1" <<'JS'
const page = require('node:fs').readFileSync(process.argv[2], 'utf8');
for (const form of page.match(/<form [^>]*class="comparison"[^>]*>.*?<\/form>/gs) || []) {
  const value = name => form.match(new RegExp('name="' + name + '" value="([^"]+)"'))[1];
  if (value('fingerprint') === process.argv[3]) {
    console.log(value('server'), value('review'));
    process.exit(0);
  }
}
process.exit(1);
JS
  ) || fail "Could not find the review for $1."
  read -r server review <<< "$pair"
}
approve() {
  local session=$1 csrf=$2 proposed=$3
  http --location --max-redirs 1 --cookie "hostenv_session=$session" --data-urlencode "csrf=$csrf" \
    --data "action=approve&server=$server&review=$review" \
    --data-urlencode "fingerprint=$proposed" --data-urlencode "${4-console=$proposed}" "$keys_url"
}
