#!/bin/bash
set -euo pipefail

GATEWAY_HOST="${1:?Usage: create-link-ci.sh <gateway-ssh-host> <fqdn> <expose>}"
FQDN="${2:?Usage: create-link-ci.sh <gateway-ssh-host> <fqdn> <expose>}"
EXPOSE_ARG="${3:-nginx:80}"
DASHED_FQDN="${FQDN//./-}"

export GATEWAY_NETWORK="${GATEWAY_NETWORK:-gateway}"
export GATEWAY_BIND_IP="${GATEWAY_BIND_IP:-}"
GW_PROJECT="${CI_GW_PROJECT:-shg-ci-gw}"
CLIENT_PROJECT="${CI_CLIENT_PROJECT:-shg-ci-client}"
SSHD_CONTAINER="${CI_SSHD_CONTAINER:-shg-ci-gateway-sshd}"
GW_CONTAINER="${CI_GATEWAY_CONTAINER:-shg-ci-gateway}"
CREATED_NETWORK="false"

if ! docker network inspect "$GATEWAY_NETWORK" >/dev/null 2>&1; then
    make setup GATEWAY_NETWORK="$GATEWAY_NETWORK"
    CREATED_NETWORK="true"
fi
make docker

cd ci/
rm -f ./gateway-sim-key ./gateway-sim-key.pub
ssh-keygen -q -t ed25519 -f ./gateway-sim-key -N ""

testLinkFile=""
EXTRA_CONTAINERS=()
MTLS_TMPDIR=""

