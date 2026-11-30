#!/bin/bash

set -e

CONTAINER_NAME=$1
LINK_CLIENT_WG_PUBKEY=$2
GATEWAY_NETWORK=$3
GATEWAY_BIND_IP=${4:-}
EPHEMERAL_PORT_SPEC="${GATEWAY_BIND_IP:+${GATEWAY_BIND_IP}::}18521/udp"

# create gateway-link container
CONTAINER_ID=$(docker run --name $CONTAINER_NAME --network $GATEWAY_NETWORK -p $EPHEMERAL_PORT_SPEC --cap-add NET_ADMIN --restart unless-stopped -it -e LINK_CLIENT_WG_PUBKEY=$LINK_CLIENT_WG_PUBKEY -d fractalnetworks/gateway-link:latest)
# get randomly assigned WireGuard port
WIREGUARD_PORT=$(docker port $CONTAINER_NAME 18521/udp | awk -F: 'NR==1 {print $NF}')

docker rm -f $CONTAINER_ID >/dev/null 2>&1

FIXED_PORT_SPEC="${GATEWAY_BIND_IP:+${GATEWAY_BIND_IP}:}${WIREGUARD_PORT}:18521/udp"
# create gateway-link container
CONTAINER_ID=$(docker run --name $CONTAINER_NAME --network $GATEWAY_NETWORK -p $FIXED_PORT_SPEC --cap-add NET_ADMIN --restart unless-stopped -it -e LINK_CLIENT_WG_PUBKEY=$LINK_CLIENT_WG_PUBKEY -d fractalnetworks/gateway-link:latest)
# wait briefly for entrypoint to write link0.key, then derive WireGuard pubkey
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if docker exec "$CONTAINER_NAME" sh -c '[ -s /etc/wireguard/link0.key ]' 2>/dev/null; then
        break
    fi
    sleep 0.2
done
GATEWAY_LINK_WG_PUBKEY=$(docker exec "$CONTAINER_NAME" sh -c 'wg pubkey < /etc/wireguard/link0.key')

echo "$GATEWAY_LINK_WG_PUBKEY $WIREGUARD_PORT"
