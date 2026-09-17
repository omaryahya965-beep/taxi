import os

from celery import Celery

os.environ.setdefault("DJANGO_SETTINGS_MODULE", "config.settings")

app = Celery("taxi")
app.config_from_object("django.conf:settings", namespace="CELERY")
app.autodiscover_tasks()

app.conf.beat_schedule = {
    "expire-passenger-requests": {
        "task": "passengers.tasks.expire_passenger_requests",
        "schedule": 30.0,
    },
    "mark-stale-drivers-offline": {
        "task": "drivers.tasks.mark_stale_drivers_offline",
        "schedule": 60.0,
    },
    "retention-cleanup": {
        "task": "passengers.tasks.run_retention_cleanup",
        "schedule": 3600.0,
    },
}
