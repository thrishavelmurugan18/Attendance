# Database Migration Notes

## Applying the schema (production)

The backend **creates the schema automatically** on first boot
(`api/db.js` runs the same DDL idempotently with `CREATE TABLE IF NOT
EXISTS`), so a fresh database needs no manual step. To apply it manually
(e.g. managed-database policies that require reviewed DDL):

```bash
psql "$ARUN_DATABASE_URL" -f database/001_initial_schema.sql
```

`001_initial_schema.sql` is byte-identical to `api/schema.sql` — the
canonical, documented DDL: `records` (29 JSONB stores), `users`, `audit_logs`,
`sessions`, `backup_log`, `password_resets`, `document_files`,
`employee_photos`, and all default indexes.

## Data migration into a future Business Management System

1. **Export** the complete dataset (all stores, provenance metadata kept):
   `GET /api/backup/export` as an authenticated admin (or Settings → Database
   Backup in the UI). Result: one JSON document keyed by store.
2. **Transform** store-by-store (see `docs/DATA-MODEL.md` for the store list,
   record shapes and reference fields). Every record carries
   `createdAt`/`updatedAt`/`updatedBy`, so history and provenance survive.
3. **Users** must be re-created with fresh password hashes in the target
   system — backup exports deliberately **exclude password hashes** (security
   by design). Roles and employee linkage migrate as data.
4. **Binary assets** (employee documents/photos) live in `document_files` /
   `employee_photos`; export them via their authenticated endpoints if the
   target system needs the bytes, not just metadata.
5. **Idempotent re-runs**: because every store key is `(store, id)` with
   deterministic business ids (`ATT-{emp}-{date}`, `OT-{emp}-{date}`), a
   repeated migration pass overwrites rather than duplicates.

## Versioning convention

New DDL goes into `database/00N_<change>.sql` with the same
`CREATE TABLE IF NOT EXISTS` / `CREATE INDEX IF NOT EXISTS` idempotency
rules, plus the matching statements in `api/db.js` so fresh installs and
existing databases converge to the same shape.
