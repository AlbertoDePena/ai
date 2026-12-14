#!/usr/bin/env bash
#
# Create this project's contents inside its OWN local dev stack: the two
# databases + schema, the S3 bucket, the Kafka topic.
#
#   ./setup-devstack.sh          # create what's missing (safe to re-run)
#   ./setup-devstack.sh --check  # only report what exists, change nothing
#
# The stack itself (Postgres, Silo/S3, Redpanda, Mailpit, Grafana) is
# docker-compose.devstack.yml in this repo - a compose project of its own, with
# its own network, volumes and container names, used by nothing but this project
# (see the local-dev-stack skill). Start it with `./run-local.sh infra`.
#
# This work is a script rather than a compose side effect because
# /docker-entrypoint-initdb.d fires on a fresh volume only. Every step here is
# idempotent instead, so run it again after a `down -v`, after dropping a
# database by hand, or whenever you're unsure.

set -euo pipefail
cd "$(dirname "$0")"

if [[ ! -f .env ]]; then
  echo "error: .env not found - copy the template: cp .env.example .env" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
source .env
set +a

: "${PROJECT_NAME:?PROJECT_NAME must be set in .env}"
: "${POSTGRES_USER:?POSTGRES_USER must be set in .env}"
: "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID must be set in .env}"
: "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY must be set in .env}"

# The dev stack prefixes its container names with PROJECT_NAME, so they are
# predictable here and still can't collide with another project's stack.
PG_CONTAINER="${PG_CONTAINER:-${PROJECT_NAME}_postgres}"
S3_CONTAINER="${S3_CONTAINER:-${PROJECT_NAME}_s3}"
KAFKA_CONTAINER="${KAFKA_CONTAINER:-${PROJECT_NAME}_redpanda}"

# Keep these equal to constants.py (BUCKET_NAME, KAFKA_TOPIC) and the database
# names in .env / docker-compose.yml.
BUCKET_NAME="orders-bucket"
KAFKA_TOPIC="order-events"

CHECK_ONLY=false
[[ "${1:-}" == "--check" ]] && CHECK_ONLY=true

# --- this project's dev stack must be up -------------------------------------
missing=()
for c in "$PG_CONTAINER" "$S3_CONTAINER" "$KAFKA_CONTAINER"; do
  docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null | grep -q true || missing+=("$c")
done

if (( ${#missing[@]} )); then
  cat >&2 <<MSG
error: this project's dev stack isn't running - missing container(s): ${missing[*]}

Start it first, from this directory:

    ./run-local.sh infra

Then run this script again.
MSG
  exit 1
fi
echo "==> dev stack is up ($PG_CONTAINER, $S3_CONTAINER, $KAFKA_CONTAINER)"

# Postgres has a healthcheck; on a cold start it accepts connections only after
# initdb finishes, so wait for it rather than failing on the first psql.
for _ in $(seq 1 30); do
  status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$PG_CONTAINER")"
  [[ "$status" == "healthy" || "$status" == "none" ]] && break
  echo "    waiting for $PG_CONTAINER ($status)"
  sleep 2
done

if [[ "$CHECK_ONLY" == true ]]; then
  echo "--- databases ---"
  docker exec -i "$PG_CONTAINER" psql -U "$POSTGRES_USER" -d postgres -tAc \
    "SELECT datname FROM pg_database WHERE datname LIKE 'orders_api%' ORDER BY 1"
  echo "--- buckets ---"
  docker exec -i "$S3_CONTAINER" mc ls local 2>/dev/null || echo "(no mc alias yet)"
  echo "--- topics ---"
  docker exec -i "$KAFKA_CONTAINER" rpk topic list
  exit 0
fi

# --- databases, schema, search_path ------------------------------------------
# init-db.sql is written to be re-runnable (CREATE DATABASE is guarded with
# \gexec), so ON_ERROR_STOP=1 is safe: anything that errors is a real problem.
echo "==> applying backing/init-db.sql"
docker exec -i "$PG_CONTAINER" psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d postgres \
  < backing/init-db.sql

# --- S3 bucket ----------------------------------------------------------------
# The alias persists in the container's config, but set it every time so this
# works on a freshly recreated stack too. localhost inside the s3 container is
# Silo itself, on its in-container port - never the host's S3_PORT.
echo "==> ensuring bucket $BUCKET_NAME"
docker exec -i "$S3_CONTAINER" mc alias set local \
  "http://localhost:9000" "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" >/dev/null
docker exec -i "$S3_CONTAINER" mc mb --ignore-existing "local/$BUCKET_NAME"

# --- Kafka topic ---------------------------------------------------------------
# The producer would auto-create this, but creating it up front means Redpanda
# Console shows it before the first order is submitted.
echo "==> ensuring topic $KAFKA_TOPIC"
docker exec -i "$KAFKA_CONTAINER" rpk topic create "$KAFKA_TOPIC" 2>&1 \
  | grep -v 'TOPIC_ALREADY_EXISTS' || true

echo
echo "done. Next:"
echo "  ./migrate.sh                   # app-DB schema (dbmate)"
echo "  docker compose up -d --build   # the three app services"
