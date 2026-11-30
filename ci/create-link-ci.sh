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
    rm -f ./gateway-sim-key ./gateway-sim-key.pub ./*.env ./test-link*.yaml || true
    if [[ -n "${SSH_AGENT_PID:-}" ]]; then
        kill "$SSH_AGENT_PID" >/dev/null 2>&1 || true
    fi
    if [[ "$CREATED_NETWORK" == "true" ]]; then
        docker network rm "$GATEWAY_NETWORK" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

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

run_cli() {
    docker run --network "$GATEWAY_NETWORK" \
        -e GATEWAY_NETWORK="$GATEWAY_NETWORK" \
        -e GATEWAY_BIND_IP="$GATEWAY_BIND_IP" \
        -e SSH_AGENT_PID="$SSH_AGENT_PID" \
        -e SSH_AUTH_SOCK="$SSH_AUTH_SOCK" \
        -v "$SSH_AUTH_SOCK:$SSH_AUTH_SOCK" \
        -v "$PWD:/workdir" \
        --rm "$@" fractalnetworks/gateway-cli:latest
}

echo "=================== 1. create-link & Issue #58 Endpoint Resolution Tests ==================="
GW_SSHD_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${CI_SSHD_CONTAINER:-shg-ci-gateway-sshd}")

# 1a. Split DNS test: FQDN resolves locally to a LAN IP (198.51.100.99), but SSH gateway is $GATEWAY_HOST ($GW_SSHD_IP)
SPLIT_STDERR=$(mktemp)
SPLIT_OUT=$(docker run --network "$GATEWAY_NETWORK" \
    --add-host "${FQDN}:198.51.100.99" \
    -e GATEWAY_NETWORK="$GATEWAY_NETWORK" \
    -e GATEWAY_BIND_IP="$GATEWAY_BIND_IP" \
    -e SSH_AGENT_PID="$SSH_AGENT_PID" \
    -e SSH_AUTH_SOCK="$SSH_AUTH_SOCK" \
    -v "$SSH_AUTH_SOCK:$SSH_AUTH_SOCK" \
    -v "$PWD:/workdir" \
    --rm fractalnetworks/gateway-cli:latest "$GATEWAY_HOST" "$FQDN" "$EXPOSE_ARG" 2>"$SPLIT_STDERR")

if echo "$SPLIT_OUT" | grep -q "GATEWAY_ENDPOINT: ${GW_SSHD_IP}:" && grep -q "Warning:" "$SPLIT_STDERR"; then
    pass "Split DNS (#58): GATEWAY_ENDPOINT resolved to SSH gateway IP (${GW_SSHD_IP}) instead of local Split DNS IP"
else
    fail "Split DNS (#58): unexpected output or missing warning (out=$SPLIT_OUT, stderr=$(cat "$SPLIT_STDERR"))"
fi
rm -f "$SPLIT_STDERR"

# Verify .env file generation (#41)
if [[ -s "./${DASHED_FQDN}.env" ]] && grep -q "^GATEWAY_ENDPOINT=${GW_SSHD_IP}:" "./${DASHED_FQDN}.env"; then
    pass "Generated ${DASHED_FQDN}.env contains valid GATEWAY_ENDPOINT"
else
    fail "Generated ${DASHED_FQDN}.env missing or invalid"
fi
docker rm -f "$DASHED_FQDN" >/dev/null 2>&1 || true

# 1b. Wildcard-only / unresolved FQDN test (#58 / #49)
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
    pass "Unresolved/wildcard FQDN (#58/#49): GATEWAY_ENDPOINT resolved to SSH gateway IP (${GW_SSHD_IP})"
else
    fail "Unresolved/wildcard FQDN (#58/#49): unexpected GATEWAY_ENDPOINT ($UNRES_OUT)"
fi
docker rm -f "$UNRES_DASHED" >/dev/null 2>&1 || true

# 1c. Explicit GATEWAY_IP override test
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

# 1d. Unresolvable gateway + unresolvable FQDN fails fast before SSH
if docker run --network "$GATEWAY_NETWORK" --rm fractalnetworks/gateway-cli:latest "root@unresolvable.invalid" "unresolvable.invalid" "$EXPOSE_ARG" >/dev/null 2>&1; then
    fail "Unresolvable gateway + FQDN should fail with non-zero exit code"
else
    pass "Unresolvable gateway + FQDN fails fast cleanly"
fi

echo "=================== 2. Default Caddy Link Test (Isolated Client Network) ==================="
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

# Verify 113: No route to host occurs BEFORE client-link connects, then resolves once client-link connects
PRE_BODY=$(docker compose -p "$GW_PROJECT" exec -T gateway curl -sS -m 3 -o /dev/null -w "%{http_code}" --resolve "$FQDN:80:127.0.0.1" "http://$FQDN" || true)
if [[ "$PRE_BODY" == "502" ]]; then
    pass "Pre-handshake gateway returns 502 while peer endpoint is not yet established"
else
    fail "Expected 502 before client-link starts, got $PRE_BODY"
fi

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" exec -T link ping 10.0.0.1 -c 1 >/dev/null

if docker compose -p "$GW_PROJECT" exec -T gateway curl -sS -k -H "Authorization: Basic YWRtaW46YWRtaW4=" --resolve "$FQDN:80:127.0.0.1" "http://$FQDN" -I | grep -q "HTTP/1.1 308"; then
    pass "Default Link HTTP :80 -> 308 redirect"
else
    fail "Default Link HTTP :80 -> 308 redirect"
fi

BODY=$(docker compose -p "$GW_PROJECT" exec -T gateway curl -sS -k -H "Authorization: Basic YWRtaW46YWRtaW4=" --resolve "$FQDN:443:127.0.0.1" "https://$FQDN")
if echo "$BODY" | grep -q "BACKEND_HTTP_OK host=${FQDN} xfp=https"; then
    pass "Default Link HTTPS :443 -> isolated backend 200 OK with Host and X-Forwarded-Proto: https"
else
    fail "Default Link HTTPS :443 unexpected response: $BODY"
fi

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" down --timeout 0 >/dev/null
docker rm -f "$DASHED_FQDN" >/dev/null
rm -f "$testLinkFile"

echo "=================== 3. Caddy TLS Proxy Link Test ==================="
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
sed -i 's/^\(\s*\)#\s*CADDY_TLS_INSECURE: true/\1CADDY_TLS_INSECURE: true/' "$testLinkFile"

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" up -d --wait
docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" exec -T link ping 10.0.0.1 -c 1 >/dev/null

TLS_BODY=$(docker compose -p "$GW_PROJECT" exec -T gateway curl -sS -k -H "Authorization: Basic YWRtaW46YWRtaW4=" --resolve "$FQDN:443:127.0.0.1" "https://$FQDN")
if echo "$TLS_BODY" | grep -q "BACKEND_HTTPS_OK host=nginx xfp=https"; then
    pass "Caddy TLS Proxy + CADDY_TLS_INSECURE -> 200 OK"
else
    fail "Caddy TLS Proxy + CADDY_TLS_INSECURE failed: $TLS_BODY"
fi

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" down --timeout 0 >/dev/null
docker rm -f "$DASHED_FQDN" >/dev/null
rm -f "$testLinkFile"

echo "=================== 4. FORWARD_ONLY & Split DNS Mode Tests (#58) ==================="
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
docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" exec -T link ping 10.0.0.1 -c 1 >/dev/null

# 4a. Gateway HTTP :80 through FORWARD_ONLY
FWD_HTTP=$(docker compose -p "$GW_PROJECT" exec -T gateway curl -sS -m 5 --resolve "$FQDN:80:127.0.0.1" "http://$FQDN")
if echo "$FWD_HTTP" | grep -q "BACKEND_HTTP_OK host=${FQDN}"; then
    pass "FORWARD_ONLY HTTP :80 -> backend 200 OK"
else
    fail "FORWARD_ONLY HTTP :80 failed: $FWD_HTTP"
fi

# 4b. Gateway HTTPS :443 through FORWARD_ONLY (PROXY protocol header stripped cleanly)
FWD_HTTPS=$(docker compose -p "$GW_PROJECT" exec -T gateway curl -sS -m 5 -k --resolve "$FQDN:443:127.0.0.1" "https://$FQDN")
if echo "$FWD_HTTPS" | grep -q "BACKEND_HTTPS_OK host=${FQDN}"; then
    pass "FORWARD_ONLY HTTPS :443 (PROXY protocol stripped) -> backend 200 OK"
else
    fail "FORWARD_ONLY HTTPS :443 failed: $FWD_HTTPS"
fi

# 4c. Direct LAN Split DNS HTTPS to same backend :443 simultaneously works without PROXY protocol
LAN_HTTPS=$(docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" exec -T nginx curl -sS -m 5 -k --resolve "$FQDN:443:127.0.0.1" "https://$FQDN")
if echo "$LAN_HTTPS" | grep -q "BACKEND_HTTPS_OK host=${FQDN}"; then
    pass "Split DNS direct LAN HTTPS :443 -> same backend 200 OK simultaneously"
else
    fail "Split DNS direct LAN HTTPS :443 failed: $LAN_HTTPS"
fi

docker compose -p "$CLIENT_PROJECT" -f "$testLinkFile" down --timeout 0 >/dev/null
docker rm -f "$DASHED_FQDN" >/dev/null
rm -f "$testLinkFile"

echo "====================================================================="
echo "CI Summary for $FQDN: $PASS_COUNT passed, $FAIL_COUNT failed"
if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
fi
