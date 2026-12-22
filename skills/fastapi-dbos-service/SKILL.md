---
name: fastapi-dbos-service
description: Scaffold a new Python service from an opinionated FastAPI + DBOS + Kafka + Postgres + S3 + OTel template. Produces three deployable services that share one shape (uvicorn + FastAPI + lifespan + /health) - an HTTP API, a DBOS durable-workflow queue worker, and a DBOS Kafka consumer (@DBOS.kafka_consumer) that runs one durable workflow per event to project it into Postgres and/or call an external REST API - plus two docker-compose projects in one repo - the three app services, and the project's OWN local dev stack (Postgres, Silo for S3, Redpanda, Mailpit, otel-lgtm/Grafana, generated from the local-dev-stack skill) with its own network, volumes and port lane - dbmate migrations, OpenTelemetry wiring, and SMTP email. Use whenever the user wants to start a new async Python microservice or event-driven service, a DBOS workflow worker, a Kafka consumer-to-Postgres projector, or an order/job-processing backend, parameterized around their own namespace and domain entity. Trigger on requests like "scaffold a new FastAPI service", "new DBOS worker service", "set up a Kafka consumer that writes to Postgres", "spin up an event-driven python service with workers", or "create a service like the orders demo for <X>". Pairs with the pg-role-provisioning skill for the database/role setup. Do NOT use for a plain single-file FastAPI app with no workers/queue/events.
---

# FastAPI + DBOS service scaffold

This skill bundles a complete, working reference project under `template/` and
turns it into a new service by substituting a **domain entity**, a **project
name** and a **namespace**. The template is an order-processing demo; you
re-theme it.

## 1. Read these first

This skill owns the **assembly**: the three-service topology, the parameters,
and the rules that follow from them. Everything else has an owner - read it
there rather than from memory, because each changes with its own release.

| When the task involves | Read |
|---|---|
| Routes, dependencies, Pydantic models, responses | official **fastapi** skill. Fallback, if it isn't installed: the copy bundled in the installed package - `python -c "import fastapi, pathlib; print(pathlib.Path(fastapi.__file__).parent / '.agents/skills/fastapi/SKILL.md')"`. If that is missing too, the installed FastAPI predates it; say so and continue. |
| Queue registration, enqueue, dequeue | **dbos-python** -> `references/queue-basics.md` |
| What may go in a workflow vs a step | **dbos-python** -> `references/workflow-constraints.md`, `references/workflow-determinism.md` |
| DBOS inside a FastAPI lifespan | **dbos-python** -> `references/lifecycle-fastapi.md` |
| Recovery, `application_version`, shared system db | **dbos-python** -> `references/advanced-versioning.md`, `references/advanced-shared-database.md` |
| Containers, ports, volumes, `PROJECT_NAME`, Silo/S3 | **local-dev-stack** (source of truth for the dev stack) |
| Databases, roles, logins, schema, `<app>_main`/`_cache`/`_dbos` naming | **pg-role-provisioning** |

## 2. Precedence when guidance conflicts

1. The user's explicit request.
2. **This skill's topology rules** (the Notes) - they are consequences of the
   three-service shape and override generic advice about any one tool.
3. The official **fastapi** and **dbos-python** skills, for how those tools work.
4. **local-dev-stack** and **pg-role-provisioning**, for the infrastructure they own.

The template targets **DBOS 3.x** (`dbos[otel]==3.4.0`). If generated code looks
like DBOS 2.x, that is a bug - check `dbos-python` rather than copying patterns
from older docs.

## 3. What the template contains

Three long-running services, each a uvicorn + FastAPI app with a `lifespan` and
`/health`:

- `api.py` - HTTP API + dashboard; writes to S3, enqueues a DBOS workflow, reads a Postgres read model.
- `worker.py` - DBOS durable-workflow queue worker (processes, updates S3, sends email, publishes a Kafka event).
- `consumer.py` - DBOS Kafka consumer: `@DBOS.kafka_consumer` starts one durable
  workflow per `*.processed` event (`consumer_workflows.py`), with a step that
  projects it into Postgres and a step that POSTs it to an external REST API.

`dbos_metrics.py` adds fleet metrics on top: app-wide workflow counts by status
(sampled by a scheduled DBOS workflow) and a per-process liveness gauge. Keep
both shapes - see the Notes.

`worker` and `consumer` are two processes of **one** DBOS app; only the trigger
differs. They share one system database (`<app>_dbos`), which is DBOS's normal
horizontal-scaling shape - and that imposes one rule: **every process imports
every workflow module**, because both startup recovery (keyed on
`(executor_id, application_version)`, and `executor_id` defaults to `"local"`)
and DBOS's internal queue (where `@DBOS.kafka_consumer` enqueues, and which every
process polls) can hand a process work it did not start. Only the Kafka poller
and the queue registration stay per-process - see the Notes.

