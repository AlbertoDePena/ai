---
name: local-dev-stack
description: Scaffold a project's OWN local development stack as a docker-compose project - Postgres 17, Silo (S3-compatible object storage, the maintained MinIO fork), Redpanda + Console (Kafka), Mailpit (SMTP + web UI), and otel-lgtm (Grafana + Loki + Tempo + Prometheus for OTLP traces/logs/metrics) - with its own network, its own volumes and its own container names, so each repo keeps its own state and two projects run side by side on different port lanes. Use whenever the user wants local backing services, says "set up docker compose", "add the dev stack", "I need Postgres and Kafka locally", "spin up the local containers", "add S3/MinIO locally", "add a local SMTP server", "add Grafana/OTel locally", or needs a new app wired to Postgres/S3/Kafka/SMTP/OTel for development. Also use to move a project off a machine-wide shared stack onto its own, or to re-point a stack onto a free port lane when two projects collide. Do NOT use for production/deployment compose files or for Dockerfiles that build the app itself.
---

# Per-project local dev stack

Each project gets **its own** stack: its own compose project, its own Docker
network, its own volumes, its own container names. Nothing is shared between
repos, so a project's data, containers and lifecycle belong to that project -
`down -v` in one repo cannot touch another's.

Files in `template/`: `docker-compose.devstack.yml`, `.env.example`,
`README.md`. They go at the **repo root**, next to the app's own
`docker-compose.yml` if it has one, so both compose projects read the same
single `.env`.

## What the stack contains

| Service | Container | Default host ports |
|---|---|---|
| Postgres 17-alpine, persisted | `<PROJECT_NAME>_postgres` | 5432 |
| Silo - S3-compatible object storage | `<PROJECT_NAME>_s3` | 9000 API, 9001 console |
| Redpanda (Kafka-compatible) | `<PROJECT_NAME>_redpanda` | 19092 |
| Redpanda Console | `<PROJECT_NAME>_redpanda_console` | 8080 |
| Mailpit - SMTP sink + web UI | `<PROJECT_NAME>_mailpit` | 1025 SMTP, 8025 UI |
| otel-lgtm - Grafana/Loki/Tempo/Prometheus, persisted | `<PROJECT_NAME>_grafana` | 3000 UI, 4317 OTLP gRPC, 4318 OTLP HTTP |

**Service** names stay plain (`postgres`, `s3`, `redpanda`, `mailpit`,
`grafana`) - that is what containers on the network resolve, and it is
identical in every project. Only the *container* names, the network, the
volumes and the host ports carry the project's identity.

Postgres, Silo and Redpanda have healthchecks, so an app service added to this
same compose project can use `depends_on: { condition: service_healthy }`.

## Steps

1. **Confirm the repo root.** The two compose files and `.env` live side by
   side there. If a `docker-compose.devstack.yml` already exists, read it first
   and merge rather than overwrite - report what you are changing before you
   change it.

2. **Pick which services to include.** Ask the user, offering all six as the
   default. Delete the blocks they don't want along with the matching volume,
   `.env` variables and README rows. Don't leave commented-out services behind.
   `redpanda-console` goes only where `redpanda` goes.

3. **Pick `PROJECT_NAME`.** The repo directory name, lowercased, `-` → `_`
   (compose project and container names dislike spaces and dots). Confirm it if
   the directory name is generic (`app`, `src`, `poc`). It is the only identity
   knob: compose project `<PROJECT_NAME>_devstack`, containers
   `<PROJECT_NAME>_postgres`…, network `<PROJECT_NAME>_devstack`, volumes
   `<PROJECT_NAME>_devstack_pgdata`….

4. **Pick a port lane.** Run `docker ps --format '{{.Names}}\t{{.Ports}}'`. If
   another project's stack already holds the defaults, shift this one to a free
   lane (`+100` per lane: Postgres 5532, S3 9100/9101, Mailpit 8125/1125, Kafka
   19192/8180, otel-lgtm 3100/4417/4418) and say which lane you chose. Move the
   whole set together. Grafana's 3000 collides most often - a Node or Vite dev
   server holds it just as happily - so check that one even when no other stack
   is running. Lanes live only in `.env`; the compose file hard-codes no host
   port.

5. **Write the files** into the repo root: `docker-compose.devstack.yml`,
   `.env.example`, the README content (merge it into the repo's own README if it
   has one rather than dropping a second file), and a `.env` copied from
   `.env.example` with `PROJECT_NAME`, the lane and the credentials filled in.

6. **Create what the app needs inside the stack** - its database, its bucket,
   its topics. Put those commands in a re-runnable setup script (the README has
   the idempotent forms) rather than running them by hand, so they survive a
   `down -v`. If the project needs roles, a DBOS system database or a cache
   database, hand off to the `pg-role-provisioning` skill for the SQL instead of
   inventing it here. The `/docker-entrypoint-initdb.d` mount is the other
   option and is commented out in the template - it fires on a fresh volume
   only, so uncomment it only if `./backing` exists and the user wants
   first-boot-only behaviour.

