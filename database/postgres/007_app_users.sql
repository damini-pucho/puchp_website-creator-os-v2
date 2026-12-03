-- ============================================================================
-- Website Creator OS V2 — sign-in accounts (run after 001/002/003)
--
-- Adds app_users (one row per person who signs in), password hashing in plain SQL, and two functions
-- the app calls through the data API:
--   POST /api/db/rpc/app_login            {"email": "...", "password": "..."}
--        → {"ok": true, "name", "email", "role", "token", "expires_in"}  or  {"ok": false[, "locked": true]}
--   POST /api/db/rpc/app_change_password  {"email": "...", "current_password": "...", "new_password": "..."}
--        → {"ok": true}  or  {"ok": false, "reason": "..."}
--   POST /api/db/rpc/app_list_users       {"token": "..."}  → {"ok": true, "users": [{name, email, role, status, last_login_at}]}
--   POST /api/db/rpc/app_logout           {"token": "..."}  → {"ok": true}
-- The password hash never leaves the database; app_sessions keeps only a hash of each session token.
-- nginx keeps /api/db/app_users, /api/db/app_sessions and every other /rpc/ function off the public API.
--
-- Managed-database safe (CP Portal "Pucho DB (managed)", RDS PostgreSQL 13+):
--   * no CREATE EXTENSION — hashing uses the built-in sha256(): a random 128-bit salt per user and
--     20,000 rounds, stored as  sha256i$<rounds>$<salt>$<hex>;
--   * no CREATE ROLE — the wco_web grants run only when that role exists (NOTICE otherwise);
--   * one transaction, safe to run twice: IF NOT EXISTS, CREATE OR REPLACE, ON CONFLICT DO NOTHING.
--     A second run never resets a password someone has changed.
--
-- Seed accounts (TEST-LEVEL passwords — change them before real use; only their hashes are below):
--   admin@pucho.ai  Admin     owner@pucho.ai  Owner     editor@pucho.ai  Editor     viewer@pucho.ai  Viewer
--
-- Run in pgAdmin (Query Tool on the app's database) or:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f 007_app_users.sql
-- ============================================================================

BEGIN;

-- Same trigger function as 001_schema.sql (kept here so this file also runs on its own)
CREATE OR REPLACE FUNCTION set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := NOW();
  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------------------------
-- 1. app_users
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS app_users (
  id              TEXT PRIMARY KEY DEFAULT ('usr-' || gen_random_uuid()::text),
  workspace_id    UUID        DEFAULT '11111111-1111-1111-1111-111111111111'::uuid,
  email           TEXT        NOT NULL,
  name            TEXT        NOT NULL DEFAULT '',
  role            TEXT        NOT NULL DEFAULT 'Viewer',
  password_hash   TEXT        NOT NULL,
  is_active       BOOLEAN     NOT NULL DEFAULT TRUE,
  failed_attempts INTEGER     NOT NULL DEFAULT 0,
  locked_until    TIMESTAMPTZ,
  last_login_at   TIMESTAMPTZ,
  created_at      TIMESTAMPTZ DEFAULT NOW(),
  updated_at      TIMESTAMPTZ DEFAULT NOW(),
  CONSTRAINT app_users_email_normalised CHECK (email = lower(btrim(email)) AND email <> ''),
  CONSTRAINT app_users_role_check       CHECK (role IN ('Admin', 'Owner', 'Editor', 'Viewer'))
);

CREATE UNIQUE INDEX IF NOT EXISTS app_users_email_key ON app_users (email);

DROP TRIGGER IF EXISTS trg_app_users_updated_at ON app_users;
CREATE TRIGGER trg_app_users_updated_at BEFORE UPDATE ON app_users
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- One row per signed-in browser: app_login hands out a random token (only its sha256 is stored here);
-- app_list_users and app_logout take that token. Expires after 12 hours, like the app's own session.
CREATE TABLE IF NOT EXISTS app_sessions (
  token_hash  TEXT PRIMARY KEY,
  user_id     TEXT        NOT NULL REFERENCES app_users (id) ON DELETE CASCADE,
  created_at  TIMESTAMPTZ DEFAULT NOW(),
  expires_at  TIMESTAMPTZ NOT NULL
);

CREATE INDEX IF NOT EXISTS app_sessions_user_idx ON app_sessions (user_id);

-- ----------------------------------------------------------------------------
-- 2. Password hashing (built-in sha256 only)
-- ----------------------------------------------------------------------------
-- h1 = sha256(salt || ':' || password); h(n) = sha256(h(n-1) || salt); hex of the last round
CREATE OR REPLACE FUNCTION app_password_hash(p_password TEXT, p_salt TEXT, p_rounds INTEGER)
RETURNS TEXT
LANGUAGE plpgsql IMMUTABLE STRICT AS $fn$
DECLARE
  h BYTEA;
  salt_bytes BYTEA := convert_to(p_salt, 'UTF8');
BEGIN
  h := sha256(convert_to(p_salt || ':' || p_password, 'UTF8'));
  FOR i IN 2..p_rounds LOOP
    h := sha256(h || salt_bytes);
  END LOOP;
  RETURN encode(h, 'hex');
END;
$fn$;

-- A new stored value with a fresh random salt (gen_random_uuid() is built into PostgreSQL 13+)
CREATE OR REPLACE FUNCTION app_password_make(p_password TEXT)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE STRICT AS $fn$
DECLARE
  salt TEXT := replace(gen_random_uuid()::text, '-', '');
  rounds INTEGER := 20000;
BEGIN
  RETURN 'sha256i$' || rounds || '$' || salt || '$' || app_password_hash(p_password, salt, rounds);
END;
$fn$;

-- true when the password matches the stored value
CREATE OR REPLACE FUNCTION app_password_check(p_password TEXT, p_stored TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql IMMUTABLE AS $fn$
DECLARE
  rounds INTEGER;
BEGIN
  IF p_password IS NULL OR p_stored IS NULL OR split_part(p_stored, '$', 1) <> 'sha256i' THEN
    RETURN FALSE;
  END IF;
  rounds := split_part(p_stored, '$', 2)::INTEGER;
  RETURN app_password_hash(p_password, split_part(p_stored, '$', 3), rounds) = split_part(p_stored, '$', 4);
EXCEPTION WHEN invalid_text_representation THEN
  RETURN FALSE;
END;
$fn$;

-- ----------------------------------------------------------------------------
-- 3. Sign-in: 5 wrong passwords lock the account for 15 minutes. An unknown email costs the same work
--    and gets the same answer as a wrong password, so the reply does not reveal which emails exist.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app_login(email TEXT, password TEXT)
RETURNS JSON
LANGUAGE plpgsql VOLATILE SECURITY DEFINER AS $fn$
#variable_conflict use_variable
DECLARE
  u app_users%ROWTYPE;
  wanted TEXT := lower(btrim(coalesce(app_login.email, '')));
  tok TEXT;
BEGIN
  SELECT * INTO u FROM app_users AS a WHERE a.email = wanted AND a.is_active FOR UPDATE;

  IF NOT FOUND THEN
    PERFORM app_password_hash(coalesce(app_login.password, ''), 'no-such-user', 20000);
    RETURN json_build_object('ok', false);
  END IF;

  IF u.locked_until IS NOT NULL AND u.locked_until > NOW() THEN
    RETURN json_build_object('ok', false, 'locked', true,
      'retry_after_seconds', ceil(extract(epoch FROM (u.locked_until - NOW())))::INTEGER);
  END IF;

  IF NOT app_password_check(app_login.password, u.password_hash) THEN
    UPDATE app_users AS a
       SET failed_attempts = CASE WHEN u.failed_attempts + 1 >= 5 THEN 0 ELSE u.failed_attempts + 1 END,
           locked_until    = CASE WHEN u.failed_attempts + 1 >= 5 THEN NOW() + INTERVAL '15 minutes' ELSE NULL END
     WHERE a.id = u.id;
    RETURN json_build_object('ok', false);
  END IF;

  UPDATE app_users AS a
     SET failed_attempts = 0, locked_until = NULL, last_login_at = NOW()
   WHERE a.id = u.id;

  -- a fresh 256-bit session token; the database keeps only its hash
  tok := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  DELETE FROM app_sessions AS s WHERE s.expires_at < NOW();
  INSERT INTO app_sessions (token_hash, user_id, expires_at)
  VALUES (encode(sha256(convert_to(tok, 'UTF8')), 'hex'), u.id, NOW() + INTERVAL '12 hours');

  RETURN json_build_object('ok', true, 'name', u.name, 'email', u.email, 'role', u.role,
                           'token', tok, 'expires_in', 43200);
END;
$fn$;

-- The account behind a live session token (no row when the token is unknown, expired or the account is off)
CREATE OR REPLACE FUNCTION app_session_user(p_token TEXT)
RETURNS SETOF app_users
LANGUAGE sql STABLE AS $fn$
  SELECT a.*
    FROM app_sessions AS s
    JOIN app_users AS a ON a.id = s.user_id
   WHERE s.token_hash = encode(sha256(convert_to(coalesce(p_token, ''), 'UTF8')), 'hex')
     AND s.expires_at > NOW()
     AND a.is_active;
$fn$;

-- The team list for the app (Settings → Team & roles): name, email, role, status, last sign-in.
-- Needs a live session token; never returns a password hash.
CREATE OR REPLACE FUNCTION app_list_users(token TEXT)
RETURNS JSON
LANGUAGE plpgsql STABLE SECURITY DEFINER AS $fn$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM app_session_user(app_list_users.token)) THEN
    RETURN json_build_object('ok', false);
  END IF;
  RETURN json_build_object('ok', true, 'users', coalesce((
    SELECT json_agg(json_build_object(
             'name', a.name,
             'email', a.email,
             'role', a.role,
             'status', CASE WHEN NOT a.is_active THEN 'Inactive'
                            WHEN a.locked_until IS NOT NULL AND a.locked_until > NOW() THEN 'Locked'
                            ELSE 'Active' END,
             'last_login_at', a.last_login_at)
           ORDER BY array_position(ARRAY['Admin', 'Owner', 'Editor', 'Viewer'], a.role), a.email)
      FROM app_users AS a), '[]'::json));
END;
$fn$;

-- Sign-out ends the session in the database too
CREATE OR REPLACE FUNCTION app_logout(token TEXT)
RETURNS JSON
LANGUAGE plpgsql VOLATILE SECURITY DEFINER AS $fn$
BEGIN
  DELETE FROM app_sessions AS s
   WHERE s.token_hash = encode(sha256(convert_to(coalesce(app_logout.token, ''), 'UTF8')), 'hex');
  RETURN json_build_object('ok', true);
END;
$fn$;

-- Change one's own password: needs the current one (same lockout as sign-in), new one at least 6 characters
CREATE OR REPLACE FUNCTION app_change_password(email TEXT, current_password TEXT, new_password TEXT)
RETURNS JSON
LANGUAGE plpgsql VOLATILE SECURITY DEFINER AS $fn$
#variable_conflict use_variable
DECLARE
  u app_users%ROWTYPE;
  wanted TEXT := lower(btrim(coalesce(app_change_password.email, '')));
BEGIN
  IF length(coalesce(app_change_password.new_password, '')) < 6 THEN
    RETURN json_build_object('ok', false, 'reason', 'New password must be at least 6 characters long.');
  END IF;

  SELECT * INTO u FROM app_users AS a WHERE a.email = wanted AND a.is_active FOR UPDATE;
  IF NOT FOUND THEN
    PERFORM app_password_hash(coalesce(app_change_password.current_password, ''), 'no-such-user', 20000);
    RETURN json_build_object('ok', false, 'reason', 'Current password does not match.');
  END IF;

  IF u.locked_until IS NOT NULL AND u.locked_until > NOW() THEN
    RETURN json_build_object('ok', false, 'reason', 'Too many attempts. Try again later.');
  END IF;

  IF NOT app_password_check(app_change_password.current_password, u.password_hash) THEN
    UPDATE app_users AS a
       SET failed_attempts = CASE WHEN u.failed_attempts + 1 >= 5 THEN 0 ELSE u.failed_attempts + 1 END,
           locked_until    = CASE WHEN u.failed_attempts + 1 >= 5 THEN NOW() + INTERVAL '15 minutes' ELSE NULL END
     WHERE a.id = u.id;
    RETURN json_build_object('ok', false, 'reason', 'Current password does not match.');
  END IF;

  UPDATE app_users AS a
     SET password_hash = app_password_make(app_change_password.new_password), failed_attempts = 0, locked_until = NULL
   WHERE a.id = u.id;
  RETURN json_build_object('ok', true);
END;
$fn$;

-- SECURITY DEFINER functions resolve names in the schema they were created in, never a caller's
DO $$
DECLARE
  sch TEXT := current_schema();
BEGIN
  EXECUTE format('ALTER FUNCTION app_login(TEXT, TEXT) SET search_path = %I, pg_temp', sch);
  EXECUTE format('ALTER FUNCTION app_change_password(TEXT, TEXT, TEXT) SET search_path = %I, pg_temp', sch);
  EXECUTE format('ALTER FUNCTION app_list_users(TEXT) SET search_path = %I, pg_temp', sch);
  EXECUTE format('ALTER FUNCTION app_logout(TEXT) SET search_path = %I, pg_temp', sch);
END
$$;

-- ----------------------------------------------------------------------------
-- 4. Seed accounts — hashes only (TEST-LEVEL passwords, shared separately; change them before real use).
--    Existing rows are left alone, so a changed password survives a re-run.
-- ----------------------------------------------------------------------------
INSERT INTO app_users (email, name, role, password_hash) VALUES
  ('admin@pucho.ai', 'Admin', 'Admin', 'sha256i$20000$ce3ec2a5c001b0bde37162c604bd3133$2f2a3cb441f0b890207245f854a7f80a382590bb9ebd3349a08f7506d16ec63c'),
  ('owner@pucho.ai', 'Owner', 'Owner', 'sha256i$20000$53fdd8ae3c770996dc98b4ab729e3abf$8727b12698e80085b16e8bc4d78d179e4ebf7608a33c23d11e02a2362609dea9'),
  ('editor@pucho.ai', 'Editor', 'Editor', 'sha256i$20000$7c28eaf3f0890c72d0de14944867ce56$81fc275d5597cb860e7e0a7711aa29d86e10d4387c6d5e7ee3060f8597a47ba5'),
  ('viewer@pucho.ai', 'Viewer', 'Viewer', 'sha256i$20000$b57e0d5238009c67c86bcb156e984428$a6e58f7612d0aaa7c547a939e5e1de51705ba5c8c314b4d234ac4744b3957bc5')
ON CONFLICT (email) DO NOTHING;

-- ----------------------------------------------------------------------------
-- 5. Keep the table and the helpers off the data API. Only the two sign-in functions stay callable.
--    (On a managed database the API runs as DB_USER, the owner — nginx blocks the rest there.)
-- ----------------------------------------------------------------------------
REVOKE ALL ON app_users FROM PUBLIC;
REVOKE ALL ON app_sessions FROM PUBLIC;
REVOKE ALL ON FUNCTION app_session_user(TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION app_password_hash(TEXT, TEXT, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION app_password_make(TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION app_password_check(TEXT, TEXT) FROM PUBLIC;

DO $$
DECLARE
  stmt TEXT;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'wco_web') THEN
    RAISE NOTICE 'role wco_web does not exist - app_users grants skipped (the API runs as DB_USER; nginx blocks app_users)';
    RETURN;
  END IF;
  FOREACH stmt IN ARRAY ARRAY[
    'REVOKE ALL ON app_users FROM wco_web',   -- 003 sets default privileges that would grant it
    'REVOKE ALL ON app_sessions FROM wco_web',
    'GRANT EXECUTE ON FUNCTION app_login(TEXT, TEXT) TO wco_web',
    'GRANT EXECUTE ON FUNCTION app_change_password(TEXT, TEXT, TEXT) TO wco_web',
    'GRANT EXECUTE ON FUNCTION app_list_users(TEXT) TO wco_web',
    'GRANT EXECUTE ON FUNCTION app_logout(TEXT) TO wco_web'
  ] LOOP
    BEGIN
      EXECUTE stmt;
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'skipped: % (%)', stmt, SQLERRM;
    END;
  END LOOP;
END
$$;

-- A data API that started before this load picks up the new functions without a restart
NOTIFY pgrst, 'reload schema';

COMMIT;
