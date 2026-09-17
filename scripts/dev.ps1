# Start the local backend for development (Windows).
#
#   powershell -ExecutionPolicy Bypass -File scripts\dev.ps1            # start everything
#   powershell -ExecutionPolicy Bypass -File scripts\dev.ps1 -CheckOnly # verify prerequisites only
#
# 1. PostgreSQL/PostGIS + Redis   (scripts\devstack.ps1, or Docker if .devstack is absent)
# 2. migrations
# 3. Django (ASGI: REST + WebSockets) on 0.0.0.0:8000   -> new window
# 4. scheduler (expiry, stale drivers, retention)         -> new window
# Flutter is started by you (commands printed at the end).
param([switch]$CheckOnly)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$backend = Join-Path $root 'backend'
$python = Join-Path $backend '.venv\Scripts\python.exe'

function Fail($message) {
    Write-Host "ERROR: $message" -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $python)) { Fail "backend virtualenv missing. Run: cd backend; py -m venv .venv; .venv\Scripts\pip install -r requirements-dev.txt" }
if (-not (Test-Path (Join-Path $backend '.env'))) { Fail "backend\.env missing. Copy backend\.env.example and set DATABASE_URL / DJANGO_SECRET_KEY." }

# 1. Infrastructure
if (Test-Path (Join-Path $root '.devstack\pgsql')) {
    & powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'devstack.ps1') start
    if ($LASTEXITCODE -ne 0) { Fail "devstack failed to start PostgreSQL/Redis (see .devstack\pg.log)" }
} else {
    Write-Host "No .devstack found; expecting PostgreSQL+PostGIS and Redis already running (e.g. 'cd backend; docker compose up -d')."
}

$env:PYTHONUTF8 = '1'
Push-Location $backend
try {
    & $python manage.py check --fail-level ERROR
    if ($LASTEXITCODE -ne 0) { Fail "Django system check failed" }
    & $python -c "import django,os;os.environ.setdefault('DJANGO_SETTINGS_MODULE','config.settings');django.setup();from django.db import connection;connection.ensure_connection();import redis;from django.conf import settings;redis.Redis.from_url(settings.REDIS_URL).ping();print('database + redis reachable')"
    if ($LASTEXITCODE -ne 0) { Fail "database or Redis not reachable (check DATABASE_URL / REDIS_URL in backend\.env)" }
    if ($CheckOnly) { Write-Host "Prerequisites OK." -ForegroundColor Green; exit 0 }

    # 2. Migrations
    & $python manage.py migrate
    if ($LASTEXITCODE -ne 0) { Fail "migrations failed" }
} finally {
    Pop-Location
}

# 3 + 4. Long-running processes in their own windows so their logs stay visible.
$common = "`$env:PYTHONUTF8='1'; Set-Location '$backend';"
Start-Process powershell -ArgumentList @('-NoExit', '-Command', "$common `$host.UI.RawUI.WindowTitle='Django :8000'; & '$python' manage.py runserver 0.0.0.0:8000")
Start-Process powershell -ArgumentList @('-NoExit', '-Command', "$common `$host.UI.RawUI.WindowTitle='Scheduler'; & '$python' manage.py run_scheduler")

Write-Host ""
Write-Host "Backend starting: http://localhost:8000/api/health/  (admin: /admin/)" -ForegroundColor Green
Write-Host ""
Write-Host "Flutter (run in frontend\):"
Write-Host "  Driver, Chrome:           flutter run -d chrome --dart-define=API_BASE_URL=http://localhost:8000"
Write-Host "  Passenger, emulator:      flutter run -d emulator-5554 --dart-define=API_BASE_URL=http://10.0.2.2:8000"
Write-Host "  Passenger, phone on LAN:  flutter run -d <device> --dart-define=API_BASE_URL=http://<PC-LAN-IP>:8000"
