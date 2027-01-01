FROM alpine:3.21
RUN apk add --no-cache bash curl jq tar gzip bzip2 xz coreutils findutils
COPY sync.sh /usr/local/bin/sync.sh
RUN chmod +x /usr/local/bin/sync.sh
ENTRYPOINT ["/usr/local/bin/sync.sh"]
