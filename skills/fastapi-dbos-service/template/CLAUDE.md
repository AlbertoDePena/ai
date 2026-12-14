# CLAUDE.md

Conventions for this project (a FastAPI + DBOS + Kafka + Postgres + S3 + OTel
order-processing template). Follow these when editing or extending it.

## Services

Three long-running services, each a uvicorn + FastAPI app with a `lifespan` and
a `/health` endpoint, so they build, deploy, health-check, and shut down
identically:

- `api.py` (`api`, :8000) - HTTP API + dashboard; enqueues work, reads models.
- `worker.py` (`worker`, :8001) - DBOS queue worker; runs the durable workflow.
- `consumer.py` (`consumer`, :8002) - DBOS Kafka consumer; one workflow per event.

`worker` and `consumer` are the two "worker flavors". **Both are DBOS apps running
durable workflows**; only the trigger differs - the worker dequeues what the API
enqueued, the consumer is driven by `DBOS.kafka_consumer`. New long-running
services should copy this shape (lifespan owns startup/shutdown; `/health` for
probes), and reach for a DBOS workflow rather than a hand-rolled poll loop.

### Why the workers are web services too

A DBOS worker needs no HTTP port to do its job, so wrapping it in uvicorn +
FastAPI instead of a bare `signal` + `threading.Event` runner looks like dead
weight. Keep it anyway:

1. **It is what lets the orchestrator replace a *wedged* task, not just a
   crashed one.** ECS/Kubernetes restart a process that exits; a worker that is
   alive but no longer dequeuing is the failure a probe exists to catch, and a
   probe needs something to probe. This costs no load balancer: an ECS
   container `healthCheck` runs its command *inside* the task, and under
   `awsvpc` every container in the task shares a network namespace, so
   `localhost` resolves. ALBs, target groups and listeners are only for
   services that receive traffic - which a queue worker does not. Reuse the
   urllib one-liner from `docker-compose.yml`'s healthchecks rather than
   `curl -f ...`: `python:3.12-slim` ships no curl. Give `startPeriod` room for
   DBOS's launch-time schema check.
2. **One shape across all three services** - one Dockerfile pattern, one task
   definition skeleton, one probe config, one deploy pipeline. In a fleet that
   uniformity outweighs the handful of dependencies it costs.

Also: uvicorn owns SIGTERM and PID-1 behaviour, which a bare runner makes your
problem.

**A probe is only worth having if it checks something real.** `/health`
returning a hardcoded `{"status": "ok"}` is a *false green*: it proves uvicorn
answers, not that DBOS is working. So:

- `worker.py` reads its queue row back (system DB reachable + queue registered).
- `consumer.py` runs a `limit=1` system-DB query.
- `api.py` keeps the static 200 on purpose - its probe answers "can this task
  serve traffic", and a 200 genuinely answers that.

Neither worker probe can prove the dequeue loop or the Kafka poller is still
advancing - no public API exposes that. Cover it with alerts on a liveness
metric (time since the last completed workflow) and on consumer-group lag. The
probe replaces a task; the metric catches a stuck fleet.

The one case for dropping FastAPI from a worker: you have decided orchestrator
health checks are not part of its story and will rely on metric alerting only.
That is a deliberate operational choice, not a default.

Every process imports **every** workflow module (`workflows.py`,
`consumer_workflows.py`, `dbos_metrics.py`) - they are one DBOS app sharing one
system database, so either process can be handed work the other started (see
"Databases"). What stays per-process is the *trigger*: the worker applies the
queue and schedule registrations, the consumer attaches the Kafka poller.

## Module naming: name for the tech, not the role

`s3.py`, `kafka.py`, `smtp.py`, `appdb.py`, `restapi.py`, `azure_auth.py` - each
wraps the concrete dependency it talks to. Avoid role names like
`storage.py`/`events.py`. Don't shadow stdlib/3rd-party modules: it's `smtp.py`
(not `email.py`), `restapi.py` (not `http.py`), and the local `kafka.py` coexists
with `confluent_kafka`.

## Async rule

Never block the asyncio event loop uvicorn runs on.
- API endpoints are `async` and use async I/O: `aioboto3`, `enqueue_async`, and
  `appdb`'s **async** pool (`AsyncConnectionPool`).
- Blocking work runs on threads, not the loop: DBOS runs workflows and steps on
  its own background threads (both services), and owns the Kafka poll thread.
  Step code therefore uses `appdb`'s **sync** pool and `restapi`'s sync httpx
  client - correct there, since no event loop is running on those threads.
