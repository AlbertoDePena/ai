# Local dev stack

This project's backing services for local development: Postgres, S3 (Silo),
Redpanda + Console, Mailpit and otel-lgtm. **One stack per project** - its own
compose project, its own network, its own volumes - so the data, the containers
and the lifecycle all belong to this repo.

```bash
docker compose -f docker-compose.devstack.yml up -d      # start (idempotent)
docker compose -f docker-compose.devstack.yml ps          # what's up
docker compose -f docker-compose.devstack.yml logs -f postgres
docker compose -f docker-compose.devstack.yml down        # stop, keep data
docker compose -f docker-compose.devstack.yml down -v     # stop, DELETE this project's data
```

`down -v` wipes this project's databases, buckets and telemetry and nothing
else - no other repo on the machine is affected. Re-running `up -d` gives you an
empty stack back; re-run the project's provisioning afterwards.

> If `docker compose version` fails but `docker-compose version` works, use the
> standalone binary (`docker-compose -f ... up -d`) in every command here.

## Identity and ports

Everything that another project could collide with comes from `.env`:

| What | Value | Set by |
|---|---|---|
| Compose project | `<PROJECT_NAME>_devstack` | `PROJECT_NAME` |
| Containers | `<PROJECT_NAME>_postgres`, `_s3`, `_redpanda`, `_redpanda_console`, `_mailpit`, `_grafana` | `PROJECT_NAME` |
| Network | `<PROJECT_NAME>_devstack` | `PROJECT_NAME` |
| Volumes | `<PROJECT_NAME>_devstack_pgdata`, `_miniodata`, `_mailpitdata`, `_redpandadata`, `_lgtmdata` | `PROJECT_NAME` |
| Host ports | one lane, `+100` per lane | the `*_PORT` variables |

Published host ports are the one machine-wide resource left, so two projects
running at once need different lanes. Pick one per project and move the whole
set together - `.env.example` lists the lanes.

## Endpoints

With the default lane (`.env` as shipped):

| Service | Where | Credentials |
|---|---|---|
| Postgres | `localhost:5432` | `POSTGRES_USER` / `POSTGRES_PASSWORD` |
| S3 API (Silo) | http://localhost:9000 | `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` |
| S3 console | http://localhost:9001 | same |
| Mailpit UI | http://localhost:8025 | - |
| SMTP | `localhost:1025` | any / any |
| Kafka (Redpanda) | `localhost:19092` | - |
| Redpanda console | http://localhost:8080 | - |
| Grafana (otel-lgtm) | http://localhost:3000 | anonymous admin, no login |
| OTLP gRPC | `localhost:4317` | - |
| OTLP HTTP | http://localhost:4318 | - |

`.env`'s endpoint block already spells these out for the app to read, built
from the port variables so a lane change carries through.

## Giving the app its databases, bucket and topics

The stack starts empty apart from the `postgres` maintenance database. Create
what the app needs against the running containers - these are all idempotent,
so keep them in a setup script the project can re-run after a `down -v`:

```bash
# CREATE DATABASE has no IF NOT EXISTS; \gexec runs whatever the SELECT
# returned, which is nothing once the database is there.
docker exec -i "${PROJECT_NAME}_postgres" psql -U "$POSTGRES_USER" -d postgres <<SQL
SELECT 'CREATE DATABASE ${PROJECT_NAME}_main'
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${PROJECT_NAME}_main')\gexec
SQL

docker exec -i "${PROJECT_NAME}_s3" mc alias set local http://localhost:9000 \
  "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD"
docker exec -i "${PROJECT_NAME}_s3" mc mb --ignore-existing "local/$S3_BUCKET"

docker exec -i "${PROJECT_NAME}_redpanda" rpk topic create "$PROJECT_NAME.events"
```

Roles, a DBOS system database or a cache database belong to the
`pg-role-provisioning` skill rather than ad-hoc SQL.

Alternatively, drop the SQL in `./backing/init-db.sql` and uncomment the
`/docker-entrypoint-initdb.d` mount in the compose file. That runs on a **fresh
volume only** - which this project now owns, so it works - but a script you can
re-run is friendlier than one that only fires once.

## Apps running inside Docker

The host ports above are for processes on the host. A containerized app joins
this stack's network and uses service names, which never move with the lane:

```yaml
# the app's own compose file (its own project, so its own `name:`)
name: ${PROJECT_NAME:?set it in .env}

networks:
  devstack:
    name: ${PROJECT_NAME:?set it in .env}_devstack
    external: true          # created by the devstack file, not by this one

services:
  myapp:
    networks: [devstack]
    environment:
      DATABASE_URL: postgresql://...@postgres:5432/myapp_main
      AWS_ENDPOINT_URL: http://s3:9000
      KAFKA_BOOTSTRAP_SERVERS: redpanda:9092
      SMTP_HOST: mailpit
      OTEL_EXPORTER_OTLP_ENDPOINT: http://grafana:4317
```

| Service | In a container | On the host |
|---|---|---|
| Postgres | `postgres:5432` | `localhost:${POSTGRES_PORT}` |
| S3 (Silo) | `s3:9000` | `localhost:${S3_PORT}` |
| Redpanda | `redpanda:9092` | `localhost:${KAFKA_PORT}` |
| SMTP (Mailpit) | `mailpit:1025` | `localhost:${MAILPIT_SMTP_PORT}` |
| OTLP gRPC | `grafana:4317` | `localhost:${OTEL_OTLP_GRPC_PORT}` |

Redpanda is the asymmetric one: it advertises `redpanda:9092` on its internal
listener and `localhost:${KAFKA_PORT}` on its external one, so each client
reaches it on the listener that matches where it runs.

`external: true` means the app's compose file refuses to start until this stack
is up - the right failure, and the reason the app project needs no `depends_on`
reaching across into this one. **Adding the app to this file instead** is also
fine (one project, one network, and then `depends_on: { condition:
service_healthy }` works against the healthchecks here) - but keeping it
separate leaves this file as the part that never deploys, while the app's
compose file maps onto what does.
