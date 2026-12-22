---
name: pg-role-provisioning
description: Provision PostgreSQL application databases (<app>_main + DBOS system + an unlogged key/value cache db), a four-tier permission-role model (read/write and read-only roles for both applications and developers), login roles, and DBOS system-database migrations — all built on a namespace the caller supplies (no hard-coded role prefix or schema name). Use this skill whenever the user wants to set up new application/DBOS/cache databases, create or rotate PostgreSQL login roles tied to a permission-role model, cache key/value data in PostgreSQL instead of Redis, or wants a role-prefix/schema naming convention parameterized around their own namespace (e.g. "acme", "orders", their company name). Trigger on requests like "set up a new database for my app with roles", "create a postgres login for this service", "migrate the DBOS system database", "add a Postgres-backed cache to my service", or "give me a role-based Postgres provisioning setup with my own namespace".
---

# PostgreSQL role-based provisioning

This skill bundles a small toolkit of three shell scripts + two SQL
files that provision PostgreSQL databases under a **four-role
permission model**: `<namespace>_application`,
`<namespace>_application_readonly`, `<namespace>_developer`,
`<namespace>_developer_readonly`, all granted on a dedicated application
schema (default: same name as `<namespace>`) instead of `public`.

Each application gets **three databases** — `<app>_main`,
`<app>_cache` and `<app>_dbos` — all sharing the same namespace roles
and schema name. All three names derive from the `-a <app>` base, and
every one carries a suffix: the application database is `<app>_main`,
**not** the bare `<app>`. **This skill owns that naming convention**;
other skills scaffolding against these databases should point here
rather than restating it.

`<app>_dbos` is deliberately **shorter** than the name DBOS derives from
the application database on its own, so an application must be pointed
at it explicitly — `DBOS_SYSTEM_DATABASE_URL`, or the equivalent field
in its DBOS config. Leaving it to the default lands the app on a
database that was never provisioned. Nothing in the toolkit derives the
name: `migrate-dbos-system.sh` and `dbosctl sysdb migrate` both take the
system database URL as an argument. For how DBOS itself uses that
database, read the **dbos-python** skill —
`references/advanced-shared-database.md` and `references/lifecycle-config.md`.

The namespace is a **required parameter** everywhere — pass
`-n <namespace>` (and optionally `-s <schema>` if the schema should be
named differently from the role prefix) every time you run one of these
scripts. There is no default namespace and no default schema-naming
suffix; the caller always supplies the namespace they want. Full
behavioral details, the role model rationale, and all script options
are in `references/README.md` — **read it before making non-trivial
changes** or explaining the model to the user in depth; this file only
covers the mechanics of using the bundled scripts.

## When to use this

- Standing up a new application's databases + roles/logins from scratch.
- Adding a PostgreSQL-backed key/value cache instead of running Redis.
- Adding a login (service account or developer) to an existing setup.
- Running the DBOS system-table migration for a DBOS-backed app.
- Any project that wants this role-based permission model under its own
  namespace — just pass `-n <their namespace>` (and optionally `-s`),
  no script editing needed.

## Files

```
scripts/
  create-application-databases.sh   # create <app>_main + <app>_cache + <app>_dbos dbs, apply roles to all
  setup-database-roles.pgsql.sql    # role/grant logic for ONE database (invoked by the script above)
  create-login.sh                   # create/update one login, attach to one permission role
  create-login.pgsql.sql            # SQL behind create-login.sh
  migrate-dbos-system.sh            # run `dbosctl sysdb migrate`, grant the app role access to DBOS tables
references/
  README.md                         # full documentation: role model, all options, gotchas
  cache.md                          # the <app>_cache database: table, query patterns, trade-offs
  sql-internals.md                  # why setup-database-roles.pgsql.sql is written the way it is
```

