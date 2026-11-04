"""Export the whole SARWAM database from Supabase into SQL files for Azure Database for PostgreSQL.

Needs only the Supabase CLI login (`npx supabase login`) and a linked project (`npx supabase link`).
No database password or Supabase dashboard settings. Every query runs read-only; nothing changes on Supabase.

Usage (from the rita-app repo root):
  python scripts/azure-db-migration/tools/export.py [--out <folder>] [--skip-webhook-log]

Writes <out>/03-data.sql (all rows, one transaction) and <out>/04-verify.sql (row-count checks).
Integration secrets (D365 / Azure SSO / Sampark) are exported as NULL on purpose.
"""
import argparse, collections, datetime, json, os, subprocess, sys

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
PAGE = 1500
BATCH = 200
SECRETS = {"d365_client_secret", "azure_client_secret", "sampark_client_secret",
           "sampark_refresh_token", "sampark_access_token", "sampark_access_expires_at"}
# Triggers that must not fire for historical rows (push notifications, SSO profile creation).
PAUSE = [("auth.users", "on_auth_user_created_sso"), ("public.notifications", "notification_push"),
         ("public.broadcasts", "broadcast_push")]

META_SQL = """
select json_build_object(
 'cols',(select json_agg(json_build_object('t',c.table_name,'c',c.column_name,'type',c.udt_name,
          'gen',c.is_generated,'ident',c.is_identity,'ord',c.ordinal_position) order by c.table_name,c.ordinal_position)
   from information_schema.columns c join information_schema.tables t on t.table_schema=c.table_schema
     and t.table_name=c.table_name and t.table_type='BASE TABLE' where c.table_schema='public'),
 'fks',(select json_agg(json_build_object('t',cl.relname,'ref',rf.relname)) from pg_constraint k
   join pg_class cl on cl.oid=k.conrelid join pg_class rf on rf.oid=k.confrelid
   join pg_namespace n on n.oid=cl.relnamespace where k.contype='f' and n.nspname='public' and rf.relnamespace=n.oid),
 'standalone_seqs',(select json_agg(json_build_object('s',s.sequencename,'last',s.last_value)) from pg_sequences s
   where s.schemaname='public' and not exists (select 1 from pg_depend d where d.objid=(quote_ident(s.schemaname)||'.'||quote_ident(s.sequencename))::regclass and d.deptype in ('a','i'))),
 'identity_cols',(select json_agg(json_build_object('t',table_name,'c',column_name)) from information_schema.columns
   where table_schema='public' and is_identity='YES')
)"""


def q(sql):
    r = subprocess.run("npx supabase db query --remote --read-only", input=sql, cwd=REPO, shell=True,
                       capture_output=True, text=True, encoding="utf-8")
    out = r.stdout
    if "{" not in out:
        sys.exit(f"Supabase query failed. Is the CLI logged in and linked?\n{r.stderr[-600:]}")
    j = json.loads(out[out.index("{"):])
    if "rows" not in j:
        sys.exit(f"Supabase query error: {json.dumps(j.get('error', j))[:600]}")
    return list(j["rows"][0].values())[0]


def lit(v, typ):
    if v is None:
        return "NULL"
    if typ in ("jsonb", "json"):
        return "'" + json.dumps(v, ensure_ascii=False).replace("'", "''") + "'::" + typ
    if typ.startswith("_"):
        if not v:
            return "'{}'::" + typ[1:] + "[]"
        return "ARRAY[" + ",".join(lit(x, typ[1:]) for x in v) + "]::" + typ[1:] + "[]"
    if typ == "bool":
        return "true" if v else "false"
    if typ in ("int2", "int4", "int8", "numeric", "float4", "float8"):
        return str(v)
    return "'" + str(v).replace("'", "''") + "'"


