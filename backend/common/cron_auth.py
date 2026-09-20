"""Authentication for the Vercel Cron endpoint.

Vercel calls cron paths on the *deployment-specific* hostname
(``<project>-<hash>-<team>.vercel.app``), which can never be listed in
``ALLOWED_HOSTS`` without a broad wildcard. ``CronHostMiddleware`` therefore
substitutes the canonical host, but only for this one path and only when the
request carries the valid ``CRON_SECRET`` bearer token; every other request keeps
strict host validation.
"""

import hmac
import os

from django.conf import settings

CRON_PATH = "/api/internal/cron/"


def has_valid_cron_secret(request) -> bool:
    secret = os.environ.get("CRON_SECRET", "")
    supplied = request.META.get("HTTP_AUTHORIZATION", "")
    return bool(secret) and hmac.compare_digest(supplied, f"Bearer {secret}")


class CronHostMiddleware:
    def __init__(self, get_response):
        self.get_response = get_response

    def __call__(self, request):
        if request.path == CRON_PATH and has_valid_cron_secret(request):
            request.META["HTTP_HOST"] = settings.ALLOWED_HOSTS[0]
        return self.get_response(request)
