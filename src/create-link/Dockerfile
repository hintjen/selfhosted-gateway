FROM alpine:3.24

RUN apk add --no-cache gettext openssh-client wireguard-tools

COPY . /code

WORKDIR /code

# save created snippet variables to `/workdir/subdomain-domain-tld.env`
VOLUME /workdir

ENTRYPOINT ["/code/entrypoint.sh"]