- `appdb.py` exposes both a sync and an async pool; a process opens only the one
  it needs, and they're never shared across the boundary. When an async
  endpoint needs the DB, reach for the async pool - not `to_thread` over sync.

## Object storage

**S3 via Silo** (`pgsty/silo`), a maintained community fork of the open-source
MinIO server. It keeps MinIO's S3 API, `MINIO_*` env vars, and on-disk format,
so the app talks plain S3 through `s3.py` and nothing is Silo-specific - moving
to real S3 is an env change (`S3_ENDPOINT_URL` unset,
`S3_FORCE_PATH_STYLE=false`, IAM role for creds).

- The image, its pinning and its volume belong to `docker-compose.devstack.yml`
  - this project's own dev stack, maintained by the local-dev-stack skill. The
  service there is `s3` (the container `${PROJECT_NAME}_s3`), which is why this
  project addresses it as `http://s3:9000` in containers and
  `http://localhost:$S3_PORT` on the host.
- `.env`'s `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` default to
  `MINIO_ROOT_USER`/`MINIO_ROOT_PASSWORD`, which start that container - one copy
  of the secret, used from both ends. Silo enforces key >= 3 and secret >= 8
  characters.
- Blobs **persist** on the `${PROJECT_NAME}_devstack_miniodata` volume, which
  belongs to this project alone - `down -v` on the devstack project clears this
  project's buckets and no one else's.
- The bucket is created by `./setup-devstack.sh` (`mc mb --ignore-existing`
  inside the `s3` container), never by the app at startup.
- Browse via the web console on `$S3_CONSOLE_PORT`, or `mc` inside the container.

## Databases

Two SEPARATE Postgres databases (same server, different databases), named the
way the `pg-role-provisioning` skill provisions them - `<app>_main`,
`<app>_cache`, `<app>_dbos`, of which this stack uses two:
- **Application DB** (`APP_DATABASE_URL`, `orders_api_main`) - our read model.
- **DBOS system DB** (`DBOS_DATABASE_URL`, `orders_api_dbos`) - SHARED by the
  worker and the consumer. DBOS owns it and migrates it itself on
  `DBOS.launch()`. Don't touch its schema.

**One system DB, one DBOS app, several processes.** The worker and the consumer
share `APP_NAME`, `application_version` and the system database, which is DBOS's
normal horizontal-scaling shape. The rule that makes it safe:

> **Every process imports every workflow module.**

Both startup recovery (which matches on `(executor_id, application_version)`,
and `executor_id` defaults to `"local"` everywhere) and DBOS's internal queue
(where `@DBOS.kafka_consumer` enqueues, and which every process polls) hand a
process work it did not start. Dequeuing or recovering an unregistered workflow
fails it with "not a registered workflow function" - so `worker.py` and
`consumer.py` import **both** `workflows.py` and `consumer_workflows.py`.

What stays per-process is the **Kafka poller**: `consumer_workflows.py`
deliberately does NOT stack `@DBOS.kafka_consumer` on its workflow (that would
start a poll thread in every importer, including the worker). `consumer.py`
applies it at startup instead. Same for the queue registration, done only in
`worker.py` - a process polls only the queues it registered itself.

A new DBOS service joins this same app and database: import every workflow
module in it too, and keep any poller/queue registration in that service's entry
point.

App schema is managed **out of band by dbmate**, never created by the apps:
`db/migrations/*.sql` + `./migrate.sh` (see README "Migrations"). Table names in
code and migrations are **unqualified**; the role's `search_path` (set by
provisioning) decides the schema, so nothing is tied to a schema name.

Services **fail fast** if their database is missing - provisioning is a
prerequisite (`backing/init-db.sql` via `./setup-devstack.sh` locally; the
`pg-role-provisioning` skill for real environments), not an app responsibility. Same for the S3 bucket:
`./setup-devstack.sh` creates it with `mc` inside the dev stack's `s3`
container, never the app at startup.

## Compose, config & networking

- **Two compose projects, one repo, one `.env`.** `docker-compose.yml` holds the
  three app services (`api`, `worker`, `consumer`);
  `docker-compose.devstack.yml` holds this project's **own** backing services
  (Postgres, Silo/S3, Redpanda + Console, Mailpit, otel-lgtm) as a separate
  compose project with its own network, volumes and container names. The app
  file attaches to that network as `external: true`
  (`${PROJECT_NAME}_devstack`). Keep the split: the app file is the part that
  maps onto what deploys, and the devstack file has no counterpart in prod.
  App services get no `restart` policy and no `container_name` (fail-fast
  visibility, and `--scale worker=3` must work); the backing ones get both,
  prefixed with `PROJECT_NAME` so `docker exec` is predictable.