7. **Write the app's config.** Host-side endpoints come from `.env`'s endpoint
   block (built from the port variables, so a lane change carries through). A
   containerized app instead joins `<PROJECT_NAME>_devstack` as an external
   network and uses the service names - README "Apps running inside Docker" has
   the compose snippet. `OTEL_SERVICE_NAME` is required per service.

8. **Git hygiene.** `.env` goes in `.gitignore`; `.env.example` stays tracked.
   Never commit real credentials.

9. **Verify.** `docker compose -f docker-compose.devstack.yml config -q`
   (catches unset variables and syntax), then `up -d` and `ps`. If the user
   would rather not start containers, stop after `config -q` and say so.

10. **Report** the endpoint table with the real ports substituted.

## Substitution

There is **none**. Every `${...}` in `docker-compose.devstack.yml` is a compose
interpolation resolved from `.env` at runtime - leave them all alone and set the
values in `.env` instead. In `README.md` the `${PORT}`/`${PROJECT_NAME}`
references are documentation, so substitute the real values there.

## Moving off a machine-wide shared stack

An earlier version of this skill put one stack in `~/Developer/docker` and had
every repo share it. To move a repo onto its own: dump anything worth keeping
(`pg_dump` the app's databases, `mc cp --recursive` its bucket), scaffold as
above with a free port lane, re-create the databases/bucket/topics, restore, and
re-point the app's `.env`. Only once **every** repo has moved is the shared
stack's `docker-compose down -v` safe - it holds every repo's data.

## Notes

- **One stack per project is the trade.** Each project pays for its own
  Postgres/Redpanda/Grafana containers (RAM, and a second copy of each image) and
  must claim its own port lane; in exchange its data cannot be destroyed by
  another repo's reset, its stack can be thrown away and rebuilt in isolation,
  its network carries only its own services, and the compose file in the repo
  describes the whole world the app runs in. Keep stacks stopped when not in use
  (`down` keeps data) rather than reaching back for a shared one.
- **`down -v` is per project now** and deletes only that project's databases,
  buckets and telemetry. It is still destructive - confirm with the user - but
  no longer machine-wide.
- **Volumes are namespaced** by the compose project name, so two projects never
  share data even though both declare a volume called `pgdata`.
- **Container names are prefixed** with `PROJECT_NAME`, which makes
  `docker exec -i <project>_postgres psql …` predictable for setup scripts while
  still never colliding with a sibling project. Keep the prefix; a bare
  `container_name: postgres` is what forces a machine into one shared stack.
- **Host ports are the only shared resource left.** They apply to processes on
  the host only; containers on the stack's network use the in-container ports,
  which never move with the lane. Redpanda's `--advertise-kafka-addr` carries
  both, and its external listener advertises `localhost:${KAFKA_PORT}` - so
  changing `KAFKA_PORT` changes what host clients connect to, not just a port
  mapping.
- **Silo, not MinIO or LocalStack.** MinIO's public images are gone
  (`minio/minio` and `minio/mc` 404 on Docker Hub; quay.io requires auth) and
  LocalStack's current images are licence-gated (exit 55 without
  `LOCALSTACK_AUTH_TOKEN`) with in-memory-only community S3. `pgsty/silo` is the
  maintained MinIO fork: same S3 API, same `MINIO_*` env vars, same on-disk
  format, free under AGPLv3, keeps the console, ships `mc`. The compose file
  carries this rationale in comments - keep it, it is what stops the next person
  reintroducing MinIO.
- **Silo stays pinned** to a dated release. Object-storage tags have moved twice
  already; `:latest` is the same bet a third time. Use the plain tag, not
  `-distroless` (no `mc`, no `sh`).
- **otel-lgtm, not the Aspire dashboard.** The Aspire dashboard is lighter but
  only *displays* telemetry: a bounded in-memory buffer, no query language, no
  dashboards, nothing kept across a restart. `grafana/otel-lgtm` is one
  container carrying Grafana, Loki, Tempo, Prometheus and Pyroscope with the
  datasources pre-wired, persists to a volume, and answers PromQL/LogQL/TraceQL.
  The single `/data` mount covers all five backends.
- **Both OTLP ports are published** because SDKs disagree on transport: .NET and
  Go default to gRPC (4317), while Pydantic Logfire and the DBOS Python SDK
  export OTLP/HTTP only (4318) with no protocol switch. Apps using those need
  `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf` and the 4318 endpoint. Each
  service still needs its own `OTEL_SERVICE_NAME` - a project's processes share
  one Grafana, and that name is what keeps their traces apart.
- **Adding the app to this compose file is fine** (one project, one network) -
  give it `depends_on` with `service_healthy` and point it at the service names.
  Keeping the app in its own `docker-compose.yml` that joins
  `<PROJECT_NAME>_devstack` as `external: true` is the other shape: it leaves
  the app's compose file as the part that maps onto what deploys, at the cost of
  `depends_on` not reaching across projects (`external: true` makes compose
  refuse to start without the stack, which is the right failure).
- **This skill is the source of truth for the backing services.** A scaffold
  that also produces app services should *generate* its
  `docker-compose.devstack.yml` from this template and record its deltas, rather
  than carrying a forked copy that has to be kept in sync. One project gets one
  stack: if a repo already has a devstack file, update it in place - never add a
  second.
