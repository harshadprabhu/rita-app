-- =====================================================================
-- SARWAM — complete database schema for Azure Database for PostgreSQL (Flexible Server)
-- Generated 2026-10-23 from the live Supabase catalog of project RITA (ftzczoiucqrirkcpzdyl, PostgreSQL 17.6). Step 2 of the SARWAM Azure DB migration.
--
-- Contents: compatibility layer (roles, auth schema, auth.uid()), 10 enums, 3 sequences,
-- 29 tables, all PK/unique/check/foreign-key constraints, 16 indexes, 14 functions,
-- 5 triggers, RLS on every table + 73 policies, grants, and an outbox table that replaces pg_net.
--
-- Before running (Azure portal > server > Server parameters):
--   azure.extensions = PGCRYPTO,UUID-OSSP,PG_STAT_STATEMENTS   (add PG_CRON only if you keep jobs in the DB)
-- Run as the server admin, connected to the target database, e.g.:
--   psql "host=<server>.postgres.database.azure.com dbname=sarwam user=<admin> sslmode=require" -f 02-schema.sql
--
-- Data: load afterwards with 03-data.sql (exported by tools/export.py), then check with 04-verify.sql.
-- Not in this script by design: Supabase storage (-> Azure Blob), realtime publication (-> Azure Web PubSub),
-- pg_cron jobs and pg_net (-> Azure Functions timer + outbox triggers). See the migration guide.
-- =====================================================================

\set ON_ERROR_STOP on
BEGIN;

-- ---------------------------------------------------------------------
-- 0. Extensions and compatibility layer
-- ---------------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

-- API roles used by the RLS policies and grants (same names as Supabase/PostgREST).
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
  -- PostgREST connects as 'authenticator' and switches to anon/authenticated per request JWT.
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticator') THEN
    CREATE ROLE authenticator LOGIN NOINHERIT PASSWORD 'CHANGE_ME_STRONG_PASSWORD';
  END IF;
END $$;
GRANT anon, authenticated, service_role TO authenticator;

-- Minimal auth schema: profiles.id references auth.users(id), and policies call auth.uid().
CREATE SCHEMA IF NOT EXISTS auth;
CREATE TABLE IF NOT EXISTS auth.users (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email              text UNIQUE,
  raw_user_meta_data jsonb NOT NULL DEFAULT '{}'::jsonb,
  raw_app_meta_data  jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  last_sign_in_at    timestamptz
);
COMMENT ON TABLE auth.users IS 'Entra ID users; a row is created by the sign-in API on first login (object id or a stable uuid as id).';

-- auth.uid(): the signed-in user's id from the request JWT, exactly as PostgREST exposes it.
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT nullif(coalesce(current_setting('request.jwt.claim.sub', true),
                         current_setting('request.jwt.claims', true)::jsonb ->> 'sub'), '')::uuid
$$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT coalesce(current_setting('request.jwt.claim.role', true),
                  current_setting('request.jwt.claims', true)::jsonb ->> 'role')
$$;
CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb
$$;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.uid(), auth.role(), auth.jwt() TO anon, authenticated, service_role;

-- Outbox: replaces pg_net HTTP calls from triggers. An Azure Function (outbox-dispatcher)
-- reads pending rows (LISTEN outbox_events or a 10-second timer), calls send-push /
-- sampark-comment-push, and marks them done.
CREATE TABLE IF NOT EXISTS public.outbox_events (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  topic        text NOT NULL,
  payload      jsonb NOT NULL,
  status       text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','processing','done','failed')),
  attempts     int NOT NULL DEFAULT 0,
  last_error   text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  processed_at timestamptz
);
CREATE INDEX IF NOT EXISTS outbox_events_pending_idx ON public.outbox_events (created_at) WHERE status = 'pending';
ALTER TABLE public.outbox_events ENABLE ROW LEVEL SECURITY;   -- no policies: server (service_role) only
CREATE OR REPLACE FUNCTION public.outbox_notify() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN PERFORM pg_notify('outbox_events', NEW.id::text); RETURN NEW; END $$;
CREATE TRIGGER outbox_events_notify AFTER INSERT ON public.outbox_events FOR EACH ROW EXECUTE FUNCTION public.outbox_notify();
GRANT SELECT, INSERT, UPDATE ON public.outbox_events TO service_role;

-- =====================================================================
-- 1. Enum types
-- =====================================================================
CREATE TYPE public.account_action AS ENUM ('provisioned', 'updated', 'activated', 'deactivated');
CREATE TYPE public.approval_status AS ENUM ('pending', 'approved', 'rejected');
CREATE TYPE public.chat_channel_type AS ENUM ('group', 'dm', 'bot');
CREATE TYPE public.checklist_template_key AS ENUM ('store_opening', 'store_closing', 'sm_checklist', 'scm_checklist');
CREATE TYPE public.notification_type AS ENUM ('ticket_created', 'ticket_updated', 'ticket_assigned', 'ticket_resolved', 'ticket_comment', 'sla_breach', 'broadcast', 'checklist_reminder');
CREATE TYPE public.ticket_lifecycle AS ENUM ('open', 'being_worked_on', 'pending_your_action', 'escalated', 'resolved', 'closed');
CREATE TYPE public.ticket_priority AS ENUM ('low', 'medium', 'high', 'critical');
CREATE TYPE public.ticket_source AS ENUM ('form', 'chat_bot');
CREATE TYPE public.ticket_status AS ENUM ('open', 'in_progress', 'resolved');
CREATE TYPE public.user_role AS ENUM ('user', 'manager', 'technician', 'admin', 'ops_manager', 'in_store_manager');

-- =====================================================================
-- 2. Standalone sequences (identity sequences are created with their tables)
-- =====================================================================
CREATE SEQUENCE public.ticket_number_seq START WITH 1001 INCREMENT BY 1;

