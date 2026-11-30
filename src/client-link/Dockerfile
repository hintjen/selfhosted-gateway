FROM caddy:2.11

ARG RELEASE_TAG

RUN apk add --no-cache gettext wireguard-tools socat nginx nginx-mod-stream

COPY entrypoint.sh /usr/bin/entrypoint.sh

COPY Caddyfile.template /etc/Caddyfile.template

ENV NOTEWORTHY_ENV=$RELEASE_TAG
ENV LINK_MTU=1380

# preserve certs and keys
VOLUME /data

ENTRYPOINT [ "entrypoint.sh" ]
