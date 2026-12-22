#!/usr/bin/env bash
# Run the generated NixOS and environment virtual hosts on private sockets.
# Keep both proxy routes and header settings intact.
set -euo pipefail
dir=$1
mkdir -p "$dir/logs" "$dir/temp"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=hosting.test \
  -addext subjectAltName=DNS:hosting.test -keyout "$dir/server.key" -out "$dir/server.crt" 2>/dev/null

pids=()
trap 'kill "${pids[@]}" 2>/dev/null || true; wait' EXIT
for hop in environment public; do
  sed -E \
    -e "s|^pid .*|pid $dir/$hop.pid;|" \
    -e "s|unix:/run/hostenv/[^; ]+/in.sock|unix:$dir/environment.sock|g" \
    -e "s|unix:/run/hostenv/[^; ]+/hostenv-provider.sock|unix:$dir/service.sock|g" \
    -e "s|/home/[^;]+/nginx/|$dir/temp/|g" \
    -e 's|syslog:server=unix:/dev/log debug|stderr|' \
    -e '/access_log syslog/d' -e 's/^http [{]/http { access_log off;/' \
    -e 's|worker_processes auto|worker_processes 1|' \
    -e '/listen \[/d' \
    -e "s|listen 0.0.0.0:443|listen unix:$dir/public.sock|" \
    -e "s|listen 0.0.0.0:80|listen unix:$dir/http.sock|" \
    -e "s|/var/lib/acme/[^/]+/key.pem|$dir/server.key|g" \
    -e "s|/var/lib/acme/[^/]+/(full)?chain.pem|$dir/server.crt|g" \
    "$PROXIES/$hop" > "$dir/$hop.conf"
  nginx=("$PROXIES/$hop-nginx" -e stderr -p "$dir/" -c "$dir/$hop.conf")
  "${nginx[@]}" -t
  "${nginx[@]}" &
  pids+=("$!")
  for i in {1..100}; do
    if [[ -S $dir/$hop.sock ]]; then break; fi
    sleep .05
  done
  [[ -S $dir/$hop.sock ]] || { echo "Nginx did not start for $hop" >&2; exit 1; }
done
node "$(dirname "$0")/test-provider-api.cjs" "$dir"
