# FastAPI + S3 + DBOS + Redpanda + OTel demo

A small order-processing service built from:

| Component | Role |
|---|---|
| **FastAPI** (`api`) | HTTP API + dashboard; accepts orders and enqueues them for processing |
| **Silo** | S3-compatible object storage where order blobs are written and updated; a maintained fork of open-source MinIO, same API as real S3 (from this project's dev stack) |
| **DBOS** (backed by Postgres) | Durable workflow queue - survives worker crashes and resumes from the last completed step instead of losing or reprocessing an order |
| **Redpanda** | Kafka-wire-compatible broker; an `order.processed` business event is published after each order finishes |
| **Consumer** (`consumer.py`) | DBOS Kafka consumer: `@DBOS.kafka_consumer` starts one durable workflow per `order.processed` event, which projects it into Postgres and notifies a downstream REST API |
| **Mailpit** | Local SMTP sink; the worker sends an order-confirmation email per order (swap for SES SMTP in prod) |
| **otel-lgtm** | Grafana + Loki + Tempo + Prometheus in one container; collects OTel traces/metrics/logs from all three services and keeps them across restarts |

Three long-running services, all the same shape (uvicorn + FastAPI + lifespan + `/health`):
`api` (HTTP), `worker` (DBOS queue), and `consumer` (Kafka). The last two are the two worker
flavors, and both are DBOS apps running durable workflows - the only difference is what starts
the workflow: an explicit enqueue from the API, or a Kafka message.

## Architecture

```
FastAPI (api)                         Worker (worker.py)
  |  writes order -> S3                 |
  |  enqueues workflow -----> Postgres <-- DBOS dequeues, resumes on crash
  |  (DBOSClient)              (system DB)  |
                                             |-- runs process_order_step
                                             |-- updates status -> S3
                                             |-- sends confirmation email -> Mailpit (SMTP)
                                             |-- publishes order.processed -> Redpanda
                                                                                 |
                              Consumer (consumer.py) <-- consumes order-events ---'
                                 |  @DBOS.kafka_consumer starts a workflow per message
                                 |-- save_processed_order_step --> Postgres (application DB)
                                 |-- notify_downstream_step -----> external REST API
                                 '-- workflow state ------------> Postgres (the shared system DB)
                                             ^
         API reads this read model ---------'  (GET /processed-orders, async psycopg)

All three processes export OTel traces/metrics/logs -> otel-lgtm (Tempo/Loki/Prometheus)
```

## Run it

Two compose projects live in this repo, reading one shared `.env`:

- **`docker-compose.devstack.yml`** - this project's **own** local dev stack: Postgres, Silo
  for S3, Redpanda + Console, Mailpit, otel-lgtm. Its own network, its own volumes, its own
  container names (all prefixed with `PROJECT_NAME`), so its data belongs to this repo and
  nothing else on the machine can delete it. It is generated from the `local-dev-stack`
  skill, which stays the source of truth for the backing services; if it is missing,
  generate it there rather than writing one by hand.
- **`docker-compose.yml`** - the three app processes (`api`, `worker`, `consumer`). They
  attach to the dev stack's network and address it by service name (`postgres`, `s3:9000`,
  `redpanda:9092`, `mailpit`, `grafana:4317`).

The split is deliberate: the app file is the part that maps onto what deploys (in prod the
backing services become RDS/Aurora, S3, MSK/Redpanda Cloud, SES and a collector), and the
devstack file simply has no counterpart there.

