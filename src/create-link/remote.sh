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
# get gateway-link WireGuard pubkey
GATEWAY_LINK_WG_PUBKEY=$(docker exec $CONTAINER_NAME bash -c 'cat /etc/wireguard/link0.key |wg pubkey')
# get randomly assigned WireGuard port
#WIREGUARD_PORT=$(docker port $CONTAINER_NAME 18521/udp| head -n 1| sed "s/0\.0\.0\.0://")

echo "$GATEWAY_LINK_WG_PUBKEY $WIREGUARD_PORT"
