-- SARWAM migration, step 1: check the target Azure PostgreSQL database before creating anything.
-- Run as the server admin, connected to the NEW, EMPTY database that will hold SARWAM:
--   psql "host=<server>.postgres.database.azure.com dbname=sarwam user=<admin> sslmode=require" -f 01-prerequisites.sql
-- It changes nothing. It stops with a clear message if something must be fixed first.

\set ON_ERROR_STOP on

DO $$
DECLARE
  ver int := current_setting('server_version_num')::int;
  allowed text := lower(coalesce(current_setting('azure.extensions', true), ''));
  missing text[] := '{}';
  ext text;
BEGIN
  -- 1. PostgreSQL version
  IF ver < 160000 THEN
    RAISE EXCEPTION 'PostgreSQL 16 or newer is required (this server is %).', current_setting('server_version');
  END IF;
  RAISE NOTICE 'OK  PostgreSQL %', current_setting('server_version');

  -- 2. Extensions: allow-listed on Azure (Server parameters > azure.extensions) and installable
  FOREACH ext IN ARRAY ARRAY['pgcrypto', 'uuid-ossp', 'pg_stat_statements'] LOOP
    IF current_setting('azure.extensions', true) IS NOT NULL AND position(ext IN allowed) = 0 THEN
      missing := missing || ext;
    ELSIF NOT EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = ext) THEN
      missing := missing || ext;
    END IF;
  END LOOP;
  IF array_length(missing, 1) > 0 THEN
    RAISE EXCEPTION 'Allow-list these extensions first (Azure portal > server > Server parameters > azure.extensions, then Save): %',
      array_to_string(missing, ', ');
  END IF;
  RAISE NOTICE 'OK  extensions pgcrypto, uuid-ossp, pg_stat_statements are allowed';

  -- 3. Permission to create the API roles (anon, authenticated, service_role, authenticator)
  IF NOT (SELECT rolcreaterole OR rolsuper FROM pg_roles WHERE rolname = current_user) THEN
    RAISE EXCEPTION 'User % cannot create roles. Run the scripts as the server admin (azure_pg_admin).', current_user;
  END IF;
  RAISE NOTICE 'OK  % can create roles', current_user;

  -- 4. Target database must be empty of SARWAM objects
  IF EXISTS (SELECT 1 FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
             WHERE n.nspname = 'public' AND t.typname IN ('user_role', 'ticket_status'))
     OR to_regclass('public.tickets') IS NOT NULL THEN
    RAISE EXCEPTION 'Database % already contains SARWAM objects. Create a fresh empty database (see 00-README step 1).', current_database();
  END IF;
  RAISE NOTICE 'OK  database % is empty, ready for 02-schema.sql', current_database();
END $$;