**Prerequisites:** Docker and [dbmate](https://github.com/amacneil/dbmate#installation) on
your PATH (a standalone binary - `brew install dbmate`).

> **`docker compose` vs `docker-compose`.** Compose ships either as a `docker` CLI plugin
> (`docker compose ...`, used throughout this README) or as a standalone `docker-compose`
> binary. If `docker compose version` fails on your machine but `docker-compose version`
> works, substitute `docker-compose` in every command below. (`run-local.sh` detects which
> one you have.) To get the plugin form, symlink your installed plugin into the place the
> Docker CLI looks:
> `mkdir -p ~/.docker/cli-plugins && ln -s "$(brew --prefix)/lib/docker/cli-plugins/docker-compose" ~/.docker/cli-plugins/docker-compose`

**Steps:**

1. Create your env file:
   ```bash
   cp .env.example .env   # works as shipped; set PROJECT_NAME and a port lane
   ```
   One `.env` serves both compose projects and the scripts. `PROJECT_NAME` names the compose
   projects, the containers, the network and the volumes; the `*_PORT` variables are this
   project's **port lane** - if another project's stack already holds 5432/9000/3000/8000,
   shift the whole set by +100 (see the comments in `.env.example`).
2. Start this project's dev stack, then create what the app needs inside it:
   ```bash
   ./run-local.sh infra    # docker compose -f docker-compose.devstack.yml up -d (no-op if up)
   ./setup-devstack.sh     # this project's databases, schema, bucket and topic
   ```
   `setup-devstack.sh` applies `backing/init-db.sql`, which creates both databases -
   `orders_api_main` (the application DB) and `orders_api_dbos` (the DBOS system DB, shared by
   the worker and the consumer) - plus the `crane` schema and its `search_path`; then it
   creates the `orders-bucket` bucket and the `order-events` topic. Every step is idempotent,
   so re-run it any time (`--check` reports without changing anything) - which is why it is a
   script and not a `/docker-entrypoint-initdb.d` mount, since that fires on a fresh volume
   only. That SQL is a minimal local stand-in for provisioning; real environments use the
   `pg-role-provisioning` skill. Either way the services **fail if their database is
   missing** - provisioning is a prerequisite, not an app job.
3. Apply the application-DB schema with dbmate (DBOS migrates its own system DB itself):
   ```bash
   ./migrate.sh          # runs `dbmate up` against orders_api_main (see "Migrations" below)
   ```
4. Start the app services:
   ```bash
   docker compose up -d --build
   ```

> **`external: true` means the dev stack must already be up.** If it isn't, compose stops with
> `network orders_api_devstack declared as external, but could not be found`. That is the
> intended failure - run `./run-local.sh infra` and try again. There is no `depends_on` on the
> backing services either: compose can only express that within one project, and the dev stack
> is a project of its own, so these services instead fail fast and visibly on a missing
> dependency.

> **Credentials come from `.env`.** They aren't hardcoded in either compose file - compose
> interpolates them from `.env`, which it loads automatically (no flag needed), and the same
> values both configure the dev-stack containers and authenticate the apps against them. Only
> the secrets come from there; the in-network hostnames (`postgres`, `s3`, `redpanda`, ...)
> stay literal in the app compose file, since they differ from `.env`'s host-side values
> (`localhost` and the port lane). If `.env` is missing or incomplete, compose stops with `required variable
> POSTGRES_PASSWORD is missing a value: set it in .env` rather than starting with blank
> credentials. `.env` is gitignored, so it never lands in version control.

> **Passwords in URLs must be percent-encoded.** The database URLs are URLs, so a password
> containing `@ : / ? #` breaks parsing - a bare `@` ends the userinfo early and you get a
> confusing "could not translate host name" error. `.env` keeps the raw password in
> `POSTGRES_PASSWORD` (what Postgres itself wants) and the encoded copy in
> `POSTGRES_PASSWORD_URLENC` (what the URLs use). Keep the two in sync; `.env.example` has the
> encoding table.

Everything below is on the **default port lane**; on a shifted lane add the offset (the ports
are `.env`'s `API_PORT`, `OTEL_UI_PORT`, `S3_CONSOLE_PORT`, `KAFKA_CONSOLE_PORT`,
`MAILPIT_UI_PORT`).

- **API**: http://localhost:8000/dashboard (health at http://localhost:8000/health)
- **Worker health**: http://localhost:8001/health - returns the queue it's serving, and 503 if
  it can't reach the system database or the queue isn't registered
- **Consumer health**: http://localhost:8002/health - 503 if it can't reach the system database
- **Grafana** (traces/metrics/logs, via otel-lgtm): http://localhost:3000 - no login; traces
  are in Tempo, logs in Loki, metrics in Prometheus, all pre-wired as datasources
- **Silo console** (browse the bucket): http://localhost:9001 - sign in with the
  `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` from `.env`
  (the dev stack's Silo root credentials)
- **Redpanda Console**: http://localhost:8080 (inspect the `order-events` topic to watch messages land)
- **Mailpit**: http://localhost:8025 (watch the confirmation emails the worker sends)

Submit an order from the dashboard. It goes `queued -> processing -> done` over ~8s, then the
`order.processed` event lands in Redpanda and the consumer's own DBOS workflow projects it into
`processed_orders` (visible at `GET /processed-orders`).
### Fleet metrics

Beyond the domain metrics (`orders.processed`, `orders.processing_duration_seconds`,
`orders.events_projected`), `dbos_metrics.py` exports three that describe the DBOS runtime
itself. They're named `dbos.*`, not `<entity>.*`, so re-theming the template leaves them alone.

| Prometheus name | Shape | Labels | Answers |
|---|---|---|---|
| `dbos_workflows` | gauge | `status` | How much is in flight app-wide (`PENDING`/`ENQUEUED`/`DELAYED`) - the input for autoscaling on queue depth |
| `dbos_workflows_completed` | gauge | `status`, `window` | What finished in the last 15m, by terminal status - `ERROR` climbing is the signal |
| `dbos_worker_idle_seconds` | gauge | `ever_completed`, `service_instance_id` | How long since **this** replica completed a workflow |

The first two are sampled from the system database by a scheduled DBOS workflow
(`* * * * *`, override with `DBOS_METRICS_SCHEDULE`). A schedule belongs to the *application*,
so one workflow is enqueued per tick no matter how many replicas run - correct for app-wide
counts, and the reason the third metric can't work the same way: one beat per tick proves "some
task is alive", never "every task is alive". So `dbos_worker_idle_seconds` is an observable
gauge every replica reports on every export interval. Set `DBOS__VMID` per task (ECS task id,
pod name) so `service.instance.id` tells the replicas apart - it's the same variable DBOS uses
for `executor_id`.

Alerting needs both halves, because each alone is useless - "work is waiting and this replica
has completed nothing":

```promql
dbos_worker_idle_seconds > 300
  and on() max(dbos_workflows{status="ENQUEUED"}) > 0
```

Without the second clause it fires on any idle fleet; without the first it never fires. This
covers what `/health` deliberately can't: the probe proves the process answers and can reach
the system database, not that its dequeue loop is still advancing. Probe replaces a task, alert
catches a stuck fleet.

Note the sampling workflow does **not** count toward `dbos_worker_idle_seconds` - only the
business workflows call `record_workflow_completed()`. A worker whose scheduler is fine but
whose queue has stalled is precisely the case this has to catch.

In Grafana, **Explore -> Tempo -> Search** shows the `POST /orders` request and the worker's
DBOS workflow as **one** trace, and the consumer's workflow as a second one. (Filter by
`service.name` - `order-api`, `order-worker`, `order-consumer` - to tell the services apart
within a trace.)

> **Trace continuity:** DBOS 3.x carries OTel trace context across an enqueue, which 1.14
> could not. `api.py` passes `"otel_context": get_current_otel_context()` in its
> `EnqueueOptions`; DBOS persists the W3C `traceparent` in the workflow's `attributes` column,
> so the worker's spans parent to the originating request even though they run seconds later
> in another container, and the link survives a restart or recovery. Inside a DBOS app the
> equivalent is wrapping the enqueue in `with PropagateOtelContext():`. Only trace context
> travels, not baggage, and child workflows don't inherit it automatically.
>
> The consumer's workflows are their own traces by design - a Kafka message has no ambient
> request context to continue.

### Running alongside another project

Containers, networks and volumes are all prefixed with `PROJECT_NAME`, so two projects never
collide there. **Published host ports are the exception** - they are the one machine-wide
resource - so give each project its own lane in `.env` and move the whole set together:

```
# lane 1 (+100): this project's .env
POSTGRES_PORT=5532
S3_PORT=9100
S3_CONSOLE_PORT=9101
MAILPIT_UI_PORT=8125
MAILPIT_SMTP_PORT=1125
KAFKA_PORT=19192
KAFKA_CONSOLE_PORT=8180
OTEL_UI_PORT=3100
OTEL_OTLP_GRPC_PORT=4417
OTEL_OTLP_HTTP_PORT=4418
API_PORT=8100
WORKER_PORT=8101
CONSUMER_PORT=8102
```

Nothing else changes: the host-side URLs in `.env` are built from those variables, the
in-container addresses (`postgres:5432`, `redpanda:9092`) never move, and `run-local.sh` binds
the same app ports the containers publish. `docker ps --format '{{.Names}}\t{{.Ports}}'` shows
what is already taken; Grafana's 3000 is the usual collision, often with a Node or Vite dev
server rather than another stack.

Database, bucket and topic names are per project too, but they now live in a Postgres that
belongs to this project alone, so they only have to be distinct from each other - the
`<app>_main`/`<app>_dbos` convention is about naming, not isolation.

The simplest alternative is still to `docker compose -f docker-compose.devstack.yml down` the
other project's stack while you work on this one; `down` keeps its data.

### Resetting

`./setup-devstack.sh` is idempotent and re-runnable, so recovering from a missing database is
just running it again:

```bash
./setup-devstack.sh          # recreate anything missing
./setup-devstack.sh --check  # or just look first
./migrate.sh                 # re-apply the app schema if the DB was recreated
```

To start completely clean, throw the whole dev stack away - the volumes belong to this project
alone, so nothing else on the machine is affected:

```bash
docker compose -f docker-compose.devstack.yml down -v   # deletes THIS project's data only
./run-local.sh infra
./setup-devstack.sh && ./migrate.sh
```

Or drop just the databases and bucket, leaving the stack running:

```bash
source .env
docker exec -i "${PROJECT_NAME}_postgres" psql -U "$POSTGRES_USER" -d postgres \
  -c 'DROP DATABASE IF EXISTS orders_api_main' \
  -c 'DROP DATABASE IF EXISTS orders_api_dbos'
docker exec -i "${PROJECT_NAME}_s3" mc rb --force local/orders-bucket
./setup-devstack.sh && ./migrate.sh
```

> `down -v` in the app project (`docker compose down -v`) is harmless either way - the three
> app services have no volumes of their own.

(The DBOS system database is the forgiving one - DBOS creates its own tables in it if missing.
Only the application database is strictly provisioned out of band.)

## Run locally (no containers)

You can run `api`, `worker`, and `consumer` straight on the host while the dev stack stays in
Docker - handy for a debugger, breakpoints, or `--reload`. The addressing differs from the
containers: you use the stack's **host-published ports** (this project's lane), and Redpanda in
particular flips to `localhost:$KAFKA_PORT` (its external listener) rather than the in-network
`redpanda:9092`. Those values are what `.env` holds, and `run-local.sh` sources it.

