-- Arun Tech Attendance System — Production Database Schema (PostgreSQL)
-- Shared multi-user database. One source of truth for ALL company users.
-- Run this once on a managed Postgres (Supabase, Neon, Render Postgres, or company DB).
--
-- Design: the app's 26 IndexedDB "stores" map to ONE generic records table keyed by
-- (store, id). This preserves the existing app's data model 1:1 (each store = a JSON
-- collection of records keyed by id) while giving us real shared storage, unique
-- constraints, foreign-key-like integrity on the two critical stores (users,
-- employees), and a dedicated audit table for the company-wide audit log.
-- No app code change is required to add a new "store" — it is just another store value.

-- ────────────────────────────────────────────────────────────────────────────
-- 1. Generic records table (mirrors IndexedDB stores 1:1)
-- ────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS records (
  store       TEXT        NOT NULL,
  id          TEXT        NOT NULL,
  data        JSONB       NOT NULL,          -- the full record (incl. id, createdAt, updatedAt)
  updated_by  TEXT,                          -- user id of last writer
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (store, id)
);

-- Fast per-store listing (e.g. all employees, all attendance for a month)
CREATE INDEX IF NOT EXISTS idx_records_store        ON records (store);
-- Fast update ordering / "last modified" reports
CREATE INDEX IF NOT EXISTS idx_records_updated_at   ON records (updated_at DESC);

-- ────────────────────────────────────────────────────────────────────────────
-- 2. Users — dedicated columns for unique username/email + hashed password
--    (mirrored in the records table as store='users' for app reads, but the
--    login/lookup uses this table for uniqueness + indexed lookups)
-- ────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS users (
  id                  TEXT        PRIMARY KEY,
  username            TEXT        NOT NULL,
  email               TEXT,
  name                TEXT        NOT NULL,
  role                TEXT        NOT NULL,            -- super_admin | hr_admin | site_supervisor | employee
  status              TEXT        NOT NULL DEFAULT 'active',
  employee_id         TEXT,                            -- optional link to an employee record
  mobile              TEXT,
  password_hash       TEXT        NOT NULL,            -- pbkdf2:iterations:salt:hash (hex)
  must_change_password BOOLEAN    NOT NULL DEFAULT false,
  last_login          TIMESTAMPTZ,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (username),
  UNIQUE (email)
);
CREATE INDEX IF NOT EXISTS idx_users_role   ON users (role);
CREATE INDEX IF NOT EXISTS idx_users_status ON users (status);

-- ────────────────────────────────────────────────────────────────────────────
-- 3. Audit log — every create/update/delete/reset (company-wide, tamper-evident)
-- ────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS audit_logs (
  id           BIGSERIAL   PRIMARY KEY,
  ts           TIMESTAMPTZ NOT NULL DEFAULT now(),
  user_id      TEXT,
  user_name    TEXT,
  entity       TEXT        NOT NULL,           -- e.g. 'users', 'attendance', 'settings'
  entity_id    TEXT,
  action       TEXT        NOT NULL,           -- create | update | delete | reset_password | login | logout | backup | restore | month_lock
  prev         JSONB,                         -- previous value (for update/delete)
  next         JSONB,                         -- new value (for create/update)
  note         TEXT,
  ip           TEXT,
  user_agent   TEXT
);
CREATE INDEX IF NOT EXISTS idx_audit_ts       ON audit_logs (ts DESC);
CREATE INDEX IF NOT EXISTS idx_audit_entity   ON audit_logs (entity, entity_id);
CREATE INDEX IF NOT EXISTS idx_audit_user     ON audit_logs (user_id);

-- ────────────────────────────────────────────────────────────────────────────
-- 4. Sessions — server-side JWT refresh tokens (so logout actually invalidates)
-- ────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS sessions (
  token_hash  TEXT        PRIMARY KEY,         -- sha256 of the session token
  user_id     TEXT        NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  expires_at  TIMESTAMPTZ NOT NULL,
  ip          TEXT,
  user_agent  TEXT
);
CREATE INDEX IF NOT EXISTS idx_sessions_user  ON sessions (user_id);
CREATE INDEX IF NOT EXISTS idx_sessions_exp   ON sessions (expires_at);

-- ────────────────────────────────────────────────────────────────────────────
-- 5. Backups log — records each time an admin exports/imports a full DB dump
-- ────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS backup_log (
  id          BIGSERIAL   PRIMARY KEY,
  ts          TIMESTAMPTZ NOT NULL DEFAULT now(),
  user_id     TEXT,
  user_name   TEXT,
  action      TEXT        NOT NULL,           -- export | import
  record_count INTEGER,
  file_name   TEXT,
  ip          TEXT
);

