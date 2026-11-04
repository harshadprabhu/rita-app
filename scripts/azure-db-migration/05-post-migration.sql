-- SARWAM migration, step 5: settings that are deliberately NOT in the export.
-- Edit the <...> placeholders, then run as the server admin:
--   psql "host=<server>.postgres.database.azure.com dbname=sarwam user=<admin> sslmode=require" -f 05-post-migration.sql
-- Do not commit or email this file after filling it in; it then contains credentials.

BEGIN;

-- 1. Password for the PostgREST login role (store it in Key Vault; PostgREST uses it in PGRST_DB_URI).
--    Skip this line until PostgREST is deployed if you like; nothing uses the login before then.
ALTER ROLE authenticator PASSWORD '<strong password from Key Vault>';

-- 2. The two integration secrets that production keeps in the database (exported as NULL).
--    Values come from their owners through a secure channel, or enter them later in
--    SARWAM > Admin > Integrations.
UPDATE public.integration_settings SET
  d365_client_secret  = '<D365 app registration client secret VALUE>',
  azure_client_secret = '<Entra SSO app client secret VALUE>'
WHERE id = 1;

-- Sampark (Zoho) credentials are NOT database settings. The sampark_client_id / _secret / _refresh_token
-- columns are unused and empty in production too. The functions read SAMPARK_CLIENT_ID,
-- SAMPARK_CLIENT_SECRET and SAMPARK_REFRESH_TOKEN from their environment: on Azure, put them in the
-- Function App settings (Key Vault references), see 07-Azure-Migration/azure-functions/local.settings.example.json.

COMMIT;

SELECT 'd365 secret set' AS item, (d365_client_secret IS NOT NULL) AS done FROM public.integration_settings
UNION ALL SELECT 'azure sso secret set', azure_client_secret IS NOT NULL FROM public.integration_settings;
