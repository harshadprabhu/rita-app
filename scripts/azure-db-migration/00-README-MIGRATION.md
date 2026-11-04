# SARWAM database migration: Supabase → Azure Database for PostgreSQL

These scripts recreate the complete SARWAM database on an existing Azure PostgreSQL server: schema, all rows,
user accounts, sequences and attachment files. You need no Supabase access. Everything was exported for you.

## What's in this folder

| File | What it does |
| --- | --- |
| `01-prerequisites.sql` | Checks the server (version, extensions, admin rights, empty database). Changes nothing |
| `02-schema.sql` | Creates the full schema: 29 tables, enums, functions, triggers, row-level security (73 policies), API roles, outbox table |
| `03-data.sql` | Loads all production rows (about 21,800) and 29 user accounts in **one transaction** |
| `04-verify.sql` | Compares row counts with the export and runs integrity checks. Every line must say **PASS** |
| `05-post-migration.sql` | Template: sets the API login password and the integration secrets that were deliberately not exported |
| `files/` | Attachment files: `ticket-attachments/` (119 files) and `checklist-attachments/` (23 files) |
| `tools/export.py` | For the SARWAM owner only: makes a fresh `03-data.sql` + `04-verify.sql` for the final cut-over |

## Requirements

- PostgreSQL **16 or 17**.
- Run as the **server admin**, which on Azure is a member of `azure_pg_admin`.
- `psql`, or a query tool such as Azure Data Studio, pgAdmin or DBeaver. In a query tool, open each file,
  connect to the `sarwam` database and run the **whole file** (not a selection). Messages from `01` appear in
  the Messages / Output tab. `03-data.sql` is about 4 MB, which is fine for these tools, but the Azure portal's
  browser query editor may not take it; use `psql` or a desktop tool for that file.
- If any statement in `02` or `03` fails, the whole file is rolled back. Fix the cause and run the same file
  again; nothing is left half-loaded.
- The firewall must allow the machine running the scripts.

## Steps

**1. Create an empty database**

Connect to the server and run:

```sql
CREATE DATABASE sarwam;
```

Use a different name if you like; it only changes `dbname=` below. Always load into a fresh, empty database.
The scripts refuse to load twice, so a mistake can't duplicate data.

**2. Allow-list the extensions**

In the Azure portal: server → **Server parameters** → `azure.extensions`. Tick **PGCRYPTO**, **UUID-OSSP** and
**PG_STAT_STATEMENTS**, then click **Save**.

**3. Run the scripts in order**

Set the connection once (PowerShell shown; Linux and macOS use `export`). The password is prompted for:

```powershell
$env:PGHOST="<server>.postgres.database.azure.com"; $env:PGDATABASE="sarwam"; $env:PGUSER="<admin>"; $env:PGSSLMODE="require"
psql -f 01-prerequisites.sql
psql -f 02-schema.sql
psql -f 03-data.sql
psql -f 04-verify.sql
```

- `01` prints four `OK` lines, or tells you exactly what to fix.
- `02` and `03` stop at the first error, and nothing half-loads.
- `04` must show **PASS** on every line. It also shows the next ticket number (1150 for this export).

**4. Set what was deliberately not exported**

Edit the `<...>` placeholders in `05-post-migration.sql`, then run `psql -f 05-post-migration.sql`. It sets:

- the password for `authenticator`, the login PostgREST uses (keep it in Key Vault);
- the D365 and Entra SSO client secrets, which the system owners provide through a secure channel. They can
  also be entered later in SARWAM → Admin → Integrations.

The `sampark_*` credential columns in `integration_settings` are empty in production too; that is expected.
Sampark credentials (`SAMPARK_CLIENT_ID`, `SAMPARK_CLIENT_SECRET`, `SAMPARK_REFRESH_TOKEN`) belong in the
Azure Function App settings, not the database.

Don't keep the filled-in file afterwards.

**5. Upload the attachment files to Blob Storage**

Keep the folder structure. The app stores paths like `tickets/<ticketId>/<file>`.

```powershell
azcopy copy "files\ticket-attachments\*" "https://<account>.blob.core.windows.net/ticket-attachments?<SAS>" --recursive
azcopy copy "files\checklist-attachments\*" "https://<account>.blob.core.windows.net/checklist-attachments?<SAS>" --recursive
```

**6. Final cut-over**

This package is a snapshot from the export date. On cut-over day:

1. The SARWAM owner pauses the app (about 1 hour) and runs
   `python scripts/azure-db-migration/tools/export.py` from the SARWAM repo. That writes a new `03-data.sql` and
   `04-verify.sql` into `scripts/azure-db-migration/out/`.
2. Infra drops the test database, creates a fresh empty one, and repeats steps 3–5.
3. The application is switched to Azure, following `07-Azure-Migration/AZURE-MIGRATION-GUIDE.md`, sections 4.3–4.9.

Supabase stays unchanged as the rollback.

## What the data load takes care of

- **No old push notifications get sent.** The push and SSO triggers are paused during the load and switched back
  on at the end. `04-verify.sql` confirms the outbox is empty.
- **Foreign keys are satisfied as rows load.** Tables load in dependency order, and categories load parents first.
- **Sequences continue from production.** That covers ticket numbers, promotion numbers and the webhook log ids.
- **Generated columns are recomputed by the database,** for example `profiles.display_name`.

## Security notes

- **No secrets** are in these files. Integration secrets are exported as NULL.
- `03-data.sql` and `files/` contain **personal and business data**: staff names, emails, phone numbers,
  tickets and photos. Store and transfer them only through company-approved channels, and delete local copies
  after the migration.
