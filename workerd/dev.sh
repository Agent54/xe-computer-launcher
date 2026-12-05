#!/usr/bin/env bash
set -euo pipefail
worker_dir="$(cd "$(dirname "$0")" && pwd)"
: "${COMPOSE_UI_ASSETS:?Set COMPOSE_UI_ASSETS to the extracted pinned UI archive}"
: "${COMPOSE_SOCKET:?Set COMPOSE_SOCKET to the host Compose Unix socket}"
: "${ROUTER_SOCKET:?Set ROUTER_SOCKET to the exposed guest workerd Unix socket}"
: "${DOCKER_SOCKET:?Set DOCKER_SOCKET to the exposed guest Docker Unix socket}"
worker_binary="${WORKERD_BIN:-$worker_dir/node_modules/.bin/workerd}"
python3 "$worker_dir/../devtools/build.py"
http_port="${HTTP_PORT:-5196}"
https_port="${HTTPS_PORT:-5194}"
runtime_dir="$(mktemp -d)"
child=""
cleanup() {
    if [[ -n "$child" ]]; then kill "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; fi
    rm -rf "$runtime_dir"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
for source in "$worker_dir/config.capnp" "$worker_dir"/*.js; do
    ln -s "$source" "$runtime_dir/$(basename "$source")"
done
openssl req -x509 -newkey rsa:2048 -nodes -days 7 \
    -keyout "$runtime_dir/ui.key" -out "$runtime_dir/ui.crt" \
    -subj '/CN=compose-ui.localhost' \
    -addext 'subjectAltName=DNS:compose-ui.localhost,DNS:*.app.localhost' >/dev/null 2>&1
chmod 600 "$runtime_dir/ui.key"
mkdir "$runtime_dir/status" "$runtime_dir/startup-state"
printf '[]\n' > "$runtime_dir/status/startup-services.json"
printf '{"http":%s,"https":%s}\n' "$http_port" "$https_port" > "$runtime_dir/status/app-ports.json"
public_http_port=""
if [[ "$http_port" != 80 ]]; then public_http_port=":$http_port"; fi
printf 'Compose UI: http://compose-ui.localhost%s/\n' "$public_http_port"
"$worker_binary" serve --experimental --watch "$runtime_dir/config.capnp" \
    --inspector-addr=0.0.0.0:9229 --verbose \
    --directory-path "assets=$COMPOSE_UI_ASSETS" \
    --directory-path "devtools-frontend=$worker_dir/../devtools/assets" \
    --directory-path "status=$runtime_dir/status" \
    --directory-path "startup-state=$runtime_dir/startup-state" \
    --socket-addr "ingest=127.0.0.1:$http_port" \
    --socket-addr "tls=127.0.0.1:$https_port" \
    --socket-addr "ui-https=unix:$runtime_dir/ui-https.sock" \
    --socket-addr "startup=unix:$runtime_dir/startup.sock" \
    --external-addr "ui-tls=unix:$runtime_dir/ui-https.sock" \
    --external-addr "compose=unix:$COMPOSE_SOCKET" --external-addr "router=unix:$ROUTER_SOCKET" \
    --external-addr "docker=unix:$DOCKER_SOCKET" \
    --external-addr "cdp=unix:${CDP_SOCKET:-$HOME/.xe/run/sockets/cdp.sock}" \
    --external-addr "maintenance=unix:${MAINTENANCE_SOCKET:-$runtime_dir/maintenance.sock}" \
    --external-addr "xe-connect=unix:${XE_CONNECT_SOCKET:-$HOME/.xe/run/xe-connect/agent.sock}" &
child=$!
wait "$child"
