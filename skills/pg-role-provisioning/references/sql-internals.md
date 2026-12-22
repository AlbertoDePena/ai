# SQL internals: `setup-database-roles.pgsql.sql`

Read this before changing the permission-model SQL. Each construct below
looks like accidental complexity and is load-bearing; the failure mode of
"simplifying" it is a statement that reports success and does nothing.

## Why the temp-table indirection

If you need to change what the permission roles get access to (new
default privileges, a new role tier, etc.), edit
`scripts/setup-database-roles.pgsql.sql`. It reads `role_prefix` and
`schema_name` from a temp table populated from psql `-v` variables (psql
does **not** substitute `:'variables'` inside `$$ ... $$` dollar-quoted
blocks, which is why the temp-table indirection exists — don't
"simplify" it back to direct `:'role_prefix'` references inside a `DO $$`
block, it will silently fail to substitute). Every dynamic identifier
(role name, schema name) must go through `EXECUTE format('...', %I, ...)`
rather than being spliced into a plain SQL string.

One more trap in that file: the revoke that strips PUBLIC's implicit
`EXECUTE` on application-schema functions is deliberately **global**
(`ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC`, no
`IN SCHEMA`). The schema-scoped spelling reports success and does
nothing — a schema-scoped default is merged with the built-in default
rather than replacing it, and an ACL cannot record a negative, so PUBLIC
keeps `EXECUTE` and every new function still comes out with `=X`. Don't
"scope it properly" to the app schema; that silently reopens a
`SECURITY DEFINER` escalation path past the read-only tiers.

`create_app_schema` and `create_cache_table`, by contrast, are plain
psql variables gated with `\if :create_app_schema ... \endif` (a psql meta-command, evaluated by
psql itself before anything is sent to the server) — it doesn't need the
temp-table treatment since nothing inside the gated `DO $$` blocks needs
to know the flag's value at runtime; psql just skips sending those
statements at all when it's false.

That gating has one consequence worth remembering if you touch the cache
block: it lives *inside* the `create_app_schema` region, so psql skips
it entirely when that flag is false. The check that rejects
`create_cache_table=true` + `create_app_schema=false` therefore sits near
the top of the file, where both branches are live — a guard written
inside the cache block itself could never fire.