- **`PROJECT_NAME` is the one identity knob.** It names both compose projects,
  the containers, the network and the volume prefix. It is NOT the DBOS app name
  (`APP_NAME` in `constants.py`), which identifies the DBOS app across its
  processes.
- **Host ports are a lane.** Every published port is a `.env` variable so two
  projects' stacks can run at once; shift the whole set by +100. In-container
  ports never move (`postgres:5432`, `redpanda:9092`), and `KAFKA_PORT` is also
  what Redpanda advertises to host clients.
- **No `depends_on` on the backing services** - compose can only express that
  within one project, and the dev stack is its own. The app services fail fast
  on a missing dependency, which is the behaviour to want; start the dev stack
  first (`./run-local.sh infra`).
- **`./setup-devstack.sh` does what compose cannot do repeatably**: the two
  databases + schema (`backing/init-db.sql`, applied with `psql` rather than
  mounted into `/docker-entrypoint-initdb.d/`, which fires on a fresh volume
  only), the S3 bucket, the Kafka topic. Every step is idempotent, so re-run it
  freely - after a `down -v`, or whenever something is missing.
- **Credentials are stated once in `.env`**: the same values configure the
  dev-stack containers and authenticate the apps against them.
- All env comes from `.env` (gitignored; copy `.env.example`). Compose
  interpolates credentials from it with `${VAR:?...}` (fails loudly if unset);
  secrets are never hardcoded in either compose file.
- **Percent-encode passwords used in URLs.** `POSTGRES_PASSWORD` is the raw
  value Postgres wants; `POSTGRES_PASSWORD_URLENC` is the same password encoded
  for the `postgresql://` URLs. A bare `@` in a password silently breaks URL
  parsing. Keep them in sync.
- **Host vs in-network addressing differ.** Containers use the dev stack's
  service names (`postgres`, `s3`, `redpanda`, `mailpit`, `grafana`); host runs
  (`run-local.sh`) use the published ports of this project's lane. Redpanda is
  asymmetric: `redpanda:9092` in-network, `localhost:$KAFKA_PORT` on the host
  (internal vs external advertised listener).
- **Two projects collide only on published ports.** Give the second one a lane
  in its `.env` (`+100` across the whole set, app ports included) rather than
  reaching for a `docker-compose.override.yml`; the override file is still
  gitignored for one-off personal remappings, and `ports:` needs `!override`
  there because plain lists are appended, not replaced.

## Metrics

`dbos_metrics.py` carries the two fleet metrics, and they are deliberately two
different shapes:

- **App-wide counts** (`dbos.workflows` by status, `dbos.workflows.completed` in
  a 15m window) come from a **scheduled DBOS workflow** that counts rows in the
  system database. A schedule is owned by the application, not the process, so
  one workflow is enqueued per tick and whichever replica dequeues it samples -
  which is exactly right for numbers that are app-wide. These are the input for
  autoscaling on queue depth.
- **Per-process liveness** (`dbos.worker.idle`) is an **observable gauge**, not
  a scheduled workflow, for the same reason inverted: one beat per tick across
  the app proves "some task is alive", never "every task is alive". Every
  replica reports it every export interval, keyed by `service.instance.id` -
  so set `DBOS__VMID` per task (ECS task id / pod name), which is also DBOS's
  own `executor_id`.

`record_workflow_completed()` is called at the end of each workflow and is
deliberately **not** a step: a replay re-records it, which is correct, since a
replay means the process really is working. It's the one global that escapes the
"don't mutate globals in a workflow" rule - nothing reads it back to make a
decision, and it can't affect a workflow's result.

The alert needs both halves - "work is waiting and this replica has done
nothing":

```promql
dbos_worker_idle_seconds > 300
  and on() max(dbos_workflows{status="ENQUEUED"}) > 0
```

Without the second clause it fires on any idle fleet; without the first it never
fires. This is the gap `/health` leaves open on purpose: the probe proves the
process answers and can reach the system database, not that its dequeue loop is
advancing.

**Metric naming:** the OTLP -> Prometheus translation appends `_seconds` for
`unit="s"`, so name it `dbos.worker.idle`, not `...idle_seconds`, or you get
`dbos_worker_idle_seconds_seconds`. Counts take a braced unit (`{workflow}`),
which the translation strips; `unit="1"` would append `_ratio`. These metrics
are named `dbos.*` rather than `<entity>.*` on purpose - they describe the
runtime, not the domain, so re-theming the template leaves them alone.

## Queues

