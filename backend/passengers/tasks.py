import logging

from celery import shared_task

from .lifecycle import expire_due_requests
from .retention import run_retention_cleanup as _cleanup

logger = logging.getLogger(__name__)


@shared_task(name="passengers.tasks.expire_passenger_requests")
def expire_passenger_requests():
    count = expire_due_requests()
    if count:
        logger.info("expired %s passenger requests", count)
    return count


@shared_task(name="passengers.tasks.run_retention_cleanup")
def run_retention_cleanup():
    result = _cleanup()
    logger.info("retention cleanup: %s", result)
    return result