```bash
./run-local.sh infra     # start this project's dev stack (no-op if already running)
./run-local.sh api       # terminal 1: API + dashboard on :$API_PORT
./run-local.sh worker    # terminal 2: DBOS queue worker (+ /health) on :$WORKER_PORT
./run-local.sh consumer  # terminal 3: DBOS Kafka consumer (+ /health) on :$CONSUMER_PORT
```

`infra` is `docker compose -f docker-compose.devstack.yml up -d` run for you - the dev stack is
a separate compose project, so it needs the `-f`. `run-local.sh` creates the `.venv` and
installs requirements on first run, then execs the process, binding the same port the
container would publish so a shifted lane applies either way. `DEV_MODE=true` in `.env`
authenticates you as a local dev user, so no Azure vars are needed.

`.env`'s `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` default to the Silo root credentials
(`MINIO_ROOT_USER`/`MINIO_ROOT_PASSWORD`) defined just above them, so there is one copy of each
secret: the same values configure the dev-stack containers and authenticate the apps against
them.

> **Python version:** the code uses PEP 604 (`X | None`) syntax and targets the container's
> Python 3.12. It also runs on 3.9 (macOS system Python) because `kafka.py` defers annotation
> evaluation with `from __future__ import annotations`. For full parity with the container,
> create the venv with a 3.12 interpreter.