Queues live in the system database (DBOS 3.x), so they are registered **after**
`DBOS.launch()` with `DBOS.register_queue*`, not constructed before it - 2.x's
`Queue(name)` was removed in 3.0. In a FastAPI lifespan use the `_async`
variant: the synchronous `DBOS.register_queue` raises `RuntimeError` when an
event loop is running. A workflow enqueued onto a name nobody registered just
stays `ENQUEUED`, so `constants.QUEUE_NAME` has to match on both sides.

## Delivery semantics

- Kafka publish (worker): synchronous `flush()`, **raise if undelivered** so the
  DBOS step retries -> at-least-once.
- Kafka consume (consumer): DBOS names each workflow
  `kafka-unique-id-<topic>-<partition>-<group.id>-<offset>`, and enqueueing an
  existing ID is an upsert - so a redelivered message doesn't re-run the
  handler. At-least-once delivery, **exactly-once processing**, no offset
  bookkeeping of ours.
  - **Don't set `enable.auto.commit: False`** - DBOS stores offsets itself
    *after* the workflow is durably enqueued and relies on auto-commit to flush
    them, so a commit can never outrun durable state. 3.x overrides the setting
    with a warning rather than letting offsets stall, and forces
    `enable.auto.offset.store=False` for the same reason.
  - Ordering is `ordering="none"|"partition"|"topic"` in 3.x (2.x's `in_order`
    boolean is gone) - see `consumer_workflows.KAFKA_ORDERING`. A custom
    `queue_name` is only allowed with `"none"`; ordered modes share an internal
    partitioned queue.
  - `KAFKA_CONSUMER_GROUP` is part of the dedup key; changing it replays the
    topic under fresh IDs. That's why the upsert keeps `ON CONFLICT DO NOTHING`.
  - An unhandleable message fails its workflow and sits in the system DB with
    status `ERROR` - an inspectable dead letter, not a stuck offset.
- Outbound REST call (consumer): `@DBOS.step(retries_allowed=True, ...)` for
  transient failures, plus an `Idempotency-Key` header - DBOS makes our side
  exactly-once, only the downstream can make its own side exactly-once.

## Shutdown

uvicorn owns SIGTERM/SIGINT and runs each service's `lifespan` shutdown (no
hand-rolled signal handlers). Both DBOS services drain in-flight workflows with
`DBOS.destroy(workflow_completion_timeout_sec=...)` before closing - for the
consumer that also stops the Kafka poller first. Compose sets
`stop_grace_period: 20s`; keep the drain timeout comfortably under it.

The same constraint applies wherever this deploys: ECS `stopTimeout` (default
30s, max 120s) and Kubernetes `terminationGracePeriodSeconds` must both exceed
the drain timeout, or SIGKILL truncates it and the workflow is re-run on the
next start. Don't set uvicorn's `timeout_graceful_shutdown` either - it would
cut the lifespan shutdown off mid-drain.

## Local workflow

```bash
cp .env.example .env            # first time; set PROJECT_NAME and a port lane
./run-local.sh infra            # start this project's dev stack (no-op if up)
./setup-devstack.sh             # databases + schema, bucket, topic (idempotent)
./migrate.sh                    # app-DB schema (dbmate, after the DBs exist)
docker compose up -d --build    # the three app services
# or run one on the host instead:
#     ./run-local.sh {api|worker|consumer}
```

`./setup-devstack.sh --check` reports what exists without changing anything.
`docker compose -f docker-compose.devstack.yml down -v` throws the stack's data
away - this project's only, nothing else on the machine - after which re-run
`setup-devstack.sh` and `migrate.sh`. If `docker compose` isn't a plugin on this
machine, use the standalone `docker-compose` (run-local.sh detects both).

Python 3.12 (matches the container); PEP 604 `X | None` syntax is used.

## Namespace knobs (when templating this)

Change these together to re-theme the demo: `PROJECT_NAME` in `.env` (which
names both compose projects, the containers, the network and the volumes), DB
names (`orders_api_main`, `orders_api_dbos`), the `crane` schema +
search_path (in `.env`, `backing/init-db.sql`), the bucket name and Kafka topic
(in `constants.py` AND `setup-devstack.sh`), OTel service names
(`order-api`/`order-worker`/`order-consumer`), the Kafka topic (`order-events`),
consumer group (`order-events-consumer`), DBOS queue (`orders_queue`) and the
app name (`APP_NAME`) in `constants.py`, and the S3 bucket (`orders-bucket`).

Renaming the app database means renaming `<app>_dbos` with it - `<app>_main`
and `<app>_dbos` are a set derived from one `<app>` base. Note `<app>_dbos` is
shorter than the system-database name DBOS derives from `<app>_main` on its
own, which is why `DBOS_DATABASE_URL` is always set explicitly rather than left
to a default.
