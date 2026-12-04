FROM alpine:3
RUN apk add --no-cache wireguard-tools nftables iproute2 musl-utils
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]