Plus **two compose projects in one repo, reading one `.env`**:
`docker-compose.yml` (shipped here) holds only those three app services and
joins the dev stack's network as `external: true`, while
`docker-compose.devstack.yml` holds the project's **own** backing services
(Postgres, Silo for S3, Redpanda + Console, Mailpit, otel-lgtm).

**The devstack file is not vendored in this template - generate it from the
`local-dev-stack` skill** (step 2 below). That skill owns the backing services;
a forked copy here would have to be kept in sync, and wouldn't be. Everything
this scaffold needs on top of it - the databases, schema, bucket and topic - is
in `setup-devstack.sh` and `backing/init-db.sql`, which *are* shipped here
because they are this application's, not the stack's.

Then `setup-devstack.sh` (creates this project's databases, schema, bucket and
topic inside its stack - all idempotent), `backing/init-db.sql` (the SQL that
script applies), `db/migrations/` with `migrate.sh` (dbmate),
`requirements.txt`, Dockerfiles, `run-local.sh` (`infra` starts the dev stack;
the three services run on the host), `.env.example`, and `README.md`.

**Read `template/CLAUDE.md` first** - it is the source of truth for the
conventions (service shape, "name modules for the tech", the async sync-pool vs
async-pool rule, two separate databases, dbmate-owned schema, fail-fast,
host-vs-in-network addressing, delivery semantics). Carry those conventions into
whatever you add; don't reinvent them.

## 4. Parameters

Ask the user for these (offer the demo defaults):

| Parameter | Demo value | Drives |
|---|---|---|
| **entity** | `order` | the domain noun: identifiers, topic/queue/bucket/table names, OTel service names, the request model, routes |
| **project name** | `orders_api` | `PROJECT_NAME` in `.env`: both compose project names, the dev stack's container names, its network and its volume prefix |
| **namespace** | `crane` | the Postgres schema + role prefix (hand this to `pg-role-provisioning`); the role's `search_path` resolves unqualified table names |
| **app DB name** | `orders_api_main` | `APP_DATABASE_URL` database |
| **DBOS DB name** | `orders_api_dbos` | `DBOS_DATABASE_URL` database, shared by worker + consumer + api |

Database names follow the **pg-role-provisioning** convention -
`<app>_main`, `<app>_cache`, `<app>_dbos`. That skill owns the convention and
the reason `DBOS_DATABASE_URL` must always be set explicitly rather than left
to a default; don't restate it here. This stack has no cache, so it uses two of
the three (`-k` skips the third).

## 5. Steps

1. **Copy** `template/` into the user's chosen project directory.

2. **Generate the dev stack.** Use the **local-dev-stack** skill to produce
   `docker-compose.devstack.yml` in the new project, with the same
   `PROJECT_NAME` and port lane chosen in step 4. Then apply this scaffold's two
   deltas, which are the only intended differences from that skill's template:
   - the header comment points at `./run-local.sh infra` as the way to start it;
   - `backing/init-db.sql` is **not** mounted into
     `/docker-entrypoint-initdb.d`. That mount fires on a fresh volume only;
     `./setup-devstack.sh` applies the same file with `psql`, so it stays
     re-runnable after a `down -v` or a hand-dropped database.

   If the project already has a devstack file, update it in place - one project,
   one stack.

3. **Re-theme the entity.** Replace the order/orders/Order nouns with the
   user's entity across identifiers and strings. Touch points:
   - `constants.py` - `QUEUE_NAME`, `PROCESS_ORDER_WORKFLOW`, `KAFKA_TOPIC`
     (`<entity>-events`), `KAFKA_CONSUMER_GROUP`, `BUCKET_NAME`, `APP_NAME`.
   - `api.py` - `OrderIn` model, `/orders` + `/processed-orders` routes, `create_order`.
   - `workflows.py` - `process_order_*`, the event payload fields.
   - `kafka.py` - `publish_order_processed`, the `order.processed` event type.
   - `appdb.py` - table name (`processed_<entity>s`) and the save/read helpers.
   - `consumer_workflows.py` - `process_order_event_workflow` and its steps
     (`save_processed_order_step`, `notify_downstream_step`); the downstream path
     (`/orders`) in the POST.
   - `restapi.py` - nothing entity-specific, but check the base URL/auth shape
     matches the downstream service.
   - `db/migrations/*_create_processed_orders.sql` - table name.
   - `docker-compose.yml` - the OTel `OTEL_SERVICE_NAME`s
     (`<entity>-api/-worker/-consumer`) and the DB names in the URLs. The
     project `name:` comes from `PROJECT_NAME`, so there is nothing to edit here.
   - `backing/init-db.sql` - the two DB names + the namespace schema.
   - `setup-devstack.sh` - `BUCKET_NAME` and `KAFKA_TOPIC` (keep them equal to
     `constants.BUCKET_NAME` and `constants.KAFKA_TOPIC`).
   - `README.md` - rename throughout.
   A careful global rename (`order`->`<entity>`, `Order`->`<Entity>`) is usually
   the fastest path; review the diff.

