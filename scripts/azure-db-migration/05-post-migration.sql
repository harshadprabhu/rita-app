-- SARWAM migration, step 5: settings that are deliberately NOT in the export.
-- Edit the <...> placeholders, then run as the server admin:
--   psql "host=<server>.postgres.database.azure.com dbname=sarwam user=<admin> sslmode=require" -f 05-post-migration.sql
-- Do not commit or email this file after filling it in; it then contains credentials.

\set ON_ERROR_STOP on
BEGIN;

-- 1. Password for the PostgREST login role (store it in Key Vault; PostgREST uses it in PGRST_DB_URI).
ALTER ROLE authenticator PASSWORD '<strong password from Key Vault>';

-- 2. Integration secrets (exported as NULL). Values come from the system owners through a secure channel.
--    Leave a line commented out to keep it empty. The same values can instead be entered later in
--    SARWAM > Admin > Integrations.
UPDATE public.integration_settings SET
  d365_client_secret    = '<D365 app registration client secret VALUE>'
  -- , azure_client_secret   = '<Entra SSO app client secret VALUE>'
  -- , sampark_client_secret = '<Zoho self-client secret>'
  -- , sampark_refresh_token = '<Zoho refresh token with SDP scopes>'
WHERE id = 1;

COMMIT;

SELECT 'd365 secret set' AS item, (d365_client_secret IS NOT NULL) AS done FROM public.integration_settings
UNION ALL SELECT 'azure sso secret set', azure_client_secret IS NOT NULL FROM public.integration_settings
UNION ALL SELECT 'sampark secret set', sampark_client_secret IS NOT NULL FROM public.integration_settings
UNION ALL SELECT 'sampark refresh token set', sampark_refresh_token IS NOT NULL FROM public.integration_settings;