cleanup() {
    echo "******* Cleanup: tearing down CI containers and temporary files..."
    if [[ -n "$testLinkFile" && -f "$testLinkFile" ]]; then
        docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" down --timeout 0 >/dev/null 2>&1 || true
        rm -f "$testLinkFile" || true
    fi
    docker rm -f "$DASHED_FQDN" >/dev/null 2>&1 || true
    for c in "${EXTRA_CONTAINERS[@]:-}"; do
        [[ -n "$c" ]] && docker rm -f "$c" >/dev/null 2>&1 || true
    done
    docker compose -p "$GW_PROJECT" down --timeout 0 >/dev/null 2>&1 || true
    rm -f ./gateway-sim-key ./gateway-sim-key.pub ./*.env ./test-link.yaml ./test-link-apex.yaml ./test-link-caddyTLS.yaml ./test-link-forwardOnly.yaml || true
    [[ -n "$MTLS_TMPDIR" ]] && rm -rf "$MTLS_TMPDIR" || true
    if [[ -n "${SSH_AGENT_PID:-}" ]]; then
        kill "$SSH_AGENT_PID" >/dev/null 2>&1 || true
    fi
    if [[ "$CREATED_NETWORK" == "true" ]]; then
        docker network rm "$GATEWAY_NETWORK" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

# Verify zero obsolete 'version' warnings in docker compose config
COMPOSE_WARN=$(docker compose -p "$GW_PROJECT" config 2>&1 >/dev/null || true)
docker compose -p "$GW_PROJECT" up -d --build
eval "$(ssh-agent -s)" >/dev/null
ssh-add ./gateway-sim-key 2>/dev/null

PASS_COUNT=0
FAIL_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo -e "\033[0;32m[PASS]\033[0m $1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    echo -e "\033[0;31m[FAIL]\033[0m $1"
}

wait_for_link_ready() {
    local compose_file="$1"
    local port="${2:-8443}"
    docker compose -p "$CLIENT_PROJECT" -f "$compose_file" exec -T link sh -c '
        for _ in $(seq 1 30); do
            if ping -c 1 -W 1 10.0.0.1 >/dev/null 2>&1 && grep -qi ":$(printf "%04X" '"$port"')" /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
                exit 0
            fi
            sleep 0.3
        done
        exit 1
    '
}

if [[ -z "$COMPOSE_WARN" ]]; then
    pass "Docker Compose config emits zero deprecation warnings"
else
    fail "Docker Compose config emitted warnings: $COMPOSE_WARN"
fi

echo "=================== 1. create-link, DNS Resolution & remote.sh Hygiene Tests ==================="
GW_SSHD_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$SSHD_CONTAINER")
GW_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$GW_CONTAINER")

# 1a. Split DNS (#58) + explicit SSH user@host:port (#23) parsing
SPLIT_STDERR=$(mktemp)
SPLIT_OUT=$(docker run --network "$GATEWAY_NETWORK" \
    --add-host "${FQDN}:198.51.100.99" \
    -e GATEWAY_NETWORK="$GATEWAY_NETWORK" \
    -e GATEWAY_BIND_IP="$GATEWAY_BIND_IP" \
    -e SSH_AGENT_PID="$SSH_AGENT_PID" \
    -e SSH_AUTH_SOCK="$SSH_AUTH_SOCK" \
    -v "$SSH_AUTH_SOCK:$SSH_AUTH_SOCK" \
    -v "$PWD:/workdir" \
    --rm fractalnetworks/gateway-cli:latest "root@${GATEWAY_HOST}:22" "$FQDN" "$EXPOSE_ARG" 2>"$SPLIT_STDERR")

if echo "$SPLIT_OUT" | grep -q "GATEWAY_ENDPOINT: ${GW_SSHD_IP}:" && grep -q "Warning:" "$SPLIT_STDERR"; then
    pass "Split DNS (#58) + user@host:port (#23): GATEWAY_ENDPOINT resolved to SSH gateway IP (${GW_SSHD_IP})"
else
    fail "Split DNS (#58): unexpected output or missing warning (out=$SPLIT_OUT, stderr=$(cat "$SPLIT_STDERR"))"
fi
rm -f "$SPLIT_STDERR"

# 1b. Verify .env file generation (#41)
if [[ -s "./${DASHED_FQDN}.env" ]] && grep -q "^GATEWAY_ENDPOINT=${GW_SSHD_IP}:" "./${DASHED_FQDN}.env" && grep -q "^GATEWAY_CLIENT_WG_PRIVKEY=" "./${DASHED_FQDN}.env"; then
    pass "Generated ${DASHED_FQDN}.env contains valid endpoint and keys (#41)"
else
    fail "Generated ${DASHED_FQDN}.env missing or invalid"
fi

# 1c. Verify remote.sh did NOT create a stray NUL file on gateway-sshd
if docker exec "$SSHD_CONTAINER" sh -c '[ ! -e /root/NUL ] && [ ! -e /NUL ]'; then
    pass "remote.sh left zero stray NUL files on gateway host"
else
    fail "remote.sh created a stray NUL file on gateway host"
fi

# 1d. Verify gateway-link restart preserves both WireGuard key and static host UDP port (#17 / #31)
PUB_BEFORE=$(docker exec "$DASHED_FQDN" sh -c 'wg pubkey < /etc/wireguard/link0.key')
PORT_BEFORE=$(docker port "$DASHED_FQDN" 18521/udp | awk -F: 'NR==1 {print $NF}')
docker restart "$DASHED_FQDN" >/dev/null
sleep 1
PUB_AFTER=$(docker exec "$DASHED_FQDN" sh -c 'wg pubkey < /etc/wireguard/link0.key')
PORT_AFTER=$(docker port "$DASHED_FQDN" 18521/udp | awk -F: 'NR==1 {print $NF}')
if [[ -n "$PUB_BEFORE" && "$PUB_BEFORE" == "$PUB_AFTER" && -n "$PORT_BEFORE" && "$PORT_BEFORE" == "$PORT_AFTER" ]]; then
    pass "Gateway link restart preserves WireGuard pubkey and UDP port ${PORT_BEFORE} (#17/#31)"
else
    fail "Gateway link restart mutated key or port ($PUB_BEFORE:$PORT_BEFORE -> $PUB_AFTER:$PORT_AFTER)"
fi
docker rm -f "$DASHED_FQDN" >/dev/null 2>&1 || true

# 1e. Wildcard-only / unresolved FQDN (#58 / #49)
UNRES_FQDN="shg-unresolved.invalid"
UNRES_DASHED="${UNRES_FQDN//./-}"
EXTRA_CONTAINERS+=("$UNRES_DASHED")
UNRES_OUT=$(docker run --network "$GATEWAY_NETWORK" \
    -e GATEWAY_NETWORK="$GATEWAY_NETWORK" \
    -e GATEWAY_BIND_IP="$GATEWAY_BIND_IP" \
    -e SSH_AGENT_PID="$SSH_AGENT_PID" \
    -e SSH_AUTH_SOCK="$SSH_AUTH_SOCK" \
    -v "$SSH_AUTH_SOCK:$SSH_AUTH_SOCK" \
    -v "$PWD:/workdir" \
    --rm fractalnetworks/gateway-cli:latest "$GATEWAY_HOST" "$UNRES_FQDN" "$EXPOSE_ARG")
if echo "$UNRES_OUT" | grep -q "GATEWAY_ENDPOINT: ${GW_SSHD_IP}:"; then
    pass "Unresolved/wildcard FQDN (#58/#49): GATEWAY_ENDPOINT resolved to SSH gateway IP"
else
    fail "Unresolved/wildcard FQDN (#58/#49): unexpected GATEWAY_ENDPOINT ($UNRES_OUT)"
fi
docker rm -f "$UNRES_DASHED" >/dev/null 2>&1 || true

# 1f. Explicit GATEWAY_IP override
OVR_OUT=$(docker run --network "$GATEWAY_NETWORK" \
    -e GATEWAY_NETWORK="$GATEWAY_NETWORK" \
    -e GATEWAY_BIND_IP="$GATEWAY_BIND_IP" \
    -e GATEWAY_IP="203.0.113.77" \
    -e SSH_AGENT_PID="$SSH_AGENT_PID" \
    -e SSH_AUTH_SOCK="$SSH_AUTH_SOCK" \
    -v "$SSH_AUTH_SOCK:$SSH_AUTH_SOCK" \
    -v "$PWD:/workdir" \
    --rm fractalnetworks/gateway-cli:latest "$GATEWAY_HOST" "$UNRES_FQDN" "$EXPOSE_ARG")
if echo "$OVR_OUT" | grep -q "GATEWAY_ENDPOINT: 203.0.113.77:"; then
    pass "Explicit GATEWAY_IP override honored"
else
    fail "Explicit GATEWAY_IP override failed ($OVR_OUT)"
fi
docker rm -f "$UNRES_DASHED" >/dev/null 2>&1 || true

# 1g. Unresolvable gateway + unresolvable FQDN fails fast
if docker run --network "$GATEWAY_NETWORK" --rm fractalnetworks/gateway-cli:latest "root@unresolvable.invalid" "unresolvable.invalid" "$EXPOSE_ARG" >/dev/null 2>&1; then
    fail "Unresolvable gateway + FQDN should fail with non-zero exit code"
else
    pass "Unresolvable gateway + FQDN fails fast before SSH"
fi

echo "=================== 2. Default Caddy Link, Auth, Headers & Client IP Tests ==================="
testLinkFile="test-link.yaml"
cat test-link.template.yaml > "$testLinkFile"
docker run --network "$GATEWAY_NETWORK" \
    -e GATEWAY_NETWORK="$GATEWAY_NETWORK" \
    -e GATEWAY_BIND_IP="$GATEWAY_BIND_IP" \
    -e SSH_AGENT_PID="$SSH_AGENT_PID" \
    -e SSH_AUTH_SOCK="$SSH_AUTH_SOCK" \
    -v "$SSH_AUTH_SOCK:$SSH_AUTH_SOCK" \
    -v "$PWD:/workdir" \
    --rm fractalnetworks/gateway-cli:latest "$GATEWAY_HOST" "$FQDN" "$EXPOSE_ARG" >> "$testLinkFile"
cat network.yaml >> "$testLinkFile"
sed -i "s/^\(\s*GATEWAY_ENDPOINT:\).*/\1 $DASHED_FQDN:18521/" "$testLinkFile"

# 2a. Pre-handshake gateway returns 502 (113: No route to host) before client-link starts
PRE_CODE=$(docker exec "$SSHD_CONTAINER" curl -sS -m 3 -o /dev/null -w "%{http_code}" --resolve "$FQDN:80:${GW_IP}" "http://$FQDN" || true)
if [[ "$PRE_CODE" == "502" ]]; then
    pass "Pre-handshake gateway returns 502 while WireGuard peer has no endpoint"
else
    fail "Expected 502 before client-link starts, got $PRE_CODE"
fi

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
wait_for_link_ready "$testLinkFile" 8443

# 2b. Check zero basicauth deprecation warnings in Caddy logs
if docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" logs link 2>&1 | grep -qi "basicauth.*deprecated"; then
    fail "Caddy logged deprecated basicauth warning"
else
    pass "Caddy logs contain zero basicauth deprecation warnings"
fi

# 2c. Built-in health endpoint responds 200 OK without basic auth
HEALTH_BODY=$(docker exec "$SSHD_CONTAINER" curl -sS -k --resolve "$FQDN:443:${GW_IP}" "https://$FQDN/.well-known/fractalnetworks/health")
if [[ "$HEALTH_BODY" == "OK" ]]; then
    pass "Built-in health endpoint /.well-known/fractalnetworks/health -> 200 OK"
else
    fail "Health endpoint unexpected output: $HEALTH_BODY"
fi

# 2d. HTTP :80 -> 308 redirect to HTTPS
if docker exec "$SSHD_CONTAINER" curl -sS -I --resolve "$FQDN:80:${GW_IP}" "http://$FQDN" | grep -q "HTTP/1.1 308"; then
    pass "Default Link HTTP :80 -> 308 Permanent Redirect"
else
    fail "Default Link HTTP :80 -> 308 redirect failed"
fi

# 2e. BASIC_AUTH negative checks (missing credentials + wrong password -> 401)
NOAUTH_CODE=$(docker exec "$SSHD_CONTAINER" curl -sS -k -o /dev/null -w "%{http_code}" --resolve "$FQDN:443:${GW_IP}" "https://$FQDN")
BADAUTH_CODE=$(docker exec "$SSHD_CONTAINER" curl -sS -k -u "admin:wrongpass" -o /dev/null -w "%{http_code}" --resolve "$FQDN:443:${GW_IP}" "https://$FQDN")
if [[ "$NOAUTH_CODE" == "401" && "$BADAUTH_CODE" == "401" ]]; then
    pass "BASIC_AUTH rejects unauthenticated ($NOAUTH_CODE) and wrong-password ($BADAUTH_CODE) requests"
else
    fail "BASIC_AUTH negative checks failed (noauth=$NOAUTH_CODE, badauth=$BADAUTH_CODE)"
fi

# 2f. BASIC_AUTH positive check + real external client IP (PROXY protocol) + X-Forwarded-Proto (#34, #55)
AUTH_BODY=$(docker exec "$SSHD_CONTAINER" curl -sS -k -u "admin:admin" --resolve "$FQDN:443:${GW_IP}" "https://$FQDN")
if echo "$AUTH_BODY" | grep -q "BACKEND_HTTP_OK host=${FQDN} xfp=https xff=${GW_SSHD_IP}"; then
    pass "Default Link HTTPS :443 -> 200 OK with X-Forwarded-Proto=https and real client IP (${GW_SSHD_IP})"
else
    fail "Default Link HTTPS :443 header/IP check failed: '$AUTH_BODY' (expected xff=${GW_SSHD_IP})"
fi

# 2g. Disable BASIC_AUTH -> unauthenticated 200 OK
sed -i '/BASIC_AUTH:/d' "$testLinkFile"
docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
wait_for_link_ready "$testLinkFile" 8443
OPEN_CODE=$(docker exec "$SSHD_CONTAINER" curl -sS -k -o /dev/null -w "%{http_code}" --resolve "$FQDN:443:${GW_IP}" "https://$FQDN")
if [[ "$OPEN_CODE" == "200" ]]; then
    pass "Link without BASIC_AUTH serves unauthenticated HTTPS 200 OK"
else
    fail "Link without BASIC_AUTH expected 200, got $OPEN_CODE"
fi

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" down --timeout 0 >/dev/null
docker rm -f "$DASHED_FQDN" >/dev/null
rm -f "$testLinkFile"

# 2h. 2-part Apex FQDN (domain.tld) routing check (run once when testing 3-part FQDN)
DOT_COUNT=$(awk -F. '{print NF-1}' <<< "$FQDN")
if [[ "$DOT_COUNT" -eq 2 ]]; then
    echo "=================== 2h. Apex 2-part FQDN (domain.tld) Routing Test ==================="
    APEX_FQDN="shg-apex.test"
    APEX_DASHED="${APEX_FQDN//./-}"
    EXTRA_CONTAINERS+=("$APEX_DASHED")
    testLinkFile="test-link-apex.yaml"
    cat test-link.template.yaml > "$testLinkFile"
    docker run --network "$GATEWAY_NETWORK" \
        -e GATEWAY_NETWORK="$GATEWAY_NETWORK" \
        -e GATEWAY_BIND_IP="$GATEWAY_BIND_IP" \
        -e SSH_AGENT_PID="$SSH_AGENT_PID" \
        -e SSH_AUTH_SOCK="$SSH_AUTH_SOCK" \
        -v "$SSH_AUTH_SOCK:$SSH_AUTH_SOCK" \
        -v "$PWD:/workdir" \
        --rm fractalnetworks/gateway-cli:latest "$GATEWAY_HOST" "$APEX_FQDN" "$EXPOSE_ARG" >> "$testLinkFile"
    cat network.yaml >> "$testLinkFile"
    sed -i "s/^\(\s*GATEWAY_ENDPOINT:\).*/\1 $APEX_DASHED:18521/" "$testLinkFile"
    docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
    wait_for_link_ready "$testLinkFile" 8443
    APEX_HTTP=$(docker exec "$SSHD_CONTAINER" curl -sS -o /dev/null -w "%{http_code}" --resolve "$APEX_FQDN:80:${GW_IP}" "http://$APEX_FQDN")
    APEX_BODY=$(docker exec "$SSHD_CONTAINER" curl -sS -k -u "admin:admin" --resolve "$APEX_FQDN:443:${GW_IP}" "https://$APEX_FQDN")
    if [[ "$APEX_HTTP" == "308" ]] && echo "$APEX_BODY" | grep -q "BACKEND_HTTP_OK host=${APEX_FQDN} xfp=https xff=${GW_SSHD_IP}"; then
        pass "2-part apex domain (${APEX_FQDN}) routes HTTP 308 and HTTPS 200 OK"
    else
        fail "2-part apex domain (${APEX_FQDN}) failed (http=$APEX_HTTP, body=$APEX_BODY)"
    fi
    docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" down --timeout 0 >/dev/null
    docker rm -f "$APEX_DASHED" >/dev/null
    rm -f "$testLinkFile"
fi

echo "=================== 3. TLS Backend (Strict vs Insecure) & mTLS (#60) Tests ==================="
testLinkFile="test-link-caddyTLS.yaml"
cat test-link-caddyTLS.template.yaml > "$testLinkFile"
docker run --network "$GATEWAY_NETWORK" \
    -e GATEWAY_NETWORK="$GATEWAY_NETWORK" \
    -e GATEWAY_BIND_IP="$GATEWAY_BIND_IP" \
    -e SSH_AGENT_PID="$SSH_AGENT_PID" \
    -e SSH_AUTH_SOCK="$SSH_AUTH_SOCK" \
    -v "$SSH_AUTH_SOCK:$SSH_AUTH_SOCK" \
    -v "$PWD:/workdir" \
    --rm fractalnetworks/gateway-cli:latest "$GATEWAY_HOST" "$FQDN" "https://nginx" >> "$testLinkFile"
cat network.yaml >> "$testLinkFile"
sed -i "s/^\(\s*GATEWAY_ENDPOINT:\).*/\1 $DASHED_FQDN:18521/" "$testLinkFile"
sed -i 's/^\(\s*\)#\s*CADDY_TLS_PROXY: true/\1CADDY_TLS_PROXY: true/' "$testLinkFile"

# 3a. Without CADDY_TLS_INSECURE, untrusted self-signed backend cert must fail with 502
docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
wait_for_link_ready "$testLinkFile" 8443
STRICT_CODE=$(docker exec "$SSHD_CONTAINER" curl -sS -k -u "admin:admin" -o /dev/null -w "%{http_code}" --resolve "$FQDN:443:${GW_IP}" "https://$FQDN")
if [[ "$STRICT_CODE" == "502" ]]; then
    pass "CADDY_TLS_PROXY without CADDY_TLS_INSECURE rejects self-signed backend cert (502)"
else
    fail "CADDY_TLS_PROXY without CADDY_TLS_INSECURE expected 502, got $STRICT_CODE"
fi

# 3b. With CADDY_TLS_INSECURE=true, self-signed backend cert succeeds with 200 OK
sed -i 's/^\(\s*\)#\s*CADDY_TLS_INSECURE: true/\1CADDY_TLS_INSECURE: true/' "$testLinkFile"
docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
wait_for_link_ready "$testLinkFile" 8443
TLS_BODY=$(docker exec "$SSHD_CONTAINER" curl -sS -k -u "admin:admin" --resolve "$FQDN:443:${GW_IP}" "https://$FQDN")
if echo "$TLS_BODY" | grep -q "BACKEND_HTTPS_OK host=nginx xfp=https xff=${GW_SSHD_IP}"; then
    pass "CADDY_TLS_PROXY + CADDY_TLS_INSECURE=true -> 200 OK with real client IP"
else
    fail "CADDY_TLS_PROXY + CADDY_TLS_INSECURE=true failed: $TLS_BODY"
fi

# 3c. mTLS client authentication (#60)
MTLS_TMPDIR=$(mktemp -d)
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 1 -nodes \
    -subj "/CN=SHG-Test-CA" -keyout "$MTLS_TMPDIR/ca.key" -out "$MTLS_TMPDIR/ca.crt" 2>/dev/null
CA_DER_B64=$(openssl x509 -in "$MTLS_TMPDIR/ca.crt" -outform DER | base64 | tr -d '\n')
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -subj "/CN=shg-client" -keyout "$MTLS_TMPDIR/client.key" -out "$MTLS_TMPDIR/client.csr" 2>/dev/null
openssl x509 -req -in "$MTLS_TMPDIR/client.csr" -CA "$MTLS_TMPDIR/ca.crt" -CAkey "$MTLS_TMPDIR/ca.key" \
    -CAcreateserial -days 1 -out "$MTLS_TMPDIR/client.crt" 2>/dev/null

# Replace TLS_INTERNAL: true with TLS_INTERNAL_CONFIG mTLS block
python3 - "$testLinkFile" "$CA_DER_B64" <<'PY'
import sys
path, ca_der = sys.argv[1], sys.argv[2]
text = open(path).read()
mtls_block = (
    "      TLS_INTERNAL_CONFIG: |\n"
    "        tls internal {\n"
    "          client_auth {\n"
    "            mode require_and_verify\n"
    "            trust_pool inline {\n"
    f"              trust_der {ca_der}\n"
    "            }\n"
    "          }\n"
    "        }"
)
text = text.replace("      TLS_INTERNAL: true", mtls_block)
open(path, "w").write(text)
PY

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
wait_for_link_ready "$testLinkFile" 8443
docker cp "$MTLS_TMPDIR/client.crt" "$SSHD_CONTAINER:/tmp/client.crt"
docker cp "$MTLS_TMPDIR/client.key" "$SSHD_CONTAINER:/tmp/client.key"

if docker exec "$SSHD_CONTAINER" curl -sS -m 4 -k -u "admin:admin" --resolve "$FQDN:443:${GW_IP}" "https://$FQDN" >/dev/null 2>&1; then
    fail "mTLS (#60) should reject connection without client certificate"
else
    pass "mTLS (#60) rejects connection without client certificate"
fi

MTLS_BODY=$(docker exec "$SSHD_CONTAINER" curl -sS -m 5 -k -u "admin:admin" \
    --cert /tmp/client.crt --key /tmp/client.key \
    --resolve "$FQDN:443:${GW_IP}" "https://$FQDN")
if echo "$MTLS_BODY" | grep -q "BACKEND_HTTPS_OK"; then
    pass "mTLS (#60) accepts valid CA-signed client certificate -> 200 OK"
else
    fail "mTLS (#60) valid client certificate failed: $MTLS_BODY"
fi

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" down --timeout 0 >/dev/null
docker rm -f "$DASHED_FQDN" >/dev/null
rm -f "$testLinkFile"

echo "=================== 4. FORWARD_ONLY, Split DNS & FORWARD_PROXY_PROTOCOL Tests (#12, #58) ==================="
testLinkFile="test-link-forwardOnly.yaml"
cat test-link-caddyTLS.template.yaml > "$testLinkFile"
docker run --network "$GATEWAY_NETWORK" \
    -e GATEWAY_NETWORK="$GATEWAY_NETWORK" \
    -e GATEWAY_BIND_IP="$GATEWAY_BIND_IP" \
    -e SSH_AGENT_PID="$SSH_AGENT_PID" \
    -e SSH_AUTH_SOCK="$SSH_AUTH_SOCK" \
    -v "$SSH_AUTH_SOCK:$SSH_AUTH_SOCK" \
    -v "$PWD:/workdir" \
    --rm fractalnetworks/gateway-cli:latest "$GATEWAY_HOST" "$FQDN" "nginx:80" >> "$testLinkFile"
cat network.yaml >> "$testLinkFile"
sed -i "s/^\(\s*GATEWAY_ENDPOINT:\).*/\1 $DASHED_FQDN:18521/" "$testLinkFile"
sed -i "s/^\(\s*\)#\s*FORWARD_ONLY: true/\1FORWARD_ONLY: \"True\"\n\1EXPOSE_HTTPS: nginx:443/" "$testLinkFile"

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
wait_for_link_ready "$testLinkFile" 8443

# 4a. Gateway HTTP :80 through FORWARD_ONLY
FWD_HTTP=$(docker exec "$SSHD_CONTAINER" curl -sS -m 5 --resolve "$FQDN:80:${GW_IP}" "http://$FQDN")
if echo "$FWD_HTTP" | grep -q "BACKEND_HTTP_OK host=${FQDN}"; then
    pass "FORWARD_ONLY HTTP :80 -> backend 200 OK"
else
    fail "FORWARD_ONLY HTTP :80 failed: $FWD_HTTP"
fi

# 4b. Gateway HTTPS :443 through FORWARD_ONLY (PROXY protocol header stripped)
FWD_HTTPS=$(docker exec "$SSHD_CONTAINER" curl -sS -m 5 -k --resolve "$FQDN:443:${GW_IP}" "https://$FQDN")
if echo "$FWD_HTTPS" | grep -q "BACKEND_HTTPS_OK host=${FQDN}"; then
    pass "FORWARD_ONLY HTTPS :443 (PROXY protocol stripped) -> backend 200 OK"
else
    fail "FORWARD_ONLY HTTPS :443 failed: $FWD_HTTPS"
fi

# 4c. Simultaneous Split DNS direct LAN HTTPS to same backend :443 without PROXY protocol
LAN_HTTPS=$(docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" exec -T nginx curl -sS -m 5 -k --resolve "$FQDN:443:127.0.0.1" "https://$FQDN")
if echo "$LAN_HTTPS" | grep -q "BACKEND_HTTPS_OK host=${FQDN}"; then
    pass "Split DNS direct LAN HTTPS :443 -> same backend 200 OK simultaneously"
else
    fail "Split DNS direct LAN HTTPS :443 failed: $LAN_HTTPS"
fi

# 4d. FORWARD_PROXY_PROTOCOL=true mode (examples/ssh compatibility) -> backend :8444 (ssl proxy_protocol)
sed -i "s/EXPOSE_HTTPS: nginx:443/EXPOSE_HTTPS: nginx:8444\n      FORWARD_PROXY_PROTOCOL: \"true\"/" "$testLinkFile"
docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
wait_for_link_ready "$testLinkFile" 8443
PP_HTTPS=$(docker exec "$SSHD_CONTAINER" curl -sS -m 5 -k --resolve "$FQDN:443:${GW_IP}" "https://$FQDN")
if echo "$PP_HTTPS" | grep -q "BACKEND_PP_OK host=${FQDN} pp_addr=${GW_SSHD_IP}"; then
    pass "FORWARD_ONLY + FORWARD_PROXY_PROTOCOL=true passes PROXY protocol IP (${GW_SSHD_IP}) to backend"
else
    fail "FORWARD_ONLY + FORWARD_PROXY_PROTOCOL=true failed: $PP_HTTPS"
fi

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" down --timeout 0 >/dev/null
docker rm -f "$DASHED_FQDN" >/dev/null
rm -f "$testLinkFile"

echo "====================================================================="
echo "CI Summary for $FQDN: $PASS_COUNT passed, $FAIL_COUNT failed"
if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
fi
