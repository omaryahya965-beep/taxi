import logging

from celery import shared_task

from .shift import mark_stale_drivers_offline as _mark_stale

logger = logging.getLogger(__name__)


@shared_task(name="drivers.tasks.mark_stale_drivers_offline")
def mark_stale_drivers_offline():
    count = _mark_stale()
    if count:
        logger.info("switched %s stale drivers offline", count)
    return count