4. **Set project name, namespace + DB names.** Update `.env.example`:
   `PROJECT_NAME` (the repo slug, lowercased, `-` → `_`), the DB URLs (both) and
   the OTel names; and `backing/init-db.sql` (schema name + `search_path` + both
   DB names) to the chosen namespace and DB names. Keep table references
   **unqualified** in code and migrations - the schema comes from the role's
   `search_path`.

   `PROJECT_NAME` is what keeps this project's containers, network and volumes
   apart from every other project's, and the `<app>_main`/`<app>_dbos`
   convention keeps the database names consistent inside it.

   **Pick a port lane.** The **local-dev-stack** skill owns that procedure
   (check what is already published, shift the whole set by +100, record the
   lane in `.env`). This scaffold only adds the three app ports 8000-8002 to
   whatever lane you choose. The host-side URLs are built from those variables,
   so nothing else needs editing.

   `.env.example` carries the password twice on purpose: `POSTGRES_PASSWORD`
   (raw, for the Postgres container) and `POSTGRES_PASSWORD_URLENC`
   (percent-encoded, for the `postgresql://` URLs). If the user's password has
   `@ : / ? #` in it, encode it - a bare `@` silently breaks URL parsing.

5. **Provision the databases.** Use the **pg-role-provisioning** skill with the
   same namespace to create the roles, the databases, the schema, and the
   `search_path`. That skill provisions `<app>_main`, `<app>_cache` and
   `<app>_dbos`; this stack uses `<app>_main` and `<app>_dbos` and leaves the
   cache database
   unused (pass `-k` to skip creating it). Point `DBOS_DATABASE_URL` at
   `<app>_dbos` explicitly - it is shorter than the name DBOS would derive on
   its own. (`backing/init-db.sql`, applied by `./setup-devstack.sh`, is only a
   minimal local stand-in for it.)

6. **Bring it up** (also in `README.md`):
   ```bash
   cp .env.example .env            # PROJECT_NAME + the port lane
   ./run-local.sh infra            # start this project's dev stack (no-op if up)
   ./setup-devstack.sh             # databases, schema, bucket, topic (idempotent)
   ./migrate.sh                    # dbmate: create the read-model table
   docker compose up -d --build    # api :8000, worker :8001, consumer :8002
   ```
   The dev stack must be up **before** `docker compose up`, or compose stops with
   `network <project>_devstack declared as external, but could not be found` -
   that is the intended failure, not a bug to work around. `dbmate` must be on
   PATH (standalone binary). On a machine where Compose is only the standalone
   binary, it's `docker-compose` instead of `docker compose`.

## 6. Notes

- Keep the DBOS system DB and the application DB separate, but keep it to **one
  system DB for the whole app**: every DBOS service shares `<app>_dbos`. DBOS
  migrates its own; dbmate owns the app schema. A new DBOS service joins that
  same database and app name - and must import every workflow module, or it will
  fail the work it dequeues with *"not a registered workflow function"*.
- **Keep the workers as uvicorn + FastAPI services; don't replace them with a
  bare `signal` + `threading.Event` runner.** A DBOS worker needs no HTTP port,
  but the endpoint is what lets ECS/Kubernetes replace a *wedged* task (alive,
  no longer dequeuing) rather than only a crashed one - and it needs no load
  balancer to do it, since an ECS container `healthCheck` runs its command
  inside the task against `localhost`. It also keeps all three services on one
  Dockerfile/task-definition/probe/deploy shape and leaves SIGTERM and PID-1
  handling to uvicorn. Make the probe mean something, though: a static
  `{"status": "ok"}` is a false green, so the worker reads its queue row back
  and the consumer runs a `limit=1` system-DB query. Neither can prove the
  dequeue loop or Kafka poller is advancing - alert on a liveness metric and on
  consumer-group lag for that. The full argument is in
  `template/CLAUDE.md` -> "Why the workers are web services too"; drop the
  endpoint only if the user has decided orchestrator health checks aren't part
  of the worker's story.
