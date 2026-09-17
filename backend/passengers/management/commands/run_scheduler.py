import logging
import signal
import time

from django.conf import settings
from django.core.management.base import BaseCommand
from django.db import close_old_connections

from dispatch.service import expire_due_offers, invalidate_ineligible_offers, redispatch_stalled
from drivers.shift import mark_stale_drivers_offline
from passengers.lifecycle import expire_due_requests
from passengers.retention import run_retention_cleanup

logger = logging.getLogger(__name__)


class Command(BaseCommand):
    help = (
        "Development scheduler without Celery: expires requests, switches stale drivers offline "
        "and runs retention cleanup in a simple loop. Production uses Celery beat."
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
                # Offers time out in seconds, so this must run far more often
                # than the request-expiry sweep; see --interval.
                timed_out = expire_due_offers()
                # Catches an offer holder who went offline/out-of-area/out-of-seats
                # before their offer's own TTL lapsed; must run before
                # redispatch_stalled so a request it frees up is retried the
                # same tick rather than waiting for the redispatch interval.
                invalidated = invalidate_ineligible_offers()
                retried = redispatch_stalled()
                if expired or stale or timed_out or invalidated or retried:
                    self.stdout.write(
                        f"expired={expired} stale_drivers_offline={stale} "
                        f"offers_timed_out={timed_out} offers_invalidated={invalidated} redispatched={retried}"
                    )
                if time.monotonic() - last_cleanup >= options["cleanup_every"]:
                    self.stdout.write(f"retention: {run_retention_cleanup()}")
                    last_cleanup = time.monotonic()
            except Exception:
                logger.exception("scheduler iteration failed")
            for _ in range(interval):
                if not running:
                    break
                time.sleep(1)