## Networking

**In containers**, the three app services attach to this project's dev-stack network
(`${PROJECT_NAME}_devstack`, declared `external: true`) and reach it by service-name DNS:

| Service | In container (dev-stack network) | On the host (`.env`) |
|---|---|---|
| Postgres | `postgres:5432` | `localhost:${POSTGRES_PORT}` |
| S3 (Silo) | `s3:9000` | `localhost:${S3_PORT}` |
| Redpanda | `redpanda:9092` | `localhost:${KAFKA_PORT}` |
| SMTP (Mailpit) | `mailpit:1025` | `localhost:${MAILPIT_SMTP_PORT}` |
| OTLP gRPC (otel-lgtm) | `grafana:4317` | `localhost:${OTEL_OTLP_GRPC_PORT}` |
| Grafana UI | `grafana:3000` | `localhost:${OTEL_UI_PORT}` |

The left column is the dev stack's **service** names - identical in every project scaffolded
this way, and unaffected by the port lane. Only the *container* names carry the project prefix
(`${PROJECT_NAME}_postgres`, and so on), which is what `docker exec` and `setup-devstack.sh`
use. The network is `${PROJECT_NAME}_devstack`, created by `docker-compose.devstack.yml`.

Two databases live on the same Postgres host above - different databases, not different
servers: the application DB (`orders_api_main`) and the DBOS system DB (`orders_api_dbos`), which the
worker and the consumer share. The names follow the `pg-role-provisioning` convention
(`<app>_main`, `<app>_cache`, `<app>_dbos`); this stack has no cache, so it uses two of the three.
See "Why one DBOS system database" below.

Redpanda is the one that isn't symmetric. **In a container** it must be reached on-network at
`redpanda:9092` - it advertises its internal listener as `redpanda:9092`, resolvable only for
containers on that network. **On the host** you use `localhost:$KAFKA_PORT` (19092 on the
default lane) - its external listener advertises exactly that, which resolves from the host but
is unreachable from inside another container. That makes `KAFKA_PORT` more than a port mapping:
`docker-compose.devstack.yml` feeds it to `--advertise-kafka-addr`, so changing the lane
changes what host clients are told to connect to. Everything else is just the service name vs.
its host-published port.

## How it works

### Object storage (S3 via Silo)

