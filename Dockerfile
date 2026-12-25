FROM alpine:3.21

RUN apk add --no-cache bash coreutils findutils grep sed curl jq tzdata docker-cli docker-cli-compose postgresql-client

WORKDIR /app

COPY relocator.sh core.sh reverse.sh psql docker-entrypoint.sh /app/
RUN chmod +x /app/relocator.sh /app/core.sh /app/reverse.sh /app/psql /app/docker-entrypoint.sh

ENTRYPOINT ["/app/docker-entrypoint.sh"]
CMD ["--dry-run"]
