-- Minimal local provisioning for this project's dev-stack Postgres - NOT the
-- full role model. Production uses the pg-role-provisioning skill; this is a
-- convenience stand-in so a new checkout is turnkey.
--
-- Applied by ./setup-devstack.sh:
--     docker exec -i "${PROJECT_NAME}_postgres" psql -v ON_ERROR_STOP=1 \
--       -U "$POSTGRES_USER" -d postgres < backing/init-db.sql
--
-- Deliberately NOT mounted into /docker-entrypoint-initdb.d/, even though the
-- Postgres volume belongs to this project alone and the mount would work: that
-- hook fires on a FRESH volume only. Applying the file with psql instead makes
-- it re-runnable - after a `down -v`, or when a database was dropped by hand.
--
-- Every statement below is idempotent, so applying it twice is a no-op. CREATE
-- DATABASE has no IF NOT EXISTS, hence the \gexec guard: the SELECT yields the
-- DDL string only when the database is absent, and \gexec executes whatever the
-- query returned (nothing, when it already exists).
--
-- CURRENT_USER rather than a hardcoded role name, so this stays correct
-- whatever POSTGRES_USER the dev stack runs as.

-- Naming follows the pg-role-provisioning skill: <app>_main, <app>_cache
-- and <app>_dbos - every name derived from the <app> base carries a
-- suffix. This stack uses two of the three - there is no cache here.
-- Nothing sits on the bare <app>, so a connection string left on it fails to
-- connect rather than landing somewhere unprovisioned.

-- The application database - our own tables (the read model).
SELECT 'CREATE DATABASE orders_api_main'
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'orders_api_main')\gexec

-- ONE DBOS system database, shared by the worker and the consumer. They are one
-- DBOS app running as two processes (same APP_NAME, same application_version),
-- which is how DBOS scales an app horizontally: either process can recover or
-- dequeue work the other started. That is only safe because both register every
-- workflow the app has - see worker.py / consumer.py. DBOS creates its own
-- tables in here on launch.
SELECT 'CREATE DATABASE orders_api_dbos'
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'orders_api_dbos')\gexec

\connect orders_api_main
CREATE SCHEMA IF NOT EXISTS crane AUTHORIZATION CURRENT_USER;

-- Unqualified table names (in the app and in dbmate migrations) resolve to the
-- namespace schema through this search_path. Change `crane` here together with
-- the schema above to rename the namespace.
ALTER ROLE CURRENT_USER IN DATABASE orders_api_main SET search_path = crane, public;
