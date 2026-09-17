# Portable local stack without Docker or admin rights:
#   PostgreSQL 17 + PostGIS on port 5433 and Redis on 6379, both under .devstack\
#
#   powershell -ExecutionPolicy Bypass -File scripts\devstack.ps1 start
#   powershell -ExecutionPolicy Bypass -File scripts\devstack.ps1 stop
#   powershell -ExecutionPolicy Bypass -File scripts\devstack.ps1 status
param([ValidateSet('start', 'stop', 'status')][string]$Action = 'status')

$root = Split-Path -Parent $PSScriptRoot
$stack = Join-Path $root '.devstack'
$pgBin = Join-Path $stack 'pgsql\bin'
$pgData = Join-Path $stack 'data'
$redisExe = Join-Path $stack 'redis\redis-server.exe'
$redisCli = Join-Path $stack 'redis\redis-cli.exe'

if (-not (Test-Path $pgBin)) {
    Write-Error "No portable stack at $stack. Use Docker (backend\docker-compose.yml) or install PostgreSQL+PostGIS and Redis (see backend\README.md)."
    exit 1
}

switch ($Action) {
    'start' {
        & "$pgBin\pg_ctl.exe" -D $pgData -l (Join-Path $stack 'pg.log') status *> $null
        if ($LASTEXITCODE -ne 0) {
            Start-Process -WindowStyle Hidden -FilePath "$pgBin\pg_ctl.exe" -ArgumentList @('-D', $pgData, '-l', (Join-Path $stack 'pg.log'), 'start')
        }
        if (-not (Get-Process redis-server -ErrorAction SilentlyContinue)) {
            Start-Process -WindowStyle Hidden -FilePath $redisExe -ArgumentList @('--port', '6379', '--bind', '127.0.0.1', '--save', '""', '--appendonly', 'no')
        }
        Start-Sleep -Seconds 2
        & "$pgBin\pg_isready.exe" -h localhost -p 5433
        & $redisCli ping
    }
    'stop' {
        & "$pgBin\pg_ctl.exe" -D $pgData stop -m fast
        & $redisCli shutdown nosave 2> $null
    }
    'status' {
        & "$pgBin\pg_isready.exe" -h localhost -p 5433
        & $redisCli ping
    }
}