Copy the whole `scripts/` directory into the user's project (all five
files must stay together — the `.sh` files locate their `.pgsql.sql`
siblings via `$SCRIPT_DIR`) and `chmod +x` the three `.sh` files.

## Core workflow

Ask the user (or infer from context) which namespace they want — there's
no default, so `-n` is required on every invocation. Pick one namespace
per project and reuse it consistently across all three scripts; it
isn't stored in the database, so nothing enforces consistency
automatically:

```bash
CONN='postgresql://admin@localhost:5432/postgres'   # master conninfo, no password
NS='acme'   # the user's chosen namespace — required, no default
# Against a project's local dev stack (the local-dev-stack skill), the host and
# port are that project's own: localhost on its POSTGRES_PORT lane, or
# `docker exec -i <project>_postgres psql ...` from inside its container.

# 1. Create orders_api_main + orders_api_cache + orders_api_dbos, apply
#    the role model to all three (add -k to skip the cache db)
./create-application-databases.sh -c "$CONN" -a orders_api -n "$NS"

# 2. Migrate the DBOS system database
./migrate-dbos-system.sh \
  -c 'postgresql://admin@localhost:5432/orders_api_dbos' \
  -r "${NS}_application" -n "$NS" -i

# 3. Attach a read/write service-account login for the app
./create-login.sh -c "$CONN" -u "${NS}_app_orders" -r "${NS}_application" -n "$NS"

# 4. Attach a read-only login for a developer
./create-login.sh -c "$CONN" -u "${NS}_jdoe" -r "${NS}_developer_readonly" -n "$NS"
```

One login covers all three databases — they share the namespace's
roles — but each is a separate connection, so the app needs a second
pool pointed at `<app>_cache`. Nothing is transactional across them.

Point the application at `<app>_main` explicitly. Nothing is created
under the bare `<app>`, so a connection string left on it fails to
connect rather than silently landing somewhere unprovisioned.

Passwords are always prompted (hidden) unless `PGPASSWORD` /
`LOGIN_PASSWORD` are set in the environment — never pass them on the
command line or hard-code them into a wrapper script.

Every identifier (`-a`, `-n`, `-s`, `-u`, database/schema names) is
validated against `^[A-Za-z_][A-Za-z0-9_]*$` before it's interpolated
into SQL — if the user wants a namespace or app name outside that
pattern, tell them to pick a valid identifier instead of relaxing the
check.

## Namespace and schema naming

- `-n <namespace>` is **required** in every script — there's no
  built-in default. Always ask the user for (or otherwise determine)
  the namespace they want before running any of these scripts.
- `-s <schema>` (in `create-application-databases.sh` and
  `setup-database-roles.pgsql.sql` directly) defaults to the same name
  as `-n <namespace>` if omitted — e.g. namespace `acme` gets schema
  `acme`. There is no suffix or other transformation applied by
  default. Pass `-s` explicitly only if the user wants the schema named
  differently from the role prefix.
- `create-login.sh` and `migrate-dbos-system.sh` don't take a `-s`
  flag — they only need the namespace to validate/build role names, not
  the schema name.

## If the user wants to rename the namespace on an *existing* database

Changing `-n` only affects roles created by future runs — it does not
rename or migrate roles/grants already created under the old namespace.
To move an existing database from one namespace to another:

1. Run `setup-database-roles.pgsql.sql` (or
   `create-application-databases.sh`, which is idempotent) with the
   **new** namespace against the existing database — this creates the
   new roles/schema and grants them, leaving the old ones in place.
2. Re-run `create-login.sh` with the new namespace for each login that
   needs to move to a new-namespace role — this grants the new role and
   revokes the old namespace's role from that login (membership is kept
   exclusive within a namespace's four roles, but a login could still
   hold roles from two different namespaces if you're mid-migration).
3. Once nothing depends on the old namespace's roles anymore, drop them
   manually (`DROP ROLE <old>_application ...`) and optionally drop the
   old schema — the scripts never do this automatically since dropping
   a schema in use, or a role still owning objects, needs a deliberate,
   reviewed decision, not an idempotent script.