`s3.py` centralizes the boto3/aioboto3 client config. Locally it points at **Silo** - an
S3-compatible object storage server, maintained by the [Pigsty](https://silo.pgsty.com/)
project as a community fork of the open-source MinIO server, which exists because MinIO ended
community distribution of its own images. Silo's stated rule is *"the product and its delivery
surfaces are renamed; the protocol and your data are not"*: the S3 API, the `MINIO_*`
environment variables, the `minio_*` metrics and `x-minio-*` headers, and the on-disk format
all stay as they were. In practice that means none of the app code knows the difference, and an
existing MinIO data directory can be used as-is.

**To move to prod S3**: unset `S3_ENDPOINT_URL` and the
`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` env vars (let the Fargate task's IAM role supply
credentials), and set `S3_FORCE_PATH_STYLE=false`. No code changes.

**Credentials.** `.env`'s AWS keys default to `MINIO_ROOT_USER`/`MINIO_ROOT_PASSWORD`, which
are what the Silo container is started with - one copy of the secret, used from both ends.
Silo validates their length at startup and exits with
`MINIO_ROOT_USER length should be at least 3, and MINIO_ROOT_PASSWORD length at least 8
characters` if they're too short - so `test`/`test` won't do.

**Browsing blobs.** Silo keeps MinIO's web console: http://localhost:9001 (or `$S3_CONSOLE_PORT`
on a shifted lane), signing in with those same credentials. The `mc` CLI also ships inside the
image, in the dev stack's `s3` service - `${PROJECT_NAME}_s3` as a container:

```bash
source .env
docker exec -i "${PROJECT_NAME}_s3" mc alias set local http://localhost:9000 "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY"
docker exec -i "${PROJECT_NAME}_s3" mc ls --recursive local/orders-bucket
docker exec -i "${PROJECT_NAME}_s3" mc cat local/orders-bucket/orders/<id>.json
```