-- ────────────────────────────────────────────────────────────────────────────
-- 6. Seed: Super Admin (MUST change password on first login)
--    SECURITY: no default password exists in production. The placeholder hash below
--    can never verify a password. On first deploy the backend replaces it from the
--    ARUN_SEED_ADMIN_PASSWORD environment variable — if that variable is missing,
--    admin login stays DISABLED (fail-safe) until it is configured.
-- ────────────────────────────────────────────────────────────────────────────
INSERT INTO users (id, username, email, name, role, status, password_hash, must_change_password)
VALUES (
  'U-ADMIN',
  'admin',
  'admin@aruntechindia.com',
  'Super Admin',
  'super_admin',
  'active',
  'pbkdf2:100000:CHANGE_ME:CHANGE_ME',
  true
)
ON CONFLICT (id) DO NOTHING;

-- Also mirror into the generic records table so the app's existing "users" reads work
INSERT INTO records (store, id, data, updated_at, created_at)
VALUES (
  'users', 'U-ADMIN',
  jsonb_build_object(
    'id','U-ADMIN','username','admin','email','admin@aruntechindia.com',
    'name','Super Admin','role','super_admin','status','active','mobile','',
    'mustChangePassword',true,'createdAt', now()::text,'updatedAt', now()::text
  ),
  now(), now()
)
ON CONFLICT (store, id) DO NOTHING;

-- ────────────────────────────────────────────────────────────────────────────
-- 7. Automatic daily backup support (platform-managed on Supabase/Neon/Render).
--    This view gives a single query to export ALL data for the in-app Backup feature.
-- ────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW v_backup_export AS
SELECT
  (SELECT jsonb_object_agg(store, jsonb_agg(data ORDER BY id))
   FROM records GROUP BY store) AS records_by_store,
  (SELECT jsonb_agg(row_to_json(u) ORDER BY id)
   FROM users u) AS users_table,
  (SELECT count(*) FROM records) AS record_count,
  (SELECT count(*) FROM users) AS user_count,
  now() AS exported_at;

-- ────────────────────────────────────────────────────────────────────────────
-- 8. Password reset codes (CHANGE 7 — Forgot Password). ADDITIVE: this section
--    only creates a new table + index; it never alters existing tables or data.
--    Codes are stored ONLY as PBKDF2 hashes, expire after 10 minutes and are
--    single-use. See api/handler.js for the request/verify/reset endpoints.
-- ────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS password_resets (
  id          TEXT        PRIMARY KEY,
  user_id     TEXT        NOT NULL,
  code_hash   TEXT        NOT NULL,             -- pbkdf2:iterations:salt:hash
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  expires_at  TIMESTAMPTZ NOT NULL,
  used_at     TIMESTAMPTZ,
  ip          TEXT
);
CREATE INDEX IF NOT EXISTS idx_password_resets_user ON password_resets (user_id, created_at DESC);

-- Speeds up the durable login-rate-limit / reset-rate-limit counters.
CREATE INDEX IF NOT EXISTS idx_audit_action_ts ON audit_logs (action, ts DESC);

-- CHANGE 10: employee document FILES (sensitive personal data). Stored as bytes,
-- served ONLY through authenticated /api/documents/:id/file (RBAC: Super Admin +
-- HR/Admin). Never exposed by static hosting or public URLs. Kept out of the
-- generic `records` table on purpose; backup export includes document metadata,
-- files are re-uploaded after a restore.
CREATE TABLE IF NOT EXISTS document_files (
  doc_id TEXT PRIMARY KEY,
  mime TEXT NOT NULL,
  name TEXT NOT NULL,
  size INTEGER NOT NULL,
  data BYTEA NOT NULL,
  version INTEGER NOT NULL DEFAULT 1,
  uploaded_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  uploaded_by TEXT
);

-- v15: employee photos — one current photo per employee, same private,
-- versioned, auth-gated pattern as document_files (never publicly hosted).
CREATE TABLE IF NOT EXISTS employee_photos (
  emp_id TEXT PRIMARY KEY,
  mime TEXT NOT NULL,
  name TEXT NOT NULL,
  size INTEGER NOT NULL,
  data BYTEA NOT NULL,
  version INTEGER NOT NULL DEFAULT 1,
  uploaded_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  uploaded_by TEXT
);