def parents_first(rows, col="parent_id"):
    byid = {r["id"]: r for r in rows}
    out, done = [], set()
    def add(r):
        if r["id"] in done:
            return
        if r.get(col) in byid:
            add(byid[r[col]])
        done.add(r["id"])
        out.append(r)
    for r in rows:
        add(r)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(REPO, "scripts", "azure-db-migration", "out"))
    ap.add_argument("--skip-webhook-log", action="store_true", help="omit sampark_webhook_hits (debug log)")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y-%m-%d %H:%M")

    meta = q(META_SQL)
    cols = collections.defaultdict(list)
    for c in sorted(meta["cols"], key=lambda c: (c["t"], c["ord"])):
        cols[c["t"]].append(c)
    deps = collections.defaultdict(set)
    for f in meta["fks"] or []:
        if f["t"] != f["ref"]:
            deps[f["t"]].add(f["ref"])
    order, seen = [], set()
    def visit(t):
        if t not in seen:
            seen.add(t)
            for d in sorted(deps[t]):
                visit(d)
            order.append(t)
    for t in sorted(cols):
        visit(t)
    if a.skip_webhook_log:
        order = [t for t in order if t != "sampark_webhook_hits"]

    def fetch(base):
        total = q(f"select count(*) from ({base}) s")
        rows = []
        for off in range(0, total, PAGE):
            rows += q(f"select coalesce(json_agg(s), '[]'::json) from ({base} order by 1 limit {PAGE} offset {off}) s")
        if len(rows) != total:
            sys.exit(f"row count changed during export ({base[:60]}...): {len(rows)} vs {total}; run again")
        return rows

    data = {}
    au_cols = [("id", "uuid"), ("email", "text"), ("raw_user_meta_data", "jsonb"), ("raw_app_meta_data", "jsonb"),
               ("created_at", "timestamptz"), ("updated_at", "timestamptz"), ("last_sign_in_at", "timestamptz")]
    data["auth.users"] = fetch("select " + ", ".join(c for c, _ in au_cols) + " from auth.users")
    print(f"{'auth.users':34}{len(data['auth.users']):>7}", flush=True)
    for t in order:
        sel = ", ".join(f"null as {c['c']}" if t == "integration_settings" and c["c"] in SECRETS else c["c"]
                        for c in cols[t])
        data[f"public.{t}"] = fetch(f"select {sel} from public.{t}")
        print(f"{'public.' + t:34}{len(data['public.' + t]):>7}", flush=True)

    # ---------- 03-data.sql ----------
    path = os.path.join(a.out, "03-data.sql")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        w = f.write
        w(f"""-- SARWAM: full production data for Azure Database for PostgreSQL
-- Exported {stamp} from Supabase project ftzczoiucqrirkcpzdyl (read-only export via Supabase CLI).
-- Run after 02-schema.sql, as the same admin user, on the new database:
--   psql "host=<server>.postgres.database.azure.com dbname=sarwam user=<admin> sslmode=require" -f 03-data.sql
-- One transaction: everything loads or nothing does.
-- integration_settings secrets are NULL on purpose; set them with 05-post-migration.sql.
-- Contains personal data (staff names, emails, phones, tickets). Transfer through an approved channel only.

\\set ON_ERROR_STOP on
BEGIN;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;

-- Safety: refuse to load twice.
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.profiles) OR EXISTS (SELECT 1 FROM public.tickets) THEN
    RAISE EXCEPTION 'SARWAM data is already loaded in this database. Use a fresh empty database (see 00-README).';
  END IF;
END $$;

""")
        for tbl, trg in PAUSE:
            w(f"ALTER TABLE {tbl} DISABLE TRIGGER {trg};\n")

        def inserts(qualified, rows, spec):
            use = [c for c in spec if c.get("gen", "NEVER") == "NEVER"]
            override = " OVERRIDING SYSTEM VALUE" if any(c.get("ident") == "YES" for c in use) else ""
            names = ", ".join(c["c"] for c in use)
            for i in range(0, len(rows), BATCH):
                vals = ",\n  ".join("(" + ", ".join(lit(r.get(c["c"]), c["type"]) for c in use) + ")"
                                    for r in rows[i:i + BATCH])
                w(f"INSERT INTO {qualified} ({names}){override} VALUES\n  {vals};\n")

        au = data["auth.users"]
        for r in au:
            r["raw_user_meta_data"] = r.get("raw_user_meta_data") or {}
            r["raw_app_meta_data"] = r.get("raw_app_meta_data") or {}
            r["updated_at"] = r.get("updated_at") or r.get("created_at")
        w(f"\n-- auth.users ({len(au)} rows)\n")
        inserts("auth.users", au, [{"c": c, "type": t} for c, t in au_cols])
        for t in order:
            rows = data[f"public.{t}"]
            w(f"\n-- public.{t} ({len(rows)} rows)\n")
            if rows and any(c["c"] == "parent_id" for c in cols[t]) and "id" in rows[0]:
                rows = parents_first(rows)
            inserts(f"public.{t}", rows, cols[t])

        w("\n-- Sequences continue after the imported rows\n")
        for s in meta["standalone_seqs"] or []:
            if s["last"] is not None:
                w(f"SELECT setval('public.{s['s']}', {s['last']}, true);\n")
        for ic in meta["identity_cols"] or []:
            t, c = ic["t"], ic["c"]
            w(f"SELECT setval(pg_get_serial_sequence('public.{t}','{c}'), coalesce((SELECT max({c}) FROM public.{t}), 1), "
              f"(SELECT count(*) > 0 FROM public.{t}));\n")
        w("\n")
        for tbl, trg in PAUSE:
            w(f"ALTER TABLE {tbl} ENABLE TRIGGER {trg};\n")
        w("\nCOMMIT;\n")
    print(f"wrote {path} ({os.path.getsize(path):,} bytes)")

    # ---------- 04-verify.sql ----------
    vpath = os.path.join(a.out, "04-verify.sql")
    expected = ",\n    ".join(f"('{k}', {len(v)})" for k, v in data.items())
    unions = "\n    UNION ALL ".join(f"SELECT '{k}', count(*) FROM {k}" for k in data)
    with open(vpath, "w", encoding="utf-8", newline="\n") as f:
        f.write(f"""-- SARWAM: verify the Azure database after 03-data.sql (export of {stamp}).
-- Every line must say PASS.
--   psql "host=<server>.postgres.database.azure.com dbname=sarwam user=<admin> sslmode=require" -f 04-verify.sql

WITH expected(tbl, rows) AS (VALUES
    {expected}
), actual(tbl, rows) AS (
    {unions}
)
SELECT e.tbl AS "table", e.rows AS expected, a.rows AS actual,
       CASE WHEN e.rows = a.rows THEN 'PASS' ELSE 'FAIL' END AS result
FROM expected e JOIN actual a USING (tbl) ORDER BY e.tbl;

SELECT 'no push notifications queued by the load' AS "check",
       CASE WHEN count(*) = 0 THEN 'PASS' ELSE 'FAIL (' || count(*) || ' outbox rows)' END AS result
  FROM public.outbox_events
UNION ALL
SELECT 'every profile has a sign-in account',
       CASE WHEN count(*) = 0 THEN 'PASS' ELSE 'FAIL (' || count(*) || ' orphans)' END
  FROM public.profiles p LEFT JOIN auth.users u ON u.id = p.id WHERE u.id IS NULL
UNION ALL
SELECT 'all triggers enabled again',
       CASE WHEN count(*) FILTER (WHERE tgenabled <> 'O') = 0 THEN 'PASS' ELSE 'FAIL' END
  FROM pg_trigger WHERE NOT tgisinternal
UNION ALL
SELECT 'row level security on every SARWAM table',
       CASE WHEN count(*) FILTER (WHERE NOT relrowsecurity) = 0 THEN 'PASS' ELSE 'FAIL' END
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND c.relkind = 'r';

SELECT 'next ticket number will be' AS info, last_value + 1 AS value FROM public.ticket_number_seq;
""")
    print(f"wrote {vpath}")


if __name__ == "__main__":
    main()