- **Keep the two metric shapes in `dbos_metrics.py` distinct.** App-wide counts
  (`dbos.workflows`, `dbos.workflows.completed`) come from a *scheduled DBOS
  workflow*, because a schedule is owned by the application: one workflow per
  tick no matter how many replicas, which is right for app-wide numbers.
  Per-process liveness (`dbos.worker.idle`) must NOT be a scheduled workflow for
  the same reason - one beat per tick proves "some task is alive", never "every
  task is alive" - so it is an observable gauge every replica reports, keyed by
  `service.instance.id` (set `DBOS__VMID` per task). Alert on both at once
  (`dbos_worker_idle_seconds > 300 and on() max(dbos_workflows{status="ENQUEUED"}) > 0`);
  either alone is useless. Name metrics without a `_seconds` suffix (the OTLP ->
  Prometheus translation appends one for `unit="s"`) and give counts a braced
  unit like `{workflow}` (`unit="1"` appends `_ratio`).
- Deployment timeouts must exceed the drain: ECS `stopTimeout` /
  Kubernetes `terminationGracePeriodSeconds` > `workflow_completion_timeout_sec`
  (compose uses `stop_grace_period: 20s` against a 12s drain), and leave
  uvicorn's `timeout_graceful_shutdown` unset so it can't cut the lifespan
  shutdown short.
- Consume Kafka with `DBOS.kafka_consumer` over a hand-rolled poll loop, but do
  **not** stack it on `@DBOS.workflow()` the way DBOS's docs show. The decorator
  registers a poll thread in whichever process imports the module, and here every
  process imports every workflow module - so the worker would become a second
  Kafka consumer. Define the workflow with `@DBOS.workflow()` alone and apply
  `DBOS.kafka_consumer(config, topics, ordering=...)(workflow_fn)` in the
  consumer's lifespan instead: the identical call, made in one process. The
  workflow still takes exactly one `KafkaMessage`, and the deterministic
  workflow ID
  (`kafka-unique-id-<topic>-<partition>-<group.id>-<offset>`) is what turns
  at-least-once delivery into exactly-once processing. Don't set
  `enable.auto.commit: False` - DBOS stores offsets itself after the durable
  enqueue and relies on auto-commit to flush them (3.x overrides the setting
  with a warning, and forces `enable.auto.offset.store=False`).
- Don't cross-import the workflow modules: `workflows.py` belongs to the worker,
  `consumer_workflows.py` to the consumer. Importing one into the other
  registers its workflows in the wrong process.
- Don't hardcode credentials in compose - interpolate from `.env` (both template
  compose files already do this with `${VAR:?...}`). One `.env` serves the whole
  repo: the same Postgres and S3 credentials configure the dev-stack containers
  and authenticate the apps against them, so they are stated once.
- **Keep the backing services in `docker-compose.devstack.yml`, not in the app
  compose file.** Two projects, one repo: the app file is the part that maps onto
  what deploys (in prod the backing services become RDS/Aurora, S3,
  MSK/Redpanda Cloud, SES and a collector), and the devstack file has no
  counterpart there. App services take no restart policy (fail-fast must be
  visible) and no `container_name` (it breaks `--scale` and collides across
  projects). How the stack itself is named, scoped, ported and torn down -
  `PROJECT_NAME` prefixes, port lanes, `external: true`, `down -v`, Silo as the
  S3 service - belongs to **local-dev-stack**; read it there.
- **Provisioning is a script, not a compose side effect.** `setup-devstack.sh`
  creates the databases, schema, bucket and topic. The
  `/docker-entrypoint-initdb.d` mount would work now that the Postgres volume
  belongs to this project alone, but it fires on a fresh volume only; the script
  is re-runnable, which is what you want after a `down -v` or a hand-dropped
  database. Keep every step idempotent.
- **After a `down -v`, re-run `./setup-devstack.sh` then `./migrate.sh`** - the
  stack comes back empty, and those two are what put this application's
  databases, schema, bucket, topic and read-model table back. Confirm before
  destroying data the user may want.
- Drop any service the user doesn't need (e.g. no Kafka consumer, or no email),
  but preserve the lifespan + `/health` shape for the ones that remain. Dropping
  the consumer leaves the system database in place - it belongs to the app, not
  to that service.
- The consumer's two steps are the two things an event handler usually does:
  write to our Postgres, or call something else. Add, replace, or remove steps
  per the user's actual flow - one `@DBOS.step()` per side effect, so a crash
  between two of them doesn't redo the first. `EXTERNAL_API_URL` unset means the
  downstream step logs and returns, so the stack boots without it.
