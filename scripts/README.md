# Scripts

| Script | Purpose |
|---|---|
| `dev.ps1` | Windows: start PostgreSQL/Redis (devstack), migrate, open Django and scheduler windows. `-CheckOnly` validates configuration and connectivity. |
| `devstack.ps1` | Windows: `start` / `stop` / `status` of the portable PostgreSQL 17 + PostGIS (port 5433) and Redis in `.devstack/`. |
| `setup.sh` | Linux/macOS: create the backend virtualenv, migrate, seed, `flutter pub get`. |
| `flutter.ps1` | Runs `%USERPROFILE%\flutter\bin\flutter.bat` when Flutter is not on PATH. |

Backend diagnostics live in `backend/scripts/` (`smoke_live_flow.py`, `explain_hot_queries.py`).