This isn't automated in the toolkit; walk the user through it explicitly
rather than assuming a single script run handles a rename.

## The app schema is skipped on the DBOS system db

`setup-database-roles.pgsql.sql` takes an optional `create_app_schema`
psql variable (`true`/`false`, default `true`).
`create-application-databases.sh` sets it to `true` for `<app>_main` and
`<app>_cache` and `false` for `<app>_dbos`. When `false`, role creation
and the `public`/`PUBLIC` lockdown still happen - that hardening is the
reason to run this script against the system db at all, since
`dbosctl sysdb migrate` never does it - while the application schema and
its grants are skipped, and only `<namespace>_application` keeps
`CONNECT` (the other three tiers are explicitly revoked).

Omitting `-v create_app_schema=...` behaves as `true`. The full
rationale - why the other three tiers' `CONNECT` was useless, and why
re-running tightens an older system db - is in `references/README.md`
-> "Why still run `setup-database-roles.pgsql.sql` on the system db?".

## The cache database

`create-application-databases.sh` provisions `<app>_cache` alongside the
other two and applies `setup-database-roles.pgsql.sql` with
`create_app_schema=true` **and** `create_cache_table=true` - the only
database that gets the second flag. That adds an `UNLOGGED`
`cache(key, value, expires_at)` table in the application schema, tightened
autovacuum storage parameters, and `synchronous_commit = off` on the
database. `-k` skips the whole database.

It is a **separate database** because `UNLOGGED` is per-table but
`synchronous_commit` is per-database: a cache table in `<app>_main` would
relax durability for every row in `<app>_main`. Don't "simplify" it back
into the application database.

**Read `references/cache.md` before advising anyone to rely on this cache
or changing the DDL** - it owns the table definition, the
set/get/sweep/flush queries, the `UNLOGGED` crash semantics, the
`expires_at > now()` read predicate, the non-HOT-update cost, and the
re-provisioning behaviour when the DDL changes.

The table is created by the provisioning script rather than by
application migrations for the same reason everything else here is: none
of the four permission roles has `CREATE` on the schema. Grants come
from the normal role blocks, plus an explicit `TRUNCATE` on `cache` for
the two read/write tiers, since `TRUNCATE` isn't part of the DML the
model otherwise hands out.

## Editing the SQL

`scripts/setup-database-roles.pgsql.sql` is where the permission model
lives - new default privileges, a new role tier, changed grants.
**Read `references/sql-internals.md` before editing it.** Three of its
constructs look like accidental complexity and are not: the temp-table
indirection for `role_prefix`/`schema_name` (psql does not substitute
`:'vars'` inside `$$ ... $$`), the deliberately **global**
`ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ... FROM PUBLIC`, and the
placement of the `create_cache_table` guard near the top of the file.
Each has a failure mode that reports success and silently does nothing.

## Traps

These three cause **silent** failures on the normal path, so they are
repeated here rather than left to the references:

- **`--app-role` must be the application role.** `dbosctl` emits
  `GRANT ALL PRIVILEGES` (verify with `--print-user-role`) and has no
  read-only mode, so pointing it at a `_readonly` tier quietly makes
  that tier read/write.
- **Never `GRANT SELECT` on `dbos.workflow_status`.** It stores
  serialized workflow `inputs`, `output` and `request` plus the
  authenticated user and roles; widen access with a column-projecting
  **view** instead.
- **The `REVOKE EXECUTE ... FROM PUBLIC` must stay global**, not scoped
  `IN SCHEMA`. The scoped spelling reports success and does nothing (a
  schema-scoped default is merged with the built-in default rather than
  replacing it, and an ACL cannot record a negative), leaving PUBLIC
  with `EXECUTE` on every new function and reopening a
  `SECURITY DEFINER` escalation path past the read-only tiers.
