# Deployment (public Beta on Vercel)

Names and variable **names** only. Never put values in this file, Git, or logs.

## Architecture

```
Flutter Web (Vercel static)  ──HTTPS──▶  Django REST   ┐
   omarservices.vercel.app   ──WSS────▶  Django Channels├─ Vercel container function (omarservices-api)
                                                        │      └─ Neon PostgreSQL + PostGIS
                                                        └─ Upstash Redis (channel layer, throttle cache)
GitHub (omaryahya965-beep/taxi, branch master) ──push──▶ both Vercel projects rebuild
```

| | Frontend | Backend |
|---|---|---|
| Vercel project | `omarservices` | `omarservices-api` |
| Root Directory | `frontend` | `backend` |
| URL | https://omarservices.vercel.app | https://omarservices-api.vercel.app |
| Config file | `frontend/vercel.json` | `backend/vercel.json`, `backend/Dockerfile.vercel` |
| Runtime | static `build/web` (Flutter 3.47.2 installed at build time) | Docker image: Python 3.12 + GDAL/GEOS/PROJ, `daphne` (ASGI + WebSocket) |

GitHub repo `omaryahya965-beep/taxi`, production branch `master`. Non-production
branches/PRs get Vercel Preview deployments; production-only env vars are **not**
available to previews (a preview backend will not boot fully — expected).

## Why a container for the backend

GeoDjango needs the GDAL/GEOS/PROJ native libraries, which the plain Vercel
Python runtime does not provide. `backend/vercel.json` declares the Dockerfile as
an explicit Vercel *service* (auto-detection of `Dockerfile.vercel` alone did not
trigger a build). Traffic goes to `$PORT`; the CMD runs `daphne config.asgi:application`.

## Environment variable names

Backend project (`omarservices-api`, Production scope):

* Set by us: `DJANGO_DEBUG` (=false), `DJANGO_SECRET_KEY`, `DJANGO_ALLOWED_HOSTS`,
  `CORS_ALLOWED_ORIGINS`, `CSRF_TRUSTED_ORIGINS`, `SECURE_HSTS_SECONDS`, `CRON_SECRET`
* Neon integration: `DATABASE_URL` (pooled, SSL), `DATABASE_URL_UNPOOLED`,
  `POSTGRES_URL`, `POSTGRES_URL_NON_POOLING`, `POSTGRES_URL_NO_SSL`,
  `POSTGRES_PRISMA_URL`, `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_HOST`,
  `POSTGRES_DATABASE`, `PGHOST`, `PGHOST_UNPOOLED`, `PGUSER`, `PGPASSWORD`,
  `PGDATABASE`, `NEON_PROJECT_ID`, `NEON_AUTH_BASE_URL`, `VITE_NEON_AUTH_URL`
  (only `DATABASE_URL` is read by Django)
* Upstash integration: `REDIS_URL` (native `rediss://`, read by Django),
  `KV_URL`, `KV_REST_API_URL`, `KV_REST_API_TOKEN`, `KV_REST_API_READ_ONLY_TOKEN`

Frontend project (`omarservices`): none. The only build-time value is the public
API URL, passed as `--dart-define=API_BASE_URL=...` in `frontend/vercel.json`.
Everything compiled into Flutter Web is public — never add secrets there.

Host / origin security: `DJANGO_ALLOWED_HOSTS` lists the backend host **and** the
frontend host (no wildcard). Channels' `AllowedHostsOriginValidator` checks the
WebSocket `Origin` against `ALLOWED_HOSTS`, so the frontend host must be there;
other origins get HTTP 403. REST CORS is restricted to `CORS_ALLOWED_ORIGINS`.

## Normal deployment

```
git add ... && git commit -m "..." && git push origin master
```

Both projects rebuild on every push to `master` (observed: a backend-only commit
also rebuilt the frontend; no ignore-build-step is configured, to avoid fragile
scripting). Watch: Vercel dashboard →
project → Deployments, or `vercel ls` / `vercel inspect <url> --logs`.

## Database migrations

Not run automatically. From `backend/`, with the Neon `DATABASE_URL` in the
environment (`vercel env pull` from a linked directory; sensitive vars come back
as placeholders):

```
python manage.py migrate --plan     # read it first
python manage.py migrate
```

PostGIS is enabled on Neon (`CREATE EXTENSION IF NOT EXISTS postgis`). Service
lines/geometry are seeded with `seed_services`, `import_route_geojson`,
`import_service_area_geojson` (see `CURRENT_STATE.md` "Adding another line").
Never drop/reset the Neon database.

## Scheduler (Hobby limitation)

`run_scheduler` is a long-running loop, which Vercel cannot host. Instead
`backend/vercel.json` schedules `GET /api/internal/cron/` (view
`common/views.py::cron_maintenance`, guarded by `CRON_SECRET`, 404 otherwise) which
runs one pass of expiry, stale-driver sweep and retention. **Hobby cron runs at
most once per day with hour-level precision**, so between runs:

* reads still hide expired presence (`expires_at > now`) and drivers silent for
  > 90 s (visibility window), and the client prunes locally;
* what lags is the server-side `passenger_removed` broadcast for expired requests
  and switching stale drivers offline in the DB.

Vercel invokes cron on the deployment-specific hostname, which `ALLOWED_HOSTS` cannot list, so `common/cron_auth.py::CronHostMiddleware` substitutes the canonical host for that one path, and only when the valid `CRON_SECRET` bearer token is present; all other paths keep strict host validation.

Smallest fix if this matters: Vercel Pro (per-minute cron) — no code change.

## WebSockets on Vercel

Works (Channels + Redis layer). Vercel closes a socket at the function's maximum
duration (300 s on Hobby); the app's existing reconnect → re-subscribe → REST
snapshot logic covers this. Events are not replayed across a reconnect (by design).

## Rollback

Vercel dashboard → project → Deployments → pick a previous good deployment →
**Promote to Production** (or `vercel rollback <url>`). For a code fix instead:
`git revert <sha> && git push origin master`. Database migrations are not rolled
back by a deployment rollback.

## Local vs production

| | Local | Production |
|---|---|---|
| Frontend API | `--dart-define=API_BASE_URL=...` / defaults (`localhost:8000`, `10.0.2.2:8000`) | `https://omarservices-api.vercel.app` |
| Realtime | `ws://…/ws/v1/realtime/` | `wss://omarservices-api.vercel.app/ws/v1/realtime/` (derived from the API URL) |
| Backend env | `backend/.env` (gitignored) | Vercel project env vars |
| DB / Redis | local PostGIS / Redis, or in-memory layers with `DJANGO_DEBUG=true` | Neon / Upstash (Free plans) |
| Scheduler | `manage.py run_scheduler` | Vercel Cron (daily) |