-- =====================================================================
-- 3. Tables (columns, defaults, identity and generated columns)
-- =====================================================================
CREATE TABLE public.account_audit_log (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  actor_id uuid,
  target_profile_id uuid NOT NULL,
  action account_action NOT NULL,
  details text,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.broadcast_reads (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  user_id uuid NOT NULL,
  broadcast_id uuid NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.broadcasts (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  sender_id uuid,
  target_store_id text,
  target_store_ids text[],
  title text NOT NULL,
  body text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  kind text DEFAULT 'announcement'::text NOT NULL
);
CREATE TABLE public.chat_channels (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  type chat_channel_type NOT NULL,
  store_id text,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.chat_messages (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  channel_id uuid NOT NULL,
  sender_id uuid,
  body text NOT NULL,
  ticket_id uuid,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.chat_participants (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  channel_id uuid NOT NULL,
  profile_id uuid NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.checklist_answers (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  submission_id uuid NOT NULL,
  question_id uuid NOT NULL,
  answer_value text,
  photo_path text,
  resolved_score integer,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.checklist_questions (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  template_id uuid NOT NULL,
  seq integer NOT NULL,
  point_of_observation text NOT NULL,
  question_type text DEFAULT 'yes_no_na'::text NOT NULL,
  score_if_yes integer,
  score_if_no integer,
  score_if_na integer,
  is_scored boolean DEFAULT true NOT NULL,
  requires_photo boolean DEFAULT false NOT NULL,
  cadence text DEFAULT 'daily'::text NOT NULL,
  cadence_note text,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.checklist_submissions (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  template_id uuid NOT NULL,
  store_id text NOT NULL,
  submitted_by uuid NOT NULL,
  submission_date date DEFAULT ((now() AT TIME ZONE 'Asia/Kolkata'::text))::date NOT NULL,
  status text DEFAULT 'in_progress'::text NOT NULL,
  total_score numeric,
  passed boolean,
  submitted_at timestamp with time zone,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.checklist_templates (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  key checklist_template_key NOT NULL,
  name text NOT NULL,
  is_active boolean DEFAULT true NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.departments (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  name text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.direct_messages (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  sender_id uuid NOT NULL,
  recipient_id uuid NOT NULL,
  body text NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  read_at timestamp with time zone
);
CREATE TABLE public.gold_rates (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  entry_date date NOT NULL,
  metal text NOT NULL,
  purity text NOT NULL,
  rate numeric NOT NULL,
  currency text DEFAULT 'INR'::text NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.integration_settings (
  id smallint DEFAULT 1 NOT NULL,
  d365_client_id text,
  d365_client_secret text,
  d365_tenant_id text,
  d365_resource_url text DEFAULT 'https://novel.operations.dynamics.com'::text NOT NULL,
  d365_warehouse text DEFAULT 'NS0001'::text NOT NULL,
  azure_client_id text,
  azure_client_secret text,
  azure_tenant_url text,
  azure_enabled boolean DEFAULT true NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  updated_by uuid,
  sampark_enabled boolean DEFAULT false NOT NULL,
  sampark_service_url text,
  sampark_portal text,
  sampark_data_center text DEFAULT 'in'::text,
  sampark_client_id text,
  sampark_client_secret text,
  sampark_refresh_token text,
  sampark_access_token text,
  sampark_access_expires_at timestamp with time zone
);
CREATE TABLE public.member_profiles (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  account_id uuid NOT NULL,
  name text NOT NULL,
  phone text,
  avatar_color text,
  avatar_emoji text,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.notifications (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  recipient_id uuid NOT NULL,
  ticket_id uuid,
  title text NOT NULL,
  body text,
  type notification_type,
  is_read boolean DEFAULT false NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  sampark_note_id text
);
CREATE TABLE public.poc_feedback (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  user_id uuid NOT NULL,
  store_id text NOT NULL,
  ease_of_ticket_creation integer NOT NULL,
  ease_of_tracking integer NOT NULL,
  overall_experience integer NOT NULL,
  app_speed_performance integer NOT NULL,
  vs_whatsapp integer NOT NULL,
  would_prefer_app text NOT NULL,
  useful_features text[] DEFAULT '{}'::text[] NOT NULL,
  would_recommend text NOT NULL,
  liked_most text,
  improvements text,
  additional_feedback text,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.profiles (
  id uuid NOT NULL,
  store_id text,
  store_name text,
  store_location text,
  first_name text NOT NULL,
  last_name text NOT NULL,
  display_name text GENERATED ALWAYS AS (((first_name || ' '::text) || last_name)) STORED,
  phone text,
  designation text,
  role user_role DEFAULT 'user'::user_role NOT NULL,
  approval_status approval_status DEFAULT 'pending'::approval_status NOT NULL,
  is_active boolean DEFAULT true NOT NULL,
  expo_push_token text,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  last_sampark_active_at timestamp with time zone
);
CREATE TABLE public.promotions (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  seq bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  sender_id uuid,
  body text NOT NULL,
  target_store_id text,
  target_store_ids text[],
  is_active boolean DEFAULT true NOT NULL,
  activated_at timestamp with time zone DEFAULT now() NOT NULL,
  deactivated_at timestamp with time zone,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.sampark_technicians (
  sampark_id text NOT NULL,
  name text,
  email text,
  rita_profile_id uuid,
  online boolean DEFAULT false NOT NULL,
  online_source text,
  raw jsonb,
  last_synced_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.sampark_webhook_hits (
  id bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  received_at timestamp with time zone DEFAULT now() NOT NULL,
  method text,
  url text,
  token_present boolean,
  token_ok boolean,
  parsed_request_id text,
  raw_body text,
  content_type text
);
CREATE TABLE public.stores (
  id text NOT NULL,
  code text NOT NULL,
  name text NOT NULL,
  city text,
  region text,
  is_active boolean DEFAULT true NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  retail_channel_id text
);
CREATE TABLE public.ticket_attachments (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  ticket_id uuid NOT NULL,
  storage_path text NOT NULL,
  file_name text,
  file_type text,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.ticket_audit_log (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  ticket_id uuid NOT NULL,
  actor_id uuid,
  action text NOT NULL,
  from_value text,
  to_value text,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.ticket_categories (
  id text NOT NULL,
  name text NOT NULL,
  parent_id text,
  is_subcategory boolean DEFAULT false NOT NULL,
  is_active boolean DEFAULT true NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  is_item boolean DEFAULT false NOT NULL,
  keywords text[],
  ticket_count integer DEFAULT 0 NOT NULL
);
CREATE TABLE public.ticket_comments (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  ticket_id uuid NOT NULL,
  author_id uuid,
  body text NOT NULL,
  is_internal boolean DEFAULT false NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  external_author text,
  sampark_note_id text
);
CREATE TABLE public.ticket_ratings (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  ticket_id uuid NOT NULL,
  user_id uuid NOT NULL,
  auto_category_accuracy integer NOT NULL,
  ease_of_creation integer NOT NULL,
  overall_experience integer NOT NULL,
  feedback text,
  created_at timestamp with time zone DEFAULT now() NOT NULL
);
CREATE TABLE public.tickets (
  id uuid DEFAULT gen_random_uuid() NOT NULL,
  ticket_number text DEFAULT ('RITA-'::text || (nextval('ticket_number_seq'::regclass))::text) NOT NULL,
  requester_id uuid NOT NULL,
  assignee_id uuid,
  department_id uuid,
  store_id text NOT NULL,
  description text NOT NULL,
  long_description text,
  status ticket_status DEFAULT 'open'::ticket_status NOT NULL,
  lifecycle ticket_lifecycle DEFAULT 'open'::ticket_lifecycle NOT NULL,
  priority ticket_priority DEFAULT 'medium'::ticket_priority NOT NULL,
  category text,
  subcategory text,
  resolution text,
  resolved_at timestamp with time zone,
  source ticket_source DEFAULT 'form'::ticket_source NOT NULL,
  sla_due_at timestamp with time zone,
  sla_breached boolean DEFAULT false NOT NULL,
  created_at timestamp with time zone DEFAULT now() NOT NULL,
  updated_at timestamp with time zone DEFAULT now() NOT NULL,
  sampark_request_id text,
  sampark_display_id text,
  sampark_synced_at timestamp with time zone,
  item text,
  contact_number text,
  sampark_technician_name text,
  member_profile_id uuid,
  member_profile_name text
);
COMMENT ON COLUMN public.tickets.sampark_technician_name IS 'Technician name as returned by Sampark API â€” source of truth for assignment display when technicians don''t use the RITA app.';
CREATE TABLE public.workers (
  email text NOT NULL,
  personnel_number text,
  name text,
  phone text,
  store_id text,
  updated_at timestamp with time zone DEFAULT now() NOT NULL
);

-- =====================================================================
-- 4. Primary keys, unique and check constraints
-- =====================================================================
ALTER TABLE public.account_audit_log ADD CONSTRAINT account_audit_log_pkey PRIMARY KEY (id);
ALTER TABLE public.broadcast_reads ADD CONSTRAINT broadcast_reads_user_id_broadcast_id_key UNIQUE (user_id, broadcast_id);
ALTER TABLE public.broadcast_reads ADD CONSTRAINT broadcast_reads_pkey PRIMARY KEY (id);
ALTER TABLE public.broadcasts ADD CONSTRAINT broadcasts_pkey PRIMARY KEY (id);
ALTER TABLE public.chat_channels ADD CONSTRAINT chat_channels_pkey PRIMARY KEY (id);
ALTER TABLE public.chat_messages ADD CONSTRAINT chat_messages_pkey PRIMARY KEY (id);
ALTER TABLE public.chat_participants ADD CONSTRAINT chat_participants_channel_id_profile_id_key UNIQUE (channel_id, profile_id);
ALTER TABLE public.chat_participants ADD CONSTRAINT chat_participants_pkey PRIMARY KEY (id);
ALTER TABLE public.checklist_answers ADD CONSTRAINT checklist_answers_submission_id_question_id_key UNIQUE (submission_id, question_id);
ALTER TABLE public.checklist_answers ADD CONSTRAINT checklist_answers_pkey PRIMARY KEY (id);
ALTER TABLE public.checklist_questions ADD CONSTRAINT checklist_questions_template_id_seq_key UNIQUE (template_id, seq);
ALTER TABLE public.checklist_questions ADD CONSTRAINT checklist_questions_pkey PRIMARY KEY (id);
ALTER TABLE public.checklist_questions ADD CONSTRAINT checklist_questions_cadence_check CHECK ((cadence = ANY (ARRAY['daily'::text, 'weekly'::text])));
ALTER TABLE public.checklist_questions ADD CONSTRAINT checklist_questions_question_type_check CHECK ((question_type = ANY (ARRAY['yes_no_na'::text, 'numeric'::text])));
ALTER TABLE public.checklist_submissions ADD CONSTRAINT checklist_submissions_template_id_store_id_submission_date_key UNIQUE (template_id, store_id, submission_date);
ALTER TABLE public.checklist_submissions ADD CONSTRAINT checklist_submissions_pkey PRIMARY KEY (id);
ALTER TABLE public.checklist_submissions ADD CONSTRAINT checklist_submissions_status_check CHECK ((status = ANY (ARRAY['in_progress'::text, 'submitted'::text])));
ALTER TABLE public.checklist_templates ADD CONSTRAINT checklist_templates_key_key UNIQUE (key);
ALTER TABLE public.checklist_templates ADD CONSTRAINT checklist_templates_pkey PRIMARY KEY (id);
ALTER TABLE public.departments ADD CONSTRAINT departments_name_key UNIQUE (name);
ALTER TABLE public.departments ADD CONSTRAINT departments_pkey PRIMARY KEY (id);
ALTER TABLE public.direct_messages ADD CONSTRAINT direct_messages_pkey PRIMARY KEY (id);
ALTER TABLE public.direct_messages ADD CONSTRAINT direct_messages_body_check CHECK (((char_length(body) >= 1) AND (char_length(body) <= 4000)));
ALTER TABLE public.gold_rates ADD CONSTRAINT gold_rates_entry_date_metal_purity_key UNIQUE (entry_date, metal, purity);
ALTER TABLE public.gold_rates ADD CONSTRAINT gold_rates_pkey PRIMARY KEY (id);
ALTER TABLE public.integration_settings ADD CONSTRAINT integration_settings_pkey PRIMARY KEY (id);
ALTER TABLE public.integration_settings ADD CONSTRAINT integration_settings_singleton CHECK ((id = 1));
ALTER TABLE public.member_profiles ADD CONSTRAINT member_profiles_pkey PRIMARY KEY (id);
ALTER TABLE public.member_profiles ADD CONSTRAINT member_profiles_name_check CHECK (((char_length(name) >= 1) AND (char_length(name) <= 60)));
ALTER TABLE public.member_profiles ADD CONSTRAINT member_profiles_phone_check CHECK ((phone ~ '^[0-9]{10}$'::text));
ALTER TABLE public.notifications ADD CONSTRAINT notifications_pkey PRIMARY KEY (id);
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_pkey PRIMARY KEY (id);
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_app_speed_performance_check CHECK (((app_speed_performance >= 1) AND (app_speed_performance <= 5)));
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_ease_of_ticket_creation_check CHECK (((ease_of_ticket_creation >= 1) AND (ease_of_ticket_creation <= 5)));
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_ease_of_tracking_check CHECK (((ease_of_tracking >= 1) AND (ease_of_tracking <= 5)));
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_overall_experience_check CHECK (((overall_experience >= 1) AND (overall_experience <= 5)));
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_vs_whatsapp_check CHECK (((vs_whatsapp >= 1) AND (vs_whatsapp <= 5)));
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_would_prefer_app_check CHECK ((would_prefer_app = ANY (ARRAY['yes'::text, 'no'::text, 'maybe'::text])));
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_would_recommend_check CHECK ((would_recommend = ANY (ARRAY['yes'::text, 'no'::text, 'maybe'::text])));
ALTER TABLE public.profiles ADD CONSTRAINT profiles_pkey PRIMARY KEY (id);
ALTER TABLE public.profiles ADD CONSTRAINT store_id_uppercase CHECK (((store_id IS NULL) OR (store_id = upper(store_id))));
ALTER TABLE public.promotions ADD CONSTRAINT promotions_pkey PRIMARY KEY (id);
ALTER TABLE public.sampark_technicians ADD CONSTRAINT sampark_technicians_pkey PRIMARY KEY (sampark_id);
ALTER TABLE public.sampark_webhook_hits ADD CONSTRAINT sampark_webhook_hits_pkey PRIMARY KEY (id);
ALTER TABLE public.stores ADD CONSTRAINT stores_code_key UNIQUE (code);
ALTER TABLE public.stores ADD CONSTRAINT stores_pkey PRIMARY KEY (id);
ALTER TABLE public.ticket_attachments ADD CONSTRAINT ticket_attachments_pkey PRIMARY KEY (id);
ALTER TABLE public.ticket_attachments ADD CONSTRAINT ticket_attachments_file_type_check CHECK ((file_type = ANY (ARRAY['image'::text, 'video'::text, 'document'::text])));
ALTER TABLE public.ticket_audit_log ADD CONSTRAINT ticket_audit_log_pkey PRIMARY KEY (id);
ALTER TABLE public.ticket_categories ADD CONSTRAINT ticket_categories_pkey PRIMARY KEY (id);
ALTER TABLE public.ticket_comments ADD CONSTRAINT ticket_comments_pkey PRIMARY KEY (id);
ALTER TABLE public.ticket_ratings ADD CONSTRAINT ticket_ratings_pkey PRIMARY KEY (id);
ALTER TABLE public.ticket_ratings ADD CONSTRAINT ticket_ratings_auto_category_accuracy_check CHECK (((auto_category_accuracy >= 1) AND (auto_category_accuracy <= 5)));
ALTER TABLE public.ticket_ratings ADD CONSTRAINT ticket_ratings_ease_of_creation_check CHECK (((ease_of_creation >= 1) AND (ease_of_creation <= 5)));
ALTER TABLE public.ticket_ratings ADD CONSTRAINT ticket_ratings_overall_experience_check CHECK (((overall_experience >= 1) AND (overall_experience <= 5)));
ALTER TABLE public.tickets ADD CONSTRAINT tickets_ticket_number_key UNIQUE (ticket_number);
ALTER TABLE public.tickets ADD CONSTRAINT tickets_pkey PRIMARY KEY (id);
ALTER TABLE public.workers ADD CONSTRAINT workers_pkey PRIMARY KEY (email);

-- =====================================================================
-- 5. Foreign keys
-- =====================================================================
ALTER TABLE public.account_audit_log ADD CONSTRAINT account_audit_log_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES profiles(id);
ALTER TABLE public.account_audit_log ADD CONSTRAINT account_audit_log_target_profile_id_fkey FOREIGN KEY (target_profile_id) REFERENCES profiles(id);
ALTER TABLE public.broadcast_reads ADD CONSTRAINT broadcast_reads_broadcast_id_fkey FOREIGN KEY (broadcast_id) REFERENCES broadcasts(id) ON DELETE CASCADE;
ALTER TABLE public.broadcast_reads ADD CONSTRAINT broadcast_reads_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.broadcasts ADD CONSTRAINT broadcasts_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES profiles(id);
ALTER TABLE public.broadcasts ADD CONSTRAINT broadcasts_target_store_id_fkey FOREIGN KEY (target_store_id) REFERENCES stores(id);
ALTER TABLE public.chat_channels ADD CONSTRAINT chat_channels_store_id_fkey FOREIGN KEY (store_id) REFERENCES stores(id);
ALTER TABLE public.chat_messages ADD CONSTRAINT chat_messages_channel_id_fkey FOREIGN KEY (channel_id) REFERENCES chat_channels(id) ON DELETE CASCADE;
ALTER TABLE public.chat_messages ADD CONSTRAINT chat_messages_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES profiles(id);
ALTER TABLE public.chat_messages ADD CONSTRAINT chat_messages_ticket_id_fkey FOREIGN KEY (ticket_id) REFERENCES tickets(id) ON DELETE SET NULL;
ALTER TABLE public.chat_participants ADD CONSTRAINT chat_participants_channel_id_fkey FOREIGN KEY (channel_id) REFERENCES chat_channels(id) ON DELETE CASCADE;
ALTER TABLE public.chat_participants ADD CONSTRAINT chat_participants_profile_id_fkey FOREIGN KEY (profile_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.checklist_answers ADD CONSTRAINT checklist_answers_question_id_fkey FOREIGN KEY (question_id) REFERENCES checklist_questions(id);
ALTER TABLE public.checklist_answers ADD CONSTRAINT checklist_answers_submission_id_fkey FOREIGN KEY (submission_id) REFERENCES checklist_submissions(id) ON DELETE CASCADE;
ALTER TABLE public.checklist_questions ADD CONSTRAINT checklist_questions_template_id_fkey FOREIGN KEY (template_id) REFERENCES checklist_templates(id) ON DELETE CASCADE;
ALTER TABLE public.checklist_submissions ADD CONSTRAINT checklist_submissions_store_id_fkey FOREIGN KEY (store_id) REFERENCES stores(id);
ALTER TABLE public.checklist_submissions ADD CONSTRAINT checklist_submissions_submitted_by_fkey FOREIGN KEY (submitted_by) REFERENCES profiles(id);
ALTER TABLE public.checklist_submissions ADD CONSTRAINT checklist_submissions_template_id_fkey FOREIGN KEY (template_id) REFERENCES checklist_templates(id);
ALTER TABLE public.direct_messages ADD CONSTRAINT direct_messages_recipient_id_fkey FOREIGN KEY (recipient_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.direct_messages ADD CONSTRAINT direct_messages_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.integration_settings ADD CONSTRAINT integration_settings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES profiles(id);
ALTER TABLE public.member_profiles ADD CONSTRAINT member_profiles_account_id_fkey FOREIGN KEY (account_id) REFERENCES profiles(id) ON DELETE CASCADE;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_recipient_id_fkey FOREIGN KEY (recipient_id) REFERENCES profiles(id);
ALTER TABLE public.notifications ADD CONSTRAINT notifications_ticket_id_fkey FOREIGN KEY (ticket_id) REFERENCES tickets(id) ON DELETE SET NULL;
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_store_id_fkey FOREIGN KEY (store_id) REFERENCES stores(id);
ALTER TABLE public.poc_feedback ADD CONSTRAINT poc_feedback_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id);
ALTER TABLE public.profiles ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;
ALTER TABLE public.profiles ADD CONSTRAINT profiles_store_id_fkey FOREIGN KEY (store_id) REFERENCES stores(id);
ALTER TABLE public.promotions ADD CONSTRAINT promotions_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES profiles(id);
ALTER TABLE public.promotions ADD CONSTRAINT promotions_target_store_id_fkey FOREIGN KEY (target_store_id) REFERENCES stores(id);
ALTER TABLE public.sampark_technicians ADD CONSTRAINT sampark_technicians_rita_profile_id_fkey FOREIGN KEY (rita_profile_id) REFERENCES profiles(id) ON DELETE SET NULL;
ALTER TABLE public.ticket_attachments ADD CONSTRAINT ticket_attachments_ticket_id_fkey FOREIGN KEY (ticket_id) REFERENCES tickets(id) ON DELETE CASCADE;
ALTER TABLE public.ticket_audit_log ADD CONSTRAINT ticket_audit_log_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES profiles(id);
ALTER TABLE public.ticket_audit_log ADD CONSTRAINT ticket_audit_log_ticket_id_fkey FOREIGN KEY (ticket_id) REFERENCES tickets(id) ON DELETE CASCADE;
ALTER TABLE public.ticket_comments ADD CONSTRAINT ticket_comments_author_id_fkey FOREIGN KEY (author_id) REFERENCES profiles(id);
ALTER TABLE public.ticket_comments ADD CONSTRAINT ticket_comments_ticket_id_fkey FOREIGN KEY (ticket_id) REFERENCES tickets(id) ON DELETE CASCADE;
ALTER TABLE public.ticket_ratings ADD CONSTRAINT ticket_ratings_ticket_id_fkey FOREIGN KEY (ticket_id) REFERENCES tickets(id) ON DELETE CASCADE;
ALTER TABLE public.ticket_ratings ADD CONSTRAINT ticket_ratings_user_id_fkey FOREIGN KEY (user_id) REFERENCES profiles(id);
ALTER TABLE public.tickets ADD CONSTRAINT tickets_assignee_id_fkey FOREIGN KEY (assignee_id) REFERENCES profiles(id);
ALTER TABLE public.tickets ADD CONSTRAINT tickets_department_id_fkey FOREIGN KEY (department_id) REFERENCES departments(id);
ALTER TABLE public.tickets ADD CONSTRAINT tickets_member_profile_id_fkey FOREIGN KEY (member_profile_id) REFERENCES member_profiles(id) ON DELETE SET NULL;
ALTER TABLE public.tickets ADD CONSTRAINT tickets_requester_id_fkey FOREIGN KEY (requester_id) REFERENCES profiles(id);
ALTER TABLE public.tickets ADD CONSTRAINT tickets_store_id_fkey FOREIGN KEY (store_id) REFERENCES stores(id);

-- =====================================================================
-- 6. Indexes (beyond those created by constraints)
-- =====================================================================
CREATE INDEX broadcasts_kind_created_idx ON public.broadcasts USING btree (kind, created_at DESC);
CREATE INDEX idx_chat_messages_channel ON public.chat_messages USING btree (channel_id, created_at);
CREATE INDEX idx_dm_pair ON public.direct_messages USING btree (LEAST(sender_id, recipient_id), GREATEST(sender_id, recipient_id), created_at);
CREATE INDEX idx_dm_recipient_unread ON public.direct_messages USING btree (recipient_id, read_at);
CREATE INDEX idx_member_profiles_account ON public.member_profiles USING btree (account_id, created_at);
CREATE INDEX idx_notifications_recipient ON public.notifications USING btree (recipient_id, is_read);
CREATE UNIQUE INDEX notifications_sampark_note_recipient_uk ON public.notifications USING btree (recipient_id, sampark_note_id) WHERE (sampark_note_id IS NOT NULL);
CREATE UNIQUE INDEX poc_feedback_user_unique ON public.poc_feedback USING btree (user_id);
CREATE INDEX idx_sampark_tech_rita ON public.sampark_technicians USING btree (rita_profile_id);
CREATE INDEX idx_sampark_tech_online ON public.sampark_technicians USING btree (online);
CREATE INDEX idx_webhook_hits_time ON public.sampark_webhook_hits USING btree (received_at DESC);
CREATE UNIQUE INDEX ticket_comments_sampark_note_uidx ON public.ticket_comments USING btree (sampark_note_id) WHERE (sampark_note_id IS NOT NULL);
CREATE UNIQUE INDEX ticket_ratings_ticket_unique ON public.ticket_ratings USING btree (ticket_id);
CREATE INDEX idx_tickets_store ON public.tickets USING btree (store_id);
CREATE INDEX idx_tickets_assignee ON public.tickets USING btree (assignee_id);
CREATE INDEX idx_tickets_sla_breached ON public.tickets USING btree (sla_breached) WHERE (sla_breached = true);

-- =====================================================================
-- 7. Sequence positions as of export (a data load with pg_dump also restores these)
-- =====================================================================
SELECT setval('public.promotions_seq_seq', 5, true);
SELECT setval('public.sampark_webhook_hits_id_seq', 9766, true);
SELECT setval('public.ticket_number_seq', 1141, true);

-- =====================================================================
-- 8. Functions
--    Azure: the three notify_* functions no longer call HTTP (pg_net is not available on
--    Azure). They write to public.outbox_events; an Azure Function drains the outbox.
--    Their original Supabase bodies are in supabase_schema_exact.sql.
-- =====================================================================
CREATE OR REPLACE FUNCTION public.admin_get_integration_settings()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  r integration_settings;
begin
  if not is_current_user_admin() then
    raise exception 'Not authorized';
  end if;

  select * into r from integration_settings where id = 1;

  return jsonb_build_object(
    'd365_client_id',          r.d365_client_id,
    'd365_tenant_id',          r.d365_tenant_id,
    'd365_resource_url',       r.d365_resource_url,
    'd365_warehouse',          r.d365_warehouse,
    'd365_client_secret_set',  (r.d365_client_secret is not null and r.d365_client_secret <> ''),
    'azure_client_id',         r.azure_client_id,
    'azure_tenant_url',        r.azure_tenant_url,
    'azure_enabled',           r.azure_enabled,
    'azure_client_secret_set', (r.azure_client_secret is not null and r.azure_client_secret <> ''),
    'updated_at',              r.updated_at
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.admin_save_integration_settings(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if not is_current_user_admin() then
    raise exception 'Not authorized';
  end if;

  update integration_settings set
    d365_client_id      = case when p ? 'd365_client_id'    then p->>'d365_client_id'    else d365_client_id    end,
    d365_tenant_id      = case when p ? 'd365_tenant_id'    then p->>'d365_tenant_id'    else d365_tenant_id    end,
    d365_resource_url   = case when p ? 'd365_resource_url' then coalesce(nullif(p->>'d365_resource_url',''), 'https://novel.operations.dynamics.com') else d365_resource_url end,
    d365_warehouse      = case when p ? 'd365_warehouse'    then coalesce(nullif(p->>'d365_warehouse',''), 'NS0001') else d365_warehouse end,
    d365_client_secret  = case when coalesce(p->>'d365_client_secret','')  <> '' then p->>'d365_client_secret'  else d365_client_secret  end,
    azure_client_id     = case when p ? 'azure_client_id'   then p->>'azure_client_id'   else azure_client_id   end,
    azure_tenant_url    = case when p ? 'azure_tenant_url'  then p->>'azure_tenant_url'  else azure_tenant_url  end,
    azure_enabled       = case when p ? 'azure_enabled'     then (p->>'azure_enabled')::boolean else azure_enabled end,
    azure_client_secret = case when coalesce(p->>'azure_client_secret','') <> '' then p->>'azure_client_secret' else azure_client_secret end,
    updated_at          = now(),
    updated_by          = auth.uid()
  where id = 1;

  return admin_get_integration_settings();
end;
$function$;

CREATE OR REPLACE FUNCTION public.create_bot_channel()
 RETURNS chat_channels
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  ch chat_channels;
begin
  if auth.uid() is null then
    raise exception 'Not authenticated';
  end if;

  -- Reuse an existing bot channel for this user if one already exists.
  select c.* into ch
  from chat_channels c
  join chat_participants p on p.channel_id = c.id
  where c.type = 'bot' and p.profile_id = auth.uid()
  limit 1;
  if found then
    return ch;
  end if;

  insert into chat_channels (type, store_id) values ('bot', null) returning * into ch;
  insert into chat_participants (channel_id, profile_id) values (ch.id, auth.uid());
  return ch;
end;
$function$;

CREATE OR REPLACE FUNCTION public.current_role_is(roles user_role[])
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (
    select 1 from profiles
    where id = (select auth.uid())
    and (
      role = any(roles)
      or (role = 'ops_manager'::user_role      and 'manager'::user_role = any(roles))
      or (role = 'in_store_manager'::user_role and 'user'::user_role    = any(roles))
    )
  );
$function$;

CREATE OR REPLACE FUNCTION public.current_store_id()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select store_id from profiles where id = (select auth.uid());
$function$;

CREATE OR REPLACE FUNCTION public.handle_new_sso_user()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  guessed_name text := coalesce(
    nullif(meta->>'name', ''),
    nullif(meta->>'full_name', ''),
    split_part(new.email, '@', 1)
  );
  first text := coalesce(nullif(meta->>'given_name', ''), split_part(guessed_name, ' ', 1));
  last text := coalesce(
    nullif(meta->>'family_name', ''),
    nullif(trim(substr(guessed_name, length(first) + 1)), ''),
    'User'
  );
begin
  if new.raw_app_meta_data->>'provider' = 'email' then
    return new;
  end if;

  insert into profiles (id, first_name, last_name, role, approval_status, is_active)
  values (new.id, first, last, 'user', 'approved', true)
  on conflict (id) do nothing;

  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.is_current_user_admin()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select exists (
    select 1 from profiles
    where id = auth.uid() and role = 'admin'
  );
$function$;

CREATE OR REPLACE FUNCTION public.notify_broadcast_push()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- Azure: was net.http_post(.../functions/v1/send-push). Queued for the outbox dispatcher.
  insert into public.outbox_events (topic, payload)
  values ('send-push', jsonb_build_object(
    'title', new.title,
    'body', new.body,
    'store_ids', coalesce(new.target_store_ids,
                          case when new.target_store_id is not null then array[new.target_store_id] else null end)));
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.notify_comment_to_sampark()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- Not attached to any trigger in production (chat moved to Sampark); kept for completeness.
  if new.sampark_note_id is null and new.author_id is not null and coalesce(new.is_internal,false) = false then
    insert into public.outbox_events (topic, payload)
    values ('sampark-comment-push', jsonb_build_object('comment_id', new.id));
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.notify_notification_push()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  -- Same de-duplication as production: an identical alert to the same recipient
  -- within 6 hours keeps the row but sends no second OS push.
  if exists (
    select 1 from public.notifications n
    where n.recipient_id = new.recipient_id
      and n.title = new.title
      and coalesce(n.body, '') = coalesce(new.body, '')
      and coalesce(n.sampark_note_id, '') = coalesce(new.sampark_note_id, '')
      and n.id <> new.id
      and n.created_at > now() - interval '6 hours'
  ) then
    return new;
  end if;
  -- Azure: was net.http_post(.../functions/v1/send-push). Queued for the outbox dispatcher.
  insert into public.outbox_events (topic, payload)
  values ('send-push', jsonb_build_object(
    'title', new.title,
    'body', new.body,
    'user_ids', array[new.recipient_id],
    'data', jsonb_build_object('ticketId', new.ticket_id)));
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.notify_ticket_comment()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_requester_id uuid;
  v_assignee_id  uuid;
  v_display_id   text;
  v_ticket_num   text;
  v_author_name  text;
  v_body_snippet text;
  v_title        text;
begin
  -- Internal notes never notify the requester (only staff see them).
  if new.is_internal then
    return new;
  end if;

  select t.requester_id, t.assignee_id,
         coalesce(t.sampark_display_id, t.ticket_number)
    into v_requester_id, v_assignee_id, v_display_id
  from public.tickets t
  where t.id = new.ticket_id;

  -- Author name: RITA profile when the comment was written in-app, otherwise
  -- the Sampark-side name preserved on the comment row itself.
  if new.author_id is not null then
    select coalesce(p.display_name, 'Someone')
      into v_author_name
    from public.profiles p
    where p.id = new.author_id;
  else
    v_author_name := coalesce(nullif(new.external_author, ''), 'Support');
  end if;

  v_ticket_num := coalesce(nullif(v_display_id, ''), 'ticket');
  -- Trim the body to something readable in a notification banner (WhatsApp's
  -- own limit is ~65 chars; we go a bit higher and let the OS ellipsize).
  v_body_snippet := substring(coalesce(new.body, '') from 1 for 140);
  v_title := v_author_name || ' commented on #' || v_ticket_num;

  -- Fan out to requester + assignee, excluding the author (if any) from
  -- being pinged for their own message. A distinct-CTE dedupes when
  -- requester == assignee. When author_id is null (Sampark-mirrored),
  -- both recipients are eligible.
  insert into public.notifications (recipient_id, ticket_id, title, body, type)
  select distinct r.recipient_id, new.ticket_id, v_title, v_body_snippet, 'ticket_comment'::notification_type
  from (
    select v_requester_id as recipient_id
      where v_requester_id is not null
        and (new.author_id is null or v_requester_id <> new.author_id)
    union
    select v_assignee_id as recipient_id
      where v_assignee_id is not null
        and (new.author_id is null or v_assignee_id <> new.author_id)
  ) r
  where r.recipient_id is not null;

  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.set_ticket_resolved_at()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if new.status = 'resolved' and (old.status is distinct from 'resolved') and new.resolved_at is null then
    new.resolved_at := now();
  end if;
  if new.status <> 'resolved' and old.status = 'resolved' then
    new.resolved_at := null;
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.set_updated_at()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  new.updated_at = now();
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.submit_checklist(p_submission_id uuid)
 RETURNS TABLE(total_score numeric, passed boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_store_id text;
  v_avg numeric;
begin
  select store_id into v_store_id from checklist_submissions where id = p_submission_id;
  if v_store_id is null then
    raise exception 'submission not found';
  end if;
  if v_store_id <> current_store_id() and not current_role_is(array['admin']::user_role[]) then
    raise exception 'not authorized for this store';
  end if;

  update checklist_answers a
  set resolved_score = case
        when q.is_scored = false then null
        when a.answer_value = 'yes' then q.score_if_yes
        when a.answer_value = 'no' then q.score_if_no
        when a.answer_value = 'na' then q.score_if_na
        else null
      end,
      updated_at = now()
  from checklist_questions q
  where a.question_id = q.id and a.submission_id = p_submission_id;

  select avg(a.resolved_score) into v_avg
  from checklist_answers a
  join checklist_questions q on q.id = a.question_id
  where a.submission_id = p_submission_id
    and q.is_scored = true
    and a.answer_value <> 'na';

  update checklist_submissions
  set status = 'submitted',
      submitted_at = now(),
      total_score = v_avg,
      passed = (v_avg is not null and v_avg >= 50)
  where id = p_submission_id;

  return query select cs.total_score, cs.passed from checklist_submissions cs where cs.id = p_submission_id;
end;
$function$;

-- =====================================================================
-- 9. Triggers
-- =====================================================================
CREATE TRIGGER on_auth_user_created_sso AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION handle_new_sso_user();
CREATE TRIGGER broadcast_push AFTER INSERT ON public.broadcasts FOR EACH ROW EXECUTE FUNCTION notify_broadcast_push();
CREATE TRIGGER notification_push AFTER INSERT ON public.notifications FOR EACH ROW EXECUTE FUNCTION notify_notification_push();
CREATE TRIGGER tickets_set_resolved_at BEFORE UPDATE OF status ON public.tickets FOR EACH ROW EXECUTE FUNCTION set_ticket_resolved_at();
CREATE TRIGGER tickets_set_updated_at BEFORE UPDATE ON public.tickets FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- =====================================================================
-- 10. Row-Level Security: enable on every table, then policies
-- =====================================================================
ALTER TABLE public.account_audit_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.broadcast_reads ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.broadcasts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_channels ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_participants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.checklist_answers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.checklist_questions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.checklist_submissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.checklist_templates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.departments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.direct_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.gold_rates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.integration_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.member_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.poc_feedback ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.promotions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sampark_technicians ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sampark_webhook_hits ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stores ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ticket_attachments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ticket_audit_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ticket_categories ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ticket_comments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ticket_ratings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.workers ENABLE ROW LEVEL SECURITY;
CREATE POLICY "account_audit: admin insert" ON public.account_audit_log AS PERMISSIVE FOR INSERT TO public
  WITH CHECK (current_role_is(ARRAY['admin'::user_role]));
CREATE POLICY "account_audit: admin read" ON public.account_audit_log AS PERMISSIVE FOR SELECT TO public
  USING (current_role_is(ARRAY['admin'::user_role]));
CREATE POLICY "broadcast_reads: own insert" ON public.broadcast_reads AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((user_id = auth.uid()));
CREATE POLICY "broadcast_reads: own read" ON public.broadcast_reads AS PERMISSIVE FOR SELECT TO public
  USING ((user_id = auth.uid()));
CREATE POLICY "broadcasts: read all" ON public.broadcasts AS PERMISSIVE FOR SELECT TO public
  USING ((auth.uid() IS NOT NULL));
CREATE POLICY "broadcasts: staff insert" ON public.broadcasts AS PERMISSIVE FOR INSERT TO public
  WITH CHECK (current_role_is(ARRAY['admin'::user_role, 'manager'::user_role, 'technician'::user_role]));
CREATE POLICY "chat_channels: insert own" ON public.chat_channels AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((auth.uid() IS NOT NULL));
CREATE POLICY "chat_channels: read if participant or group in own store" ON public.chat_channels AS PERMISSIVE FOR SELECT TO public
  USING (((EXISTS ( SELECT 1
   FROM chat_participants p
  WHERE ((p.channel_id = p.id) AND (p.profile_id = auth.uid())))) OR ((type = 'group'::chat_channel_type) AND (store_id = current_store_id()))));
CREATE POLICY "chat_messages: insert" ON public.chat_messages AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((EXISTS ( SELECT 1
   FROM chat_channels c
  WHERE ((c.id = chat_messages.channel_id) AND ((EXISTS ( SELECT 1
           FROM chat_participants p
          WHERE ((p.channel_id = c.id) AND (p.profile_id = auth.uid())))) OR ((c.type = 'group'::chat_channel_type) AND (c.store_id = current_store_id())))))));
CREATE POLICY "chat_messages: read" ON public.chat_messages AS PERMISSIVE FOR SELECT TO public
  USING ((EXISTS ( SELECT 1
   FROM chat_channels c
  WHERE ((c.id = chat_messages.channel_id) AND ((EXISTS ( SELECT 1
           FROM chat_participants p
          WHERE ((p.channel_id = c.id) AND (p.profile_id = auth.uid())))) OR ((c.type = 'group'::chat_channel_type) AND (c.store_id = current_store_id())))))));
CREATE POLICY "chat_participants: insert own" ON public.chat_participants AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((profile_id = auth.uid()));
CREATE POLICY "chat_participants: read own" ON public.chat_participants AS PERMISSIVE FOR SELECT TO public
  USING ((profile_id = auth.uid()));
CREATE POLICY "checklist_answers: isr read own submission" ON public.checklist_answers AS PERMISSIVE FOR SELECT TO public
  USING ((current_role_is(ARRAY['in_store_manager'::user_role]) AND (EXISTS ( SELECT 1
   FROM checklist_submissions s
  WHERE ((s.id = checklist_answers.submission_id) AND (s.store_id = current_store_id()))))));
CREATE POLICY "checklist_answers: isr update own submission" ON public.checklist_answers AS PERMISSIVE FOR UPDATE TO public
  USING ((current_role_is(ARRAY['in_store_manager'::user_role, 'admin'::user_role]) AND (EXISTS ( SELECT 1
   FROM checklist_submissions s
  WHERE ((s.id = checklist_answers.submission_id) AND (s.store_id = current_store_id()))))))
  WITH CHECK ((current_role_is(ARRAY['in_store_manager'::user_role, 'admin'::user_role]) AND (EXISTS ( SELECT 1
   FROM checklist_submissions s
  WHERE ((s.id = checklist_answers.submission_id) AND (s.store_id = current_store_id()))))));
CREATE POLICY "checklist_answers: isr write own submission" ON public.checklist_answers AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((current_role_is(ARRAY['in_store_manager'::user_role, 'admin'::user_role]) AND (EXISTS ( SELECT 1
   FROM checklist_submissions s
  WHERE ((s.id = checklist_answers.submission_id) AND (s.store_id = current_store_id()))))));
CREATE POLICY "checklist_answers: ops read all" ON public.checklist_answers AS PERMISSIVE FOR SELECT TO public
  USING (current_role_is(ARRAY['ops_manager'::user_role, 'admin'::user_role]));
CREATE POLICY "checklist_questions: admin write" ON public.checklist_questions AS PERMISSIVE FOR ALL TO public
  USING (current_role_is(ARRAY['admin'::user_role]))
  WITH CHECK (current_role_is(ARRAY['admin'::user_role]));
CREATE POLICY "checklist_questions: read" ON public.checklist_questions AS PERMISSIVE FOR SELECT TO authenticated
  USING (true);
CREATE POLICY "checklist_submissions: isr read own store" ON public.checklist_submissions AS PERMISSIVE FOR SELECT TO public
  USING ((current_role_is(ARRAY['in_store_manager'::user_role]) AND (store_id = current_store_id())));
CREATE POLICY "checklist_submissions: isr update own store" ON public.checklist_submissions AS PERMISSIVE FOR UPDATE TO public
  USING ((current_role_is(ARRAY['in_store_manager'::user_role, 'admin'::user_role]) AND (store_id = current_store_id())))
  WITH CHECK ((current_role_is(ARRAY['in_store_manager'::user_role, 'admin'::user_role]) AND (store_id = current_store_id())));
CREATE POLICY "checklist_submissions: isr write own store" ON public.checklist_submissions AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((current_role_is(ARRAY['in_store_manager'::user_role, 'admin'::user_role]) AND (store_id = current_store_id())));
CREATE POLICY "checklist_submissions: ops read all" ON public.checklist_submissions AS PERMISSIVE FOR SELECT TO public
  USING (current_role_is(ARRAY['ops_manager'::user_role, 'admin'::user_role]));
CREATE POLICY "checklist_templates: admin write" ON public.checklist_templates AS PERMISSIVE FOR ALL TO public
  USING (current_role_is(ARRAY['admin'::user_role]))
  WITH CHECK (current_role_is(ARRAY['admin'::user_role]));
CREATE POLICY "checklist_templates: read" ON public.checklist_templates AS PERMISSIVE FOR SELECT TO authenticated
  USING (true);
CREATE POLICY "departments: admin write" ON public.departments AS PERMISSIVE FOR ALL TO public
  USING (current_role_is(ARRAY['admin'::user_role]));
CREATE POLICY "departments: read all" ON public.departments AS PERMISSIVE FOR SELECT TO public
  USING ((auth.uid() IS NOT NULL));
CREATE POLICY "dm: participant read" ON public.direct_messages AS PERMISSIVE FOR SELECT TO public
  USING (((sender_id = ( SELECT auth.uid() AS uid)) OR (recipient_id = ( SELECT auth.uid() AS uid))));
CREATE POLICY "dm: recipient update" ON public.direct_messages AS PERMISSIVE FOR UPDATE TO public
  USING ((recipient_id = ( SELECT auth.uid() AS uid)));
CREATE POLICY "dm: sender insert" ON public.direct_messages AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((sender_id = ( SELECT auth.uid() AS uid)));
CREATE POLICY "gold_rates: authenticated read" ON public.gold_rates AS PERMISSIVE FOR SELECT TO authenticated
  USING (true);
CREATE POLICY "member_profiles: own delete" ON public.member_profiles AS PERMISSIVE FOR DELETE TO public
  USING ((account_id = ( SELECT auth.uid() AS uid)));
CREATE POLICY "member_profiles: own insert" ON public.member_profiles AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((account_id = ( SELECT auth.uid() AS uid)));
CREATE POLICY "member_profiles: own read" ON public.member_profiles AS PERMISSIVE FOR SELECT TO public
  USING ((account_id = ( SELECT auth.uid() AS uid)));
CREATE POLICY "member_profiles: own update" ON public.member_profiles AS PERMISSIVE FOR UPDATE TO public
  USING ((account_id = ( SELECT auth.uid() AS uid)));
CREATE POLICY "notifications: insert any" ON public.notifications AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((auth.uid() IS NOT NULL));
CREATE POLICY "notifications: own delete" ON public.notifications AS PERMISSIVE FOR DELETE TO public
  USING ((recipient_id = ( SELECT auth.uid() AS uid)));
CREATE POLICY "notifications: own read" ON public.notifications AS PERMISSIVE FOR SELECT TO public
  USING ((recipient_id = auth.uid()));
CREATE POLICY "notifications: own update" ON public.notifications AS PERMISSIVE FOR UPDATE TO public
  USING ((recipient_id = auth.uid()));
CREATE POLICY "Users can insert their own feedback" ON public.poc_feedback AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((auth.uid() = user_id));
CREATE POLICY "Users can update their own feedback" ON public.poc_feedback AS PERMISSIVE FOR UPDATE TO public
  USING ((auth.uid() = user_id));
CREATE POLICY "Users can view their own feedback" ON public.poc_feedback AS PERMISSIVE FOR SELECT TO public
  USING (((auth.uid() = user_id) OR current_role_is(ARRAY['admin'::user_role, 'ops_manager'::user_role, 'manager'::user_role])));
CREATE POLICY "poc_feedback: staff read all" ON public.poc_feedback AS PERMISSIVE FOR SELECT TO public
  USING (current_role_is(ARRAY['admin'::user_role, 'manager'::user_role]));
CREATE POLICY "profiles: admin manage" ON public.profiles AS PERMISSIVE FOR ALL TO public
  USING (current_role_is(ARRAY['admin'::user_role]));
CREATE POLICY "profiles: self insert" ON public.profiles AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((id = auth.uid()));
CREATE POLICY "profiles: self read" ON public.profiles AS PERMISSIVE FOR SELECT TO public
  USING ((id = auth.uid()));
CREATE POLICY "profiles: self update" ON public.profiles AS PERMISSIVE FOR UPDATE TO public
  USING ((id = auth.uid()));
CREATE POLICY "profiles: staff read all" ON public.profiles AS PERMISSIVE FOR SELECT TO public
  USING (current_role_is(ARRAY['admin'::user_role, 'manager'::user_role, 'technician'::user_role]));
CREATE POLICY promotions_read ON public.promotions AS PERMISSIVE FOR SELECT TO authenticated
  USING (true);
CREATE POLICY promotions_update ON public.promotions AS PERMISSIVE FOR UPDATE TO public
  USING (current_role_is(ARRAY['admin'::user_role, 'manager'::user_role]))
  WITH CHECK (current_role_is(ARRAY['admin'::user_role, 'manager'::user_role]));
CREATE POLICY promotions_write ON public.promotions AS PERMISSIVE FOR INSERT TO public
  WITH CHECK (current_role_is(ARRAY['admin'::user_role, 'manager'::user_role]));
CREATE POLICY "sampark_technicians: read" ON public.sampark_technicians AS PERMISSIVE FOR SELECT TO public
  USING ((( SELECT auth.uid() AS uid) IS NOT NULL));
CREATE POLICY "stores: admin write" ON public.stores AS PERMISSIVE FOR ALL TO public
  USING (current_role_is(ARRAY['admin'::user_role]));
CREATE POLICY "stores: read all" ON public.stores AS PERMISSIVE FOR SELECT TO authenticated
  USING (true);
CREATE POLICY "attachments: insert via ticket" ON public.ticket_attachments AS PERMISSIVE FOR INSERT TO public
  WITH CHECK (((EXISTS ( SELECT 1
   FROM tickets t
  WHERE ((t.id = ticket_attachments.ticket_id) AND (t.requester_id = auth.uid())))) OR current_role_is(ARRAY['admin'::user_role, 'technician'::user_role])));
CREATE POLICY "attachments: read via ticket" ON public.ticket_attachments AS PERMISSIVE FOR SELECT TO public
  USING ((EXISTS ( SELECT 1
   FROM tickets t
  WHERE ((t.id = ticket_attachments.ticket_id) AND ((t.requester_id = auth.uid()) OR current_role_is(ARRAY['admin'::user_role, 'technician'::user_role]) OR (current_role_is(ARRAY['manager'::user_role]) AND (t.store_id = current_store_id())))))));
CREATE POLICY "audit: insert" ON public.ticket_audit_log AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((auth.uid() IS NOT NULL));
CREATE POLICY "audit: read via ticket" ON public.ticket_audit_log AS PERMISSIVE FOR SELECT TO public
  USING ((EXISTS ( SELECT 1
   FROM tickets t
  WHERE ((t.id = ticket_audit_log.ticket_id) AND ((t.requester_id = auth.uid()) OR current_role_is(ARRAY['admin'::user_role, 'technician'::user_role, 'manager'::user_role]))))));
CREATE POLICY ticket_categories_read ON public.ticket_categories AS PERMISSIVE FOR SELECT TO authenticated
  USING (true);
CREATE POLICY "comments: insert own" ON public.ticket_comments AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((author_id = auth.uid()));
CREATE POLICY "comments: read non-internal or staff" ON public.ticket_comments AS PERMISSIVE FOR SELECT TO public
  USING (((NOT is_internal) OR current_role_is(ARRAY['admin'::user_role, 'technician'::user_role, 'manager'::user_role])));
CREATE POLICY "Users can insert their own rating" ON public.ticket_ratings AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((auth.uid() = user_id));
CREATE POLICY "Users can update their own rating" ON public.ticket_ratings AS PERMISSIVE FOR UPDATE TO public
  USING ((auth.uid() = user_id));
CREATE POLICY "Users can view ratings" ON public.ticket_ratings AS PERMISSIVE FOR SELECT TO public
  USING (((auth.uid() = user_id) OR current_role_is(ARRAY['admin'::user_role, 'ops_manager'::user_role, 'manager'::user_role])));
CREATE POLICY "tickets: manager read store" ON public.tickets AS PERMISSIVE FOR SELECT TO public
  USING ((current_role_is(ARRAY['manager'::user_role]) AND (store_id = current_store_id())));
CREATE POLICY "tickets: manager update store" ON public.tickets AS PERMISSIVE FOR UPDATE TO public
  USING ((current_role_is(ARRAY['manager'::user_role]) AND (store_id = current_store_id())));
CREATE POLICY "tickets: own insert" ON public.tickets AS PERMISSIVE FOR INSERT TO public
  WITH CHECK ((requester_id = auth.uid()));
CREATE POLICY "tickets: own read" ON public.tickets AS PERMISSIVE FOR SELECT TO public
  USING ((requester_id = auth.uid()));
CREATE POLICY "tickets: staff delete" ON public.tickets AS PERMISSIVE FOR DELETE TO public
  USING (current_role_is(ARRAY['admin'::user_role, 'technician'::user_role]));
CREATE POLICY "tickets: staff read all" ON public.tickets AS PERMISSIVE FOR SELECT TO public
  USING (current_role_is(ARRAY['admin'::user_role, 'technician'::user_role]));
CREATE POLICY "tickets: staff update" ON public.tickets AS PERMISSIVE FOR UPDATE TO public
  USING (current_role_is(ARRAY['admin'::user_role, 'technician'::user_role]));
CREATE POLICY "tickets: store tablet read store" ON public.tickets AS PERMISSIVE FOR SELECT TO public
  USING (((store_id = current_store_id()) AND (EXISTS ( SELECT 1
   FROM profiles p
  WHERE ((p.id = auth.uid()) AND (p.designation = 'Store Tablet'::text))))));
CREATE POLICY "tickets: store user read" ON public.tickets AS PERMISSIVE FOR SELECT TO public
  USING ((current_role_is(ARRAY['user'::user_role, 'in_store_manager'::user_role]) AND (store_id = current_store_id()) AND (current_store_id() !~~ 'HO-%'::text)));
CREATE POLICY workers_read ON public.workers AS PERMISSIVE FOR SELECT TO authenticated
  USING (true);

-- Storage policies (Supabase storage.objects) are NOT applied on Azure: attachments move to Azure Blob
-- Storage, where access is controlled with SAS tokens issued by an Azure Function. For reference:
--   checklist files: read: SELECT to authenticated using (bucket_id = 'checklist-attachments'::text) check -
--   checklist files: upload: INSERT to authenticated using - check (bucket_id = 'checklist-attachments'::text)
--   ticket files: delete: DELETE to authenticated using (bucket_id = 'ticket-attachments'::text) check -
--   ticket files: read: SELECT to authenticated using (bucket_id = 'ticket-attachments'::text) check -
--   ticket files: upload: INSERT to authenticated using - check (bucket_id = 'ticket-attachments'::text)

-- =====================================================================
-- 11. Table privileges for API roles (RLS still filters rows)
-- =====================================================================
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.account_audit_log TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.broadcast_reads TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.broadcasts TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.chat_channels TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.chat_messages TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.chat_participants TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_answers TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_questions TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_submissions TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_templates TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.departments TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.direct_messages TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.gold_rates TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.integration_settings TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.member_profiles TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.notifications TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.poc_feedback TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.profiles TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.promotions TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.sampark_technicians TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.stores TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_attachments TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_audit_log TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_categories TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_comments TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_ratings TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.tickets TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.workers TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.account_audit_log TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.broadcast_reads TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.broadcasts TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.chat_channels TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.chat_messages TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.chat_participants TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_answers TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_questions TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_submissions TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_templates TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.departments TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.direct_messages TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.gold_rates TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.integration_settings TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.member_profiles TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.notifications TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.poc_feedback TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.profiles TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.promotions TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.sampark_technicians TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.stores TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_attachments TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_audit_log TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_categories TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_comments TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_ratings TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.tickets TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.workers TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.account_audit_log TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.broadcast_reads TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.broadcasts TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.chat_channels TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.chat_messages TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.chat_participants TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_answers TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_questions TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_submissions TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.checklist_templates TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.departments TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.direct_messages TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.gold_rates TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.integration_settings TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.member_profiles TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.notifications TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.poc_feedback TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.profiles TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.promotions TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.sampark_technicians TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.sampark_webhook_hits TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.stores TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_attachments TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_audit_log TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_categories TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_comments TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.ticket_ratings TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.tickets TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON public.workers TO service_role;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO anon, authenticated, service_role;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO anon, authenticated, service_role;

COMMIT;
