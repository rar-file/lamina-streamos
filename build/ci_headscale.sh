#!/bin/bash
# ci_headscale.sh: a THROWAWAY Lamina Link for CI: Headscale (the production version) in a container
# on this runner, gone with the runner. Never the production server, never its keys.
#   ci_headscale.sh start        Headscale on :8080 (test VMs reach it as http://10.0.2.2:8080)
#   ci_headscale.sh key          print a new reusable pre-auth key (2 h) for user "lamina"
#   ci_headscale.sh hs ARGS...   the headscale CLI (what lamina-link-admin runs: HS="$0 hs")
set -euo pipefail
VER=0.29.8
C=lamina-link-ci
D=${CI_HS_DIR:-$PWD/work/headscale}
case "${1:-}" in
start)
    mkdir -p "$D/config" "$D/data"
    cat > "$D/config/config.yaml" <<'EOF'
server_url: http://10.0.2.2:8080
listen_addr: 0.0.0.0:8080
metrics_listen_addr: 127.0.0.1:9090
grpc_listen_addr: 127.0.0.1:50443
grpc_allow_insecure: false
noise:
  private_key_path: /var/lib/headscale/noise_private.key
prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
  allocation: sequential
derp:
  server:
    enabled: false
  urls:
    - https://controlplane.tailscale.com/derpmap/default
  paths: []
  auto_update_enabled: false
  update_frequency: 24h
disable_check_updates: true
node:
  expiry: 0
  ephemeral:
    inactivity_timeout: 30m
database:
  type: sqlite
  sqlite:
    path: /var/lib/headscale/db.sqlite
    write_ahead_log: true
log:
  level: info
  format: text
policy:
  mode: file
  path: ""
dns:
  magic_dns: false
  base_domain: lamina-ci.internal
  override_local_dns: false
  nameservers:
    global: []
unix_socket: /var/run/headscale/headscale.sock
unix_socket_permission: "0770"
logtail:
  enabled: false
EOF
    docker rm -f "$C" >/dev/null 2>&1 || true
    docker run -d --name "$C" -p 8080:8080 -v "$D/config:/etc/headscale" -v "$D/data:/var/lib/headscale" \
        "headscale/headscale:$VER" serve
    for _ in $(seq 60); do curl -fsS -o /dev/null http://127.0.0.1:8080/health && break; sleep 1; done
    curl -fsS http://127.0.0.1:8080/health || { docker logs "$C" 2>&1 | tail -40; exit 1; }
    echo
    docker exec "$C" headscale version | head -1
    docker exec "$C" headscale users create lamina
    ;;
key)
    uid=$(docker exec "$C" headscale users list -o json | python3 -c 'import json,sys; print(next(u["id"] for u in json.load(sys.stdin) if u["name"]=="lamina"))')
    docker exec "$C" headscale preauthkeys create --user "$uid" --reusable --expiration 2h -o json \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("key") or d["preAuthKey"]["key"])'
    ;;
hs)
    shift
    docker exec "$C" headscale "$@"
    ;;
logs)
    docker logs "$C" 2>&1 | tail -n "${2:-200}"
    ;;
*)
    sed -n '2,7p' "$0"; exit 2 ;;
esac
