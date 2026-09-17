#!/usr/bin/env bash
# One-time setup on Linux/macOS. Requires PostgreSQL+PostGIS and Redis running
# (e.g. `cd backend && docker compose up -d`) and a filled backend/.env.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

cd "$ROOT/backend"
python3 -m venv .venv
.venv/bin/pip install -r requirements-dev.txt
[ -f .env ] || { cp .env.example .env; echo "Created backend/.env - edit DATABASE_URL and DJANGO_SECRET_KEY, then re-run."; exit 1; }
.venv/bin/python manage.py migrate
.venv/bin/python manage.py seed_services

cd "$ROOT/frontend"
flutter pub get
echo "Done. Create a driver: cd backend && .venv/bin/python manage.py create_driver --email ... --password ... --vehicle ..."
