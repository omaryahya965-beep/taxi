from .settings import *  # noqa: F401,F403

CHANNEL_LAYERS = {"default": {"BACKEND": "channels.layers.InMemoryChannelLayer"}}
CACHES = {"default": {"BACKEND": "django.core.cache.backends.locmem.LocMemCache"}}
PASSWORD_HASHERS = ["django.contrib.auth.hashers.MD5PasswordHasher"]
CELERY_TASK_ALWAYS_EAGER = True
TRANSPORT = {**TRANSPORT, "WS_AUTH_TIMEOUT_SECONDS": 1}  # noqa: F405
DATABASES["default"]["CONN_MAX_AGE"] = 0
