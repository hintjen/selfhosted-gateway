FROM alpine:3.24
RUN apk add --no-cache openssh-server bash docker-cli curl openssl
RUN ssh-keygen -A

COPY gateway-sim-key.pub /root/.ssh/authorized_keys

ENTRYPOINT [ "/usr/sbin/sshd", "-D", "-e" ]
