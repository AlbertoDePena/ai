#!/usr/bin/env bash
#
# Run one app process directly on the host (no container), against this
# project's own local dev stack.
#
#   ./run-local.sh infra     # start THIS PROJECT's dev stack (Postgres, S3, Kafka, ...)
#   ./run-local.sh api       # FastAPI API + dashboard on :$API_PORT
#   ./run-local.sh worker    # DBOS queue worker (FastAPI + /health) on :$WORKER_PORT
#   ./run-local.sh consumer  # DBOS Kafka consumer (FastAPI + /health) on :$CONSUMER_PORT
#
# `docker compose up -d --build` runs the three app services in containers
# instead; use this when you want one process on the host (reloading, a
# debugger, breakpoints) and everything else in Docker. Env comes from .env next
# to this script - its host-side endpoints (localhost + this project's port
# lane) are what make that work.
#
# `infra` is a convenience wrapper around the dev-stack compose project, which
# lives in this repo as docker-compose.devstack.yml but is a SEPARATE compose
# project from the three app services. Running it when the stack is already up
# is a no-op.

set -euo pipefail

cd "$(dirname "$0")"

# This project's dev stack. It sits next to this script; override only if you
# moved it.
DEVSTACK_FILE="${DEVSTACK_FILE:-docker-compose.devstack.yml}"

if [[ ! -f .env ]]; then
  echo "error: .env not found - copy the template: cp .env.example .env" >&2
  exit 1
fi

# Load .env, exporting every var it defines.
set -a
# shellcheck disable=SC1091
source .env
set +a

if [[ "${1:-}" == "infra" ]]; then
  if [[ ! -f "$DEVSTACK_FILE" ]]; then
    echo "error: $DEVSTACK_FILE not found next to run-local.sh" >&2
    echo "       set DEVSTACK_FILE if this project's dev stack lives elsewhere" >&2
    exit 1
  fi
  # Compose ships either as a `docker` plugin (`docker compose`) or as a
  # standalone `docker-compose` binary; which one is installed varies by
  # machine, so detect rather than assume.
  if docker compose version >/dev/null 2>&1; then
    exec docker compose -f "$DEVSTACK_FILE" up -d
  elif command -v docker-compose >/dev/null 2>&1; then
    exec docker-compose -f "$DEVSTACK_FILE" up -d
  else
    echo "error: neither 'docker compose' nor 'docker-compose' found on PATH" >&2
    exit 1
  fi
fi

# Create the virtualenv and install requirements on first run (no-op after).
if [[ ! -d .venv ]]; then
  echo "==> .venv not found; creating it and installing requirements (first run)" >&2
  python3 -m venv .venv
  .venv/bin/pip install --quiet --upgrade pip
  .venv/bin/pip install --quiet -r requirements.txt
fi

# Host processes bind the same ports the containers publish, so a project on a
# shifted lane stays on that lane whichever way it runs.
case "${1:-}" in
  api)
    exec .venv/bin/uvicorn api:app --host 0.0.0.0 --port "${API_PORT:-8000}" --reload
    ;;
  worker)
    exec .venv/bin/uvicorn worker:app --host 0.0.0.0 --port "${WORKER_PORT:-8001}" --reload
    ;;
  consumer)
    exec .venv/bin/uvicorn consumer:app --host 0.0.0.0 --port "${CONSUMER_PORT:-8002}" --reload
    ;;
  *)
    echo "usage: $0 {infra|api|worker|consumer}" >&2
    exit 2
    ;;
esac
