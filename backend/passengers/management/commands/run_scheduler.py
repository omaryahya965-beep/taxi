import logging
import signal
import time

from django.conf import settings
from django.core.management.base import BaseCommand
from django.db import close_old_connections

from drivers.shift import mark_stale_drivers_offline
from passengers.lifecycle import expire_due_requests
from passengers.retention import run_retention_cleanup

logger = logging.getLogger(__name__)


class Command(BaseCommand):
    help = (
        "Development scheduler without Celery: expires stale passenger presence, "
        "switches stale drivers offline, and runs retention cleanup in a simple "
        "loop. Production uses Celery beat."
    )

    def add_arguments(self, parser):
        parser.add_argument("--interval", type=int, default=settings.SCHEDULER_EXPIRE_INTERVAL_SECONDS)
        parser.add_argument("--cleanup-every", type=int, default=3600, help="seconds between retention runs")

    def handle(self, *args, **options):
        running = True

        def stop(*_):
            nonlocal running
            running = False

        signal.signal(signal.SIGINT, stop)
        signal.signal(signal.SIGTERM, stop)
        interval = max(2, options["interval"])
        last_cleanup = 0.0
        self.stdout.write(f"scheduler running every {interval}s (Ctrl+C to stop)")
        while running:
            close_old_connections()
            try:
                expired = expire_due_requests()
                stale = mark_stale_drivers_offline()
                if expired or stale:
                    self.stdout.write(f"expired={expired} stale_drivers_offline={stale}")
                if time.monotonic() - last_cleanup >= options["cleanup_every"]:
                    self.stdout.write(f"retention: {run_retention_cleanup()}")
                    last_cleanup = time.monotonic()
            except Exception:
                logger.exception("scheduler iteration failed")
            for _ in range(interval):
                if not running:
                    break
                time.sleep(1)