(`localhost:9000` inside that container is Silo itself on its in-container port, never the
host's `S3_PORT`.)

**The bucket** is created by `./setup-devstack.sh` with `mc mb --ignore-existing` inside that
same container, not by the app at startup. Nothing gates the app services on it existing; run
the setup script before the first order.

**Blobs persist.** Silo writes to a real filesystem, so the dev stack's
`${PROJECT_NAME}_devstack_miniodata` volume keeps objects across container restarts and
`down` / `up` cycles. `docker compose -f docker-compose.devstack.yml down -v` clears them -
this project's only - or drop just the bucket with
`docker exec -i "${PROJECT_NAME}_s3" mc rb --force local/orders-bucket`.

> **The image is pinned** to a dated release (`pgsty/silo:RELEASE.2026-09-16T00-00-00Z`) rather
> than `:latest`. Object-storage tags have moved under us twice already - `minio/minio` and
> `minio/mc` were withdrawn from Docker Hub entirely, and `localstack/localstack:latest` now
> refuses to start without a license token - so it is nailed down in
> `docker-compose.devstack.yml`. It also uses the plain tag, **not** `-distroless`: that
> variant drops the `mc` and `sh` that its healthcheck and `setup-devstack.sh` rely on.

### Durable workflow queue (DBOS)

- **`api.py`** uses `DBOSClient(system_database_url=...)` to enqueue the
  `process_order_workflow` by name onto the `orders_queue` queue - this writes directly into
  Postgres. The client is constructed with just the system-database URL; it coordinates with
  the worker purely through that shared database and the queue name. The API process never
  launches DBOS itself or defines the workflow; it just needs the name.
- **`workflows.py`** defines the actual workflow (`@DBOS.workflow()`) and its step
  (`@DBOS.step()`). This is only imported by the worker.
- **`worker.py`** is a FastAPI app with the same shape as the API (uvicorn + lifespan +
  `/health`), so it builds, deploys, health-checks, and shuts down identically. Its lifespan
  calls `DBOS.launch()` and then `await DBOS.register_queue_async(QUEUE_NAME)` - queues live in
  the system database in DBOS 3.x, so they are registered *after* launch (2.x's
  `Queue(QUEUE_NAME)` constructor, which had to run before it, was removed in 3.0). The
  `_async` variant is required in a lifespan: the synchronous one raises `RuntimeError` when an
  event loop is running. DBOS's own background threads then dequeue and execute workflows while
  uvicorn keeps the process alive and serves the health endpoint. `consumer.py` (below) uses
  this same shape for a Kafka consumer instead - the poller is attached in lifespan startup and
  stopped on shutdown.

  **Why a web service at all,** when a DBOS worker needs no HTTP port: it gives the
  orchestrator something to probe, so a *wedged* task (alive, no longer dequeuing) gets
  replaced and not just a crashed one - and it needs no load balancer to do it, since an ECS
  container `healthCheck` runs its command inside the task against `localhost`. It also keeps all three services
  on one Dockerfile/task-definition/probe/deploy shape, and leaves SIGTERM and PID-1 handling
  to uvicorn. See `CLAUDE.md` -> "Why the workers are web services too" for the full argument,
  including why both workers' `/health` assert something real instead of returning a static
  200.

The durability property: if the worker crashes mid-step, DBOS's Postgres-backed state means
the workflow resumes from its last completed step on restart, rather than the message becoming
invisible/lost or needing a manual DLQ/redrive policy. You get this just by using
`@DBOS.step()`.

Scale the worker independently by running more replicas of the `worker` service - DBOS
coordinates dequeuing across all of them via Postgres.

### Business events (Redpanda)

`kafka.py` publishes an `order.processed` event to the `order-events` topic after the DBOS
step finishes, using `confluent-kafka` (works unchanged against any Kafka-wire-compatible
broker). **To point at a different cluster**: change `KAFKA_BOOTSTRAP_SERVERS`. If the cluster
needs TLS/SASL, add the relevant `security.protocol`/`sasl.*` keys to the `Producer(...)`
config dict in `get_producer()`.

Delivery is synchronous: after `produce()` we `flush()` and **raise if any event is still
undelivered** when the timeout hits. That failure propagates out of the DBOS step, so DBOS
retries it - giving at-least-once delivery instead of silently dropping the event when the
broker is slow or down. Flushing per event is fine at this volume (one event per workflow);
for a high-throughput producer you'd `poll()` periodically and `flush()` only on shutdown.

### Confirmation email (SMTP / Mailpit)

`smtp.py` sends a plaintext order-confirmation email over SMTP. The worker calls it from
`send_confirmation_email_step`, a dedicated `@DBOS.step()` after `process_order_step`: because
DBOS records a step's success in Postgres, a workflow replay (crash + recovery) won't resend an
email that already went out, and a transient SMTP failure is retried rather than dropped.

Locally it points at the **Mailpit** container (SMTP `:1025`, web UI http://localhost:8025),
which captures mail instead of delivering it - no auth or TLS. **For prod**, point
`SMTP_HOST`/`SMTP_PORT` at Amazon SES's SMTP endpoint (or any relay), set
`SMTP_USERNAME`/`SMTP_PASSWORD` (SES SMTP credentials) and `SMTP_USE_TLS=true` - the code path
is identical, Mailpit and SES both just speak SMTP. (The module is named `smtp.py`, not
`email.py`, so it doesn't shadow the stdlib `email` package that `smtplib` relies on.)

### Kafka consumer as a DBOS workflow (`consumer.py`)

`consumer.py` is the other worker flavor: instead of a DBOS queue the API enqueues onto, it's
driven by the `order-events` topic. Structurally it is the same thing as `worker.py` - a DBOS
app with the usual uvicorn + lifespan + `/health` shape - because the consuming is a decorator,
not a loop:

```python
# consumer_workflows.py
@DBOS.kafka_consumer(consumer_config(KAFKA_CONSUMER_GROUP), [KAFKA_TOPIC], ordering="none")
@DBOS.workflow()
def process_order_event_workflow(msg: KafkaMessage) -> None:
    event = json.loads(msg.value)
    save_processed_order_step(event["order_id"], event["item"], event["quantity"])
    notify_downstream_step(event["order_id"], event["item"], event["quantity"])
```

`@DBOS.kafka_consumer` must be the **outer** decorator - what it enqueues is the registered
workflow underneath it - and the workflow takes exactly one `KafkaMessage`. DBOS owns the poll
thread (started by `DBOS.launch()`, stopped by `DBOS.destroy()`), so there's no hand-rolled
consume loop, stop event, or background thread in `consumer.py` anymore.

The workflow does the two things a consumer usually wants to do with an event, one step each:

- **`save_processed_order_step`** - upserts into `processed_orders` in the application DB via
  `appdb.py`. This is **a different database from either DBOS system DB**, so the application's
  own data and DBOS's internal workflow tables never share a schema.
- **`notify_downstream_step`** - POSTs the event to an external REST API via `restapi.py`.
  `retries_allowed=True` with exponential backoff (1s, 2s, 4s), because a network call is the
  classic transient failure. Unset `EXTERNAL_API_URL` (the default) and the step logs and
  returns, so the stack boots with no downstream service wired up.

Add steps for whatever else an event should trigger. Each step's completion is recorded in
Postgres, so a crash between two steps resumes at the second one instead of redoing the first -
the DB write isn't repeated just because the API call failed.

#### Delivery semantics: exactly-once processing, for free

The old version of this service disabled Kafka auto-commit and committed the offset by hand
after each DB write, with an idempotent upsert to make replays harmless. None of that is here
anymore, because DBOS gives a stronger property more cheaply.

DBOS derives each workflow's ID deterministically from the message's coordinates:

```
kafka-unique-id-<topic>-<partition>-<group.id>-<offset>
```

Enqueueing a workflow ID that already exists is an upsert, not a second workflow. So a
redelivered message - consumer rebalance, restart, at-least-once broker - enqueues an ID DBOS
has already seen and **does not re-run the handler**. That's exactly-once *processing* on top
of at-least-once *delivery*, with no offset bookkeeping in our code.

Two consequences worth knowing:

- **Don't disable auto-commit.** DBOS stores the offset itself, only once the workflow is
  durably enqueued, and relies on Kafka's auto-commit to flush it - so a commit can never
  outrun durable state. Turning auto-commit off would stall offsets entirely; 3.x overrides
  the setting with a warning rather than let that happen, and forces
  `enable.auto.offset.store=False` for the same reason. Durability doesn't rest on the offset
  anyway: the poll loop writes the enqueue to Postgres before moving on. (`kafka.py`'s
  `consumer_config()` spells this out.)
- **The consumer group id is part of the dedup key.** Changing `KAFKA_CONSUMER_GROUP`
  re-processes the topic under fresh workflow IDs. That's the deliberate way to replay a
  topic - and the reason `save_processed_order_step` keeps its `ON CONFLICT DO NOTHING`.

A message that can never be handled (bad JSON, a permanent 400 downstream) fails its workflow
and is left in the system DB with status `ERROR` - an inspectable dead letter you can query or
replay with the DBOS CLI - while the consumer moves on instead of spinning on one offset.

`ordering="none"` lets workflows for different messages run concurrently, which is what you want
for an idempotent projection. DBOS 3.x replaced 2.x's `in_order` boolean with three modes, set
via `KAFKA_ORDERING` in `consumer_workflows.py`:

| `ordering` | Behaviour |
|---|---|
| `"none"` (default here) | No ordering; messages processed concurrently. The only mode that accepts a custom `queue_name`. |
| `"partition"` | Ordered within each Kafka partition, parallel across partitions - usually what you want when order matters, since Kafka only guarantees per-partition order anyway. |
| `"topic"` | Strictly ordered across the whole topic (closest to 2.x `in_order=True`). Correct when later events overwrite earlier ones for a key that isn't the partition key; no parallelism. |

Ordered modes share an internal partitioned queue, which is why they can't be combined with a
custom queue. Either way, scale out by running more `consumer` replicas: they share one Kafka
consumer group, so Kafka splits the topic's partitions across them.

#### Why one DBOS system database

The worker and the consumer are **one DBOS app running as two processes**: same `APP_NAME`, same
`application_version`, same `DBOS_DATABASE_URL` (`orders_api_dbos`). That is DBOS's normal
horizontal-scaling shape - several processes of one app sharing its system database, each
picking up whatever work is pending.

Sharing comes with one rule, and it is not optional:

> **Every process must import every workflow module.**

Two mechanisms hand a process work it did not start:

- **Startup recovery** selects pending workflows by `(executor_id, application_version)`.
  `executor_id` defaults to `"local"` in every process that doesn't set `DBOS__VMID`, so both
  services match the same rows.
- **The internal queue.** `@DBOS.kafka_consumer` doesn't run the workflow inline; it *enqueues*
  it onto DBOS's internal queue (or the shared partitioned queue when `ordering` is
  `"partition"`/`"topic"`), and every process
  polls the internal queue.

A process that dequeues or recovers a workflow it never registered fails it with *"... is not a
registered workflow function"*. So `worker.py` and `consumer.py` both import **both**
`workflows.py` and `consumer_workflows.py`. Cross-importing them is the requirement here, not
the hazard.

What stays exclusive is the **Kafka poller**, and that is why `consumer_workflows.py` does not
stack `@DBOS.kafka_consumer` on its workflow the way DBOS's docs show. That decorator registers
a poll thread in whichever process imports the module, so stacking it would make the worker a
second Kafka consumer merely for registering the workflow. `consumer.py` instead applies it at
startup - `DBOS.kafka_consumer(...)(process_order_event_workflow)`, the identical call the
decorator makes - so exactly one process polls the topic while both can run the workflows those
messages produce.

Only the queue-driven side is still asymmetric by registration: `worker.py` instantiates
`DBOS.register_queue_async(QUEUE_NAME)`, and a process only polls queues it registered itself, so `orders_queue`
work runs on the worker. The consumer can still *recover* such a workflow after a crash, which
is exactly why it registers the function.

#### Reading the read model from the API (sync vs async pools)

The API exposes that table at `GET /processed-orders` and `GET /processed-orders/{order_id}` -
a small CQRS-style split: `/orders` reads the source of truth (JSON in S3), `/processed-orders`
reads the Postgres projection the consumer builds. So `appdb.py` is used by two callers with
different concurrency models, and offers a pool for each:

- the **consumer** uses the **sync** `ConnectionPool` - its DBOS steps run on DBOS's own
  background threads, where blocking DB calls are fine;
- the **API** uses the **async** `AsyncConnectionPool` - its endpoints run on the asyncio event
  loop, where a blocking call would stall every concurrent request, so DB access must be
  awaited. psycopg 3 is async-native, so this is the same driver, not a new dependency.

Each process opens only the pool it uses (the API in its lifespan startup, the consumer lazily
on its step threads); a pool is never shared across the sync/async boundary. This is the pattern to copy
whenever an async endpoint needs the database - reach for the async pool, not `to_thread` over
the sync one.

### Database migrations (dbmate)

The application-DB schema is **not** created by the apps - it's applied out of band by
[dbmate](https://github.com/amacneil/dbmate), so schema changes are reviewed, versioned, and
run once rather than raced by three services on startup. Migrations live in `db/migrations/`
(plain SQL with `-- migrate:up` / `-- migrate:down`), and `./migrate.sh` wraps dbmate:

```bash
./migrate.sh              # apply pending migrations (dbmate up)
./migrate.sh status       # show applied/pending
./migrate.sh down         # roll back the latest
./migrate.sh new add_xyz  # scaffold db/migrations/<timestamp>_add_xyz.sql
```

`migrate.sh` sources `.env`, points dbmate at `APP_DATABASE_URL` (normalizing the scheme and
forcing `sslmode=disable` for local Postgres), and tracks applied migrations in a
`schema_migrations` table in `orders_api_main`. It targets **only** the application DB - DBOS still
migrates its own system DB internally on `DBOS.launch()`. Run it after the databases are
provisioned and before starting the services.

### Shutdown & lifecycle

All three processes shut down cleanly on `SIGTERM`/`SIGINT` (what `docker stop`, ECS, and K8s
send):

- **`api`** - uvicorn catches the signal and runs the FastAPI `lifespan` shutdown, which calls
  `dbos_client.destroy()`.
- **`worker`** - same mechanism: uvicorn runs its `lifespan` shutdown, which drains in-flight
  workflows with `DBOS.destroy(workflow_completion_timeout_sec=12)` (stops dequeuing new work,
  waits for active workflows to finish and persist, then closes the DB) and flushes the Kafka
  producer (`close_producer()`). Letting uvicorn own the signals is why the worker no longer
  needs the hand-rolled `signal`/`threading` handling it used to carry - DBOS doesn't install
  signal handlers when embedded, but uvicorn does.
- **`consumer`** - same mechanism as the worker now that it's a DBOS app: `DBOS.destroy(...)`
  stops the Kafka poller first (no new messages are picked up), drains in-flight workflows, then
  closes the system DB. Its `lifespan` then releases the httpx client and the app-DB pool.

`docker-compose.yml` sets `stop_grace_period: 20s` on all three services so this cleanup isn't
cut off by Docker's default 10s SIGTERM→SIGKILL window. Even on a hard kill, no work is lost:
DBOS's Postgres-backed state resumes any in-flight workflow from its last completed step on
restart.

### Build note: `setuptools` pin

`requirements.txt` pins `setuptools<81`. The `python:3.12-slim` base image ships without
`setuptools`, and `opentelemetry-instrumentation` still imports `pkg_resources`, which
`setuptools` provides - but only through version 80. setuptools 81 removed the bundled
`pkg_resources` module, so an unpinned install crashes the containers at import time with
`ModuleNotFoundError: No module named 'pkg_resources'`.

## Azure AD auth

Flip `DEV_MODE=false` on the `api` service in `docker-compose.yml` and provide
`AZURE_TENANT_ID`/`AZURE_CLIENT_ID` (add them to `.env`, same as the other secrets). With
`DEV_MODE=true` (the default), requests are authenticated as a local dev user.

## Moving to Fargate / prod

| Env var | Local (the dev stack + `.env`) | Prod |
|---|---|---|
| `S3_ENDPOINT_URL` | `http://s3:9000` | unset (real AWS) |
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | `s3_admin` / `minioadmin` (the dev stack's Silo root creds) | unset (use IAM role) |
| `S3_FORCE_PATH_STYLE` | `true` | `false` |
| `DBOS_DATABASE_URL` (worker + consumer + api) | `postgres:5432/orders_api_dbos` | your RDS/Aurora Postgres instance - the **same** database for all three |
| `APP_DATABASE_URL` (consumer + api) | `postgres:5432/orders_api_main` | your RDS/Aurora Postgres instance |
| `KAFKA_BOOTSTRAP_SERVERS` | `redpanda:9092` | your real Redpanda cluster's brokers |
| `SMTP_HOST` / `SMTP_PORT` (worker) | `mailpit` / `1025` | SES SMTP endpoint (e.g. `email-smtp.us-east-1.amazonaws.com` / `587`) |
| `SMTP_USERNAME` / `SMTP_PASSWORD` / `SMTP_USE_TLS` (worker) | unset / unset / `false` | SES SMTP credentials / `true` |
| `EXTERNAL_API_URL` / `EXTERNAL_API_TOKEN` (consumer) | unset (step skipped) | your downstream REST API + its token |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://grafana:4317` | your ADOT sidecar or collector |

Each of `api`, `worker`, and `consumer` maps to its own ECS task definition/service.
