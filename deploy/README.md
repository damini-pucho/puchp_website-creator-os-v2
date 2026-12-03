# Website Creator OS V2 — deployment bundle

```
browser ──HTTPS──► nginx :80 ──┬─ /                 the React app (dist/, SPA fallback)
                               ├─ /api/db/*         PostgREST 127.0.0.1:3001 ──► PostgreSQL 13+ (RDS)
                               ├─ /api/flow/*       Pucho Studio webhooks (POST only, server side)
                               ├─ /api/inbound/*    token-protected write-back (only when INBOUND_TOKEN is set)
                               └─ /health, /health/api
Pucho Studio HTTP steps ───────► /api/db/<table>    (flows save their results)
```

| | |
|---|---|
| Public port | **80** (nginx) |
| Runtime | nginx (Alpine) + PostgREST 12.2.3 (static binary in `bin/postgrest`), PostgreSQL 13+ |
| Liveness | `GET /health` → `ok` |
| Start-up status | `GET /health/api` → flow routes, data API start-up and errors (host, user, password and token masked) |
| Data API check | `GET /api/db/template_catalog?select=id&limit=1` → `[{"id":…}]` |

## Files

```
Dockerfile             single-stage FROM nginx:alpine; copies the files below, no build step
nginx.conf             port 80: app, /api/db proxy, blocked tables, /health
docker-entrypoint.sh   start-up hook: writes the /api/flow routes from the env, starts and restarts PostgREST
bin/postgrest          PostgREST 12.2.3 (linux, static)
dist/                  the built React app (no .env, no secrets)
```

## CP Portal (cp.pucho.ai → Apps → Create App)

| Field | Value |
|---|---|
| Deployment | Manual upload · Build type **Dockerfile** · Application source `deploy-ready.zip` (Dockerfile at the root of the zip) |
| Env file | the server keys of `.env.example`: `PORT`, `PLANNING_WORKFLOW_WEBHOOK_URL`, `BUILD_WORKFLOW_WEBHOOK_URL`, optional `APP_URL`, optional `INBOUND_TOKEN` |
| Database | **Pucho DB (managed)** · DB (SQL) file `schema.sql` |

The portal restores `schema.sql` with its own login and injects `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`,
`DB_PASSWORD` and `DB_SCHEMA`. That login cannot create roles, so the restore prints NOTICEs about
`wco_web` / `wco_authenticator` and the grants, and succeeds. The container then runs the data API as `DB_USER`.
Do not put `DATABASE_URL`, `PGRST_DB_ANON_ROLE` or `PGRST_DB_SCHEMAS` in the portal's env file.

**An existing database** (restored before 2 December 2026) needs the sign-in tables once: run
`database/postgres/007_app_users.sql` (it is also inside `schema.sql`; both are safe to run again) in pgAdmin
→ Query Tool on the app's database, **then** deploy. "Sign-in is not set up on the server yet" on the login page
means this step was skipped.

## Own server / Docker

```bash
psql "postgres://OWNER:PASSWORD@HOST:5432/DBNAME?sslmode=require" -v ON_ERROR_STOP=1 -f schema.sql
docker build -t website-creator-os-v2 .
docker run -d --name website-creator-os -p 80:80 --restart unless-stopped --env-file /secure/wco.env website-creator-os-v2
```

Outside the portal the env file also needs `DATABASE_URL=postgres://<login>:<password>@<host>:5432/<db>?sslmode=require`
(and `PGRST_DB_ANON_ROLE=wco_web` only when `schema.sql` could create its roles).

## What the server keeps off the public API

| Request | Answer |
|---|---|
| `/api/db/app_users`, `/api/db/app_sessions`, `/api/db/app_settings` | 404 |
| `/api/db/rpc/<anything except app_login, app_change_password, app_list_users, app_logout>` | 404 |
| `GET /api/flow/*` (only POST starts a flow) | 403 |
| `/api/inbound/*` without `INBOUND_TOKEN` on the server | 503 |
| Any `Authorization: Bearer …` header on `/api/db/*` | 500 `PGRST300` (the data API has no JWT secret) — flows send no auth header |

Sign-in: the app calls `POST /api/db/rpc/app_login`; the password hash never leaves the database.

## Check it is live

1. `https://<domain>/health` → `ok`.
2. `https://<domain>/health/api` → `flow planning -> …`, `flow build -> …/sync`, and
   `Successfully connected to PostgreSQL …`, `Schema cache loaded 14 Relations`.
3. `https://<domain>/api/db/app_users` → **404**.
4. Open `https://<domain>/`, sign in, and check that **Clients** lists the database rows.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| 502 on every page, even `/health` | the container did not start (build failed) | someone with portal access reads the build log |
| `/api/db/...` → 503 "data API is not running yet" | PostgREST could not connect | `/health/api` shows the error (usually host / password) |
| Login: "Sign-in is not set up on the server yet" | `app_users` missing | run `007_app_users.sql`, then redeploy |
| `/api/flow/build` → 404 from Studio | the Studio flow is not published / not on | Publish the flow and turn it on |
| `/api/flow/...` → 503 | the webhook key is missing in the env file | add it and redeploy |
| Saving a client with a large logo → 413 | request body over 16 MB | use a smaller image |
