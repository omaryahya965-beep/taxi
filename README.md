# دليل السيرفسات / Service Map

Coordinates passengers and drivers of fixed-route service taxis (سيرفس), starting with
**رام الله ↔ خربة الطيرة**. Not a ride-hailing app: a passenger on the line presses
**"أنا هون"**, drivers on the same route and direction see them live, a driver answers
**"أنا جاي"** and later confirms **"تم الالتقاط"**.

## Architecture

```
Flutter app (Android / Web / iOS)
  Riverpod controllers → repositories → ApiClient (REST) + RealtimeWebSocketClient (WS)
                                   │                          │
                                   ▼                          ▼
                     Django REST Framework         Django Channels (ASGI, Daphne)
                                   │                          ▲  events after DB commit
                                   ▼                          │
                         PostgreSQL + PostGIS  ◀── domain services (lifecycle, shifts)
                                                              ▲
                          Redis: channel layer · throttle cache · Celery broker
                          Scheduler (run_scheduler or Celery beat): expiry · stale drivers · retention
```

* Passengers never log in: an invisible **guest session** (server-issued secret token).
* Drivers log in with email + password → **JWT** (15 min access, rotating refresh).
* Everything security-relevant is decided on the server: identity, route/direction
  partition, status transitions, atomic claims.
* Realtime = one REST **snapshot** + WebSocket **deltas**, scoped to service + direction.

Details: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) · backend reference (API, WebSocket
protocol, data model, route tooling): [backend/README.md](backend/README.md).

## Repository layout

```
backend/     Django project (accounts, services, passengers, drivers, realtime, common)
frontend/    Flutter app
docs/        architecture and operational notes
scripts/     dev.ps1 (start local backend), devstack.ps1 (portable PostgreSQL+Redis), setup.sh
```

## Requirements

| Tool | Version |
|---|---|
| Flutter | 3.47+ (Dart 3.13) |
| Python | 3.12+ |
| PostgreSQL | 16/17 with PostGIS 3.x |
| Redis | 5+ |
| GDAL/GEOS | native libraries for GeoDjango |

## First-time setup

### 1. PostgreSQL + PostGIS and Redis — pick one

* **Docker:** `cd backend && docker compose up -d` (PostGIS on 5432, Redis on 6379).
* **Windows, no Docker/admin:** a portable stack under `.devstack/` (PostgreSQL 17 + PostGIS on
  **5433**, Redis on 6379): `powershell -ExecutionPolicy Bypass -File scripts\devstack.ps1 start`.
  See backend/README §1 for how it was assembled.
* **Native install:** PostgreSQL + PostGIS (Stack Builder on Windows, `postgresql-17-postgis-3`
  on Debian/Ubuntu, `brew install postgis`) and Redis.

Create the database once (as a PostgreSQL superuser):

```sql
CREATE ROLE taxi LOGIN PASSWORD 'change-me' CREATEDB;
CREATE DATABASE taxi_db OWNER taxi;
\c taxi_db
CREATE EXTENSION IF NOT EXISTS postgis;
```

### 2. Django

```bash
cd backend
python -m venv .venv
.venv\Scripts\activate                 # Linux/macOS: source .venv/bin/activate
pip install -r requirements-dev.txt     # Windows also needs the GDAL wheel, see backend/README
copy .env.example .env                  # set DATABASE_URL, DJANGO_SECRET_KEY (cp on Linux/macOS)
python manage.py migrate
python manage.py seed_services          # creates the Ramallah ↔ Khirbat al-Tira service
python manage.py createsuperuser        # admin at http://localhost:8000/admin/
python manage.py create_driver --email driver1@example.com --password "<strong password>" --name "سائق" --vehicle "R-101" --seats 7
```

On Windows set `PYTHONUTF8=1` so management commands can print Arabic.

### 3. Flutter

```bash
cd frontend
flutter pub get
copy .env.example .env                  # optional; API_BASE_URL can also be passed with --dart-define
```

## Daily development

| Terminal | Command |
|---|---|
| 1 | `scripts\devstack.ps1 start` (or `docker compose up -d` in backend/) |
| 2 | `cd backend && python manage.py runserver 0.0.0.0:8000` |
| 3 | `cd backend && python manage.py run_scheduler` |
| 4 | Flutter (below) |

`powershell -ExecutionPolicy Bypass -File scripts\dev.ps1` does terminals 1–3 for you
(`-CheckOnly` only verifies database/Redis/configuration).

Flutter:

```bash
# Driver in Chrome
flutter run -d chrome --dart-define=API_BASE_URL=http://localhost:8000
# Passenger on the Android emulator (10.0.2.2 is the host machine)
flutter run -d emulator-5554 --dart-define=API_BASE_URL=http://10.0.2.2:8000
# Physical phone on the same Wi-Fi: use the PC's LAN IP, add it to DJANGO_ALLOWED_HOSTS,
# and allow TCP 8000 through the firewall
flutter run -d <device-id> --dart-define=API_BASE_URL=http://192.168.1.20:8000
```

Without `API_BASE_URL` the app uses `http://10.0.2.2:8000` on Android and `http://localhost:8000` elsewhere.
Debug Android builds allow plain HTTP; release builds require HTTPS/WSS.

## Tests

```bash
cd backend
python manage.py check
python manage.py makemigrations --check
python manage.py test                   # runs the pytest suite (PostGIS + WebSockets + races)
python scripts/smoke_live_flow.py --driver driver1@example.com --driver2 driver2@example.com --password "..."   # against a running server

cd frontend
flutter analyze
flutter test                            # test/live is skipped unless LIVE_API_BASE_URL is set
flutter build web
flutter build apk --debug
```

## Route geometry (Khirbat al-Tira)

The real road geometry is **not built yet** and no placeholder is shipped. Fill the real,
ordered waypoints in `backend/services/route_data/ramallah_khirbat_al_tira.waypoints.json`, then:

```bash
python manage.py build_route_osrm --service ramallah-khirbat-al-tira --waypoints services/route_data/ramallah_khirbat_al_tira.waypoints.json          # preview only
python manage.py build_route_osrm --service ramallah-khirbat-al-tira --waypoints services/route_data/ramallah_khirbat_al_tira.waypoints.json --save   # store (unverified)
python manage.py verify_route --service ramallah-khirbat-al-tira    # after checking every street on the map
```

Corridor validation stays **off** until the route is verified. Both apps download the geometry
from the server (cached by `Service.version`); no coordinates are hardcoded in Flutter.

## Production notes

See [docs/ARCHITECTURE.md § Deployment](docs/ARCHITECTURE.md#deployment). In short: `DJANGO_DEBUG=false`,
a real `DJANGO_SECRET_KEY`, explicit `DJANGO_ALLOWED_HOSTS` / `CORS_ALLOWED_ORIGINS` /
`CSRF_TRUSTED_ORIGINS`, managed PostgreSQL with PostGIS, managed Redis, TLS in front of Daphne,
Celery worker + beat instead of `run_scheduler`, and a self-hosted OSRM for route builds.
