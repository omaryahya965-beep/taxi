"""Django settings for the fixed-route service coordination backend.

All deployment-specific values come from environment variables (or a local
``backend/.env`` file). See ``.env.example`` for the full list.
"""

from datetime import timedelta
from pathlib import Path

import environ

from common.gis_libs import configure_gis_libraries

BASE_DIR = Path(__file__).resolve().parent.parent

env = environ.Env()
environ.Env.read_env(BASE_DIR / ".env", overwrite=False)

SECRET_KEY = env("DJANGO_SECRET_KEY", default="dev-insecure-change-me")
DEBUG = env.bool("DJANGO_DEBUG", default=False)
ALLOWED_HOSTS = env.list("DJANGO_ALLOWED_HOSTS", default=["localhost", "127.0.0.1", "10.0.2.2"])

if not DEBUG and SECRET_KEY == "dev-insecure-change-me":
    raise RuntimeError("DJANGO_SECRET_KEY must be set when DJANGO_DEBUG is false")

GDAL_LIBRARY_PATH, GEOS_LIBRARY_PATH = configure_gis_libraries(
    env("GDAL_LIBRARY_PATH", default=""), env("GEOS_LIBRARY_PATH", default="")
)

INSTALLED_APPS = [
    # daphne must come first so `runserver` serves ASGI (HTTP + WebSockets).
    "daphne",
    "django.contrib.admin",
    "django.contrib.auth",
    "django.contrib.contenttypes",
    "django.contrib.sessions",
    "django.contrib.messages",
    "django.contrib.staticfiles",
    "django.contrib.gis",
    "rest_framework",
    "rest_framework_simplejwt.token_blacklist",
    "corsheaders",
    "channels",
    "common",
    "accounts",
    "services",
    "drivers",
    "passengers",
    "realtime",
    "navigation",
    "dispatch",
]

MIDDLEWARE = [
    "django.middleware.security.SecurityMiddleware",
    "corsheaders.middleware.CorsMiddleware",
    "django.contrib.sessions.middleware.SessionMiddleware",
    "django.middleware.common.CommonMiddleware",
    "django.middleware.csrf.CsrfViewMiddleware",
    "django.contrib.auth.middleware.AuthenticationMiddleware",
    "django.contrib.messages.middleware.MessageMiddleware",
    "django.middleware.clickjacking.XFrameOptionsMiddleware",
]

ROOT_URLCONF = "config.urls"

TEMPLATES = [
    {
        "BACKEND": "django.template.backends.django.DjangoTemplates",
        "DIRS": [],
        "APP_DIRS": True,
        "OPTIONS": {
            "context_processors": [
                "django.template.context_processors.request",
                "django.contrib.auth.context_processors.auth",
                "django.contrib.messages.context_processors.messages",
            ],
        },
    },
]

WSGI_APPLICATION = "config.wsgi.application"
ASGI_APPLICATION = "config.asgi.application"

DATABASES = {
    "default": env.db_url(
        "DATABASE_URL",
        default="postgis://taxi:taxi_dev_password@localhost:5432/taxi_db",
        engine="django.contrib.gis.db.backends.postgis",
    )
}
DATABASES["default"]["CONN_MAX_AGE"] = env.int("DB_CONN_MAX_AGE", default=60)
DATABASES["default"]["ATOMIC_REQUESTS"] = False

AUTH_USER_MODEL = "accounts.User"

AUTH_PASSWORD_VALIDATORS = [
    {"NAME": "django.contrib.auth.password_validation.UserAttributeSimilarityValidator"},
    {"NAME": "django.contrib.auth.password_validation.MinimumLengthValidator"},
    {"NAME": "django.contrib.auth.password_validation.CommonPasswordValidator"},
    {"NAME": "django.contrib.auth.password_validation.NumericPasswordValidator"},
]

LANGUAGE_CODE = "ar"
TIME_ZONE = "Asia/Hebron"
USE_I18N = True
USE_TZ = True

STATIC_URL = "static/"
STATIC_ROOT = BASE_DIR / "staticfiles"
DEFAULT_AUTO_FIELD = "django.db.models.BigAutoField"
TEST_RUNNER = "config.test_runner.PytestTestRunner"

# --- Redis / Channels -------------------------------------------------------

REDIS_URL = env("REDIS_URL", default="redis://localhost:6379/0")
CHANNEL_LAYER_BACKEND = env("CHANNEL_LAYER_BACKEND", default="redis")

if CHANNEL_LAYER_BACKEND == "memory":
    # Single-process only: fine for tests, never for multi-worker deployments.
    CHANNEL_LAYERS = {"default": {"BACKEND": "channels.layers.InMemoryChannelLayer"}}
else:
    CHANNEL_LAYERS = {
        "default": {
            "BACKEND": "channels_redis.core.RedisChannelLayer",
            "CONFIG": {"hosts": [REDIS_URL], "capacity": 1500, "expiry": 30},
        }
    }

CACHE_BACKEND = env("CACHE_BACKEND", default="redis")
if CACHE_BACKEND == "memory":
    CACHES = {"default": {"BACKEND": "django.core.cache.backends.locmem.LocMemCache"}}
else:
    # Shared cache so throttles hold across ASGI workers.
    CACHES = {"default": {"BACKEND": "django.core.cache.backends.redis.RedisCache", "LOCATION": REDIS_URL}}

# --- Celery -----------------------------------------------------------------

CELERY_BROKER_URL = env("CELERY_BROKER_URL", default=REDIS_URL)
CELERY_RESULT_BACKEND = None
CELERY_TASK_IGNORE_RESULT = True
CELERY_TIMEZONE = TIME_ZONE
CELERY_TASK_ALWAYS_EAGER = env.bool("CELERY_TASK_ALWAYS_EAGER", default=False)

# --- REST framework / JWT ---------------------------------------------------

REST_FRAMEWORK = {
    "DEFAULT_AUTHENTICATION_CLASSES": [
        "rest_framework_simplejwt.authentication.JWTAuthentication",
        "passengers.authentication.GuestTokenAuthentication",
    ],
    "DEFAULT_PERMISSION_CLASSES": ["rest_framework.permissions.IsAuthenticated"],
    "DEFAULT_RENDERER_CLASSES": ["rest_framework.renderers.JSONRenderer"],
    "DEFAULT_PARSER_CLASSES": ["rest_framework.parsers.JSONParser"],
    "EXCEPTION_HANDLER": "common.exceptions.api_exception_handler",
    "DEFAULT_THROTTLE_RATES": {
        "login": env("THROTTLE_LOGIN", default="10/min"),
        "token_refresh": env("THROTTLE_TOKEN_REFRESH", default="30/min"),
        "guest_session": env("THROTTLE_GUEST_SESSION", default="30/min"),
        "wait_here": env("THROTTLE_WAIT_HERE", default="12/min"),
        "passenger_cancel": env("THROTTLE_PASSENGER_CANCEL", default="20/min"),
        "driver_location": env("THROTTLE_DRIVER_LOCATION", default="40/min"),
        "acknowledge": env("THROTTLE_ACKNOWLEDGE", default="30/min"),
        "pickup": env("THROTTLE_PICKUP", default="30/min"),
        "pickup_route": env("THROTTLE_PICKUP_ROUTE", default="20/min"),
    },
    "UNAUTHENTICATED_USER": "django.contrib.auth.models.AnonymousUser",
}

SIMPLE_JWT = {
    "ACCESS_TOKEN_LIFETIME": timedelta(minutes=env.int("JWT_ACCESS_MINUTES", default=15)),
    "REFRESH_TOKEN_LIFETIME": timedelta(days=env.int("JWT_REFRESH_DAYS", default=30)),
    "ROTATE_REFRESH_TOKENS": True,
    "BLACKLIST_AFTER_ROTATION": True,
    "UPDATE_LAST_LOGIN": True,
    "AUTH_HEADER_TYPES": ("Bearer",),
    "USER_ID_FIELD": "id",
    "USER_ID_CLAIM": "user_id",
}

# --- CORS (Flutter Web dev server runs on a random localhost port) ----------

CORS_ALLOWED_ORIGINS = env.list("CORS_ALLOWED_ORIGINS", default=[])
CORS_ALLOWED_ORIGIN_REGEXES = (
    [r"^http://localhost:\d+$", r"^http://127\.0\.0\.1:\d+$"] if DEBUG else []
)

# --- Domain configuration ---------------------------------------------------

# Retention periods (all enforced by passengers.retention.run_retention_cleanup,
# hourly via Celery beat or run_scheduler):
#   PASSENGER_REQUEST_RETENTION_HOURS  terminal requests (with exact pickup points)
#   DRIVER_LOCATION_RETENTION_DAYS     sparse driver location history
#   DRIVER_REPORT_RETENTION_DAYS       shift reports
#   GUEST_SESSION_RETENTION_DAYS       idle guest identities without an active request
TRANSPORT = {
    # A driver counts as visible if it has reported within this window.
    "DRIVER_ACTIVE_SECONDS": env.int("DRIVER_ACTIVE_SECONDS", default=90),
    # Drivers silent for this long are switched offline by the scheduler.
    "DRIVER_STALE_OFFLINE_MINUTES": env.int("DRIVER_STALE_OFFLINE_MINUTES", default=10),
    # Minimum spacing between persisted driver location history rows.
    "DRIVER_HISTORY_INTERVAL_SECONDS": env.int("DRIVER_HISTORY_INTERVAL_SECONDS", default=120),
    "PASSENGER_REQUEST_RETENTION_HOURS": env.int("PASSENGER_REQUEST_RETENTION_HOURS", default=24),
    "DRIVER_LOCATION_RETENTION_DAYS": env.int("DRIVER_LOCATION_RETENTION_DAYS", default=7),
    "GUEST_SESSION_RETENTION_DAYS": env.int("GUEST_SESSION_RETENTION_DAYS", default=30),
    "DRIVER_REPORT_RETENTION_DAYS": env.int("DRIVER_REPORT_RETENTION_DAYS", default=90),
    "DRIVER_SELF_REGISTRATION": env.bool("DRIVER_SELF_REGISTRATION", default=False),
    "WS_AUTH_TIMEOUT_SECONDS": env.int("WS_AUTH_TIMEOUT_SECONDS", default=10),
}

OSRM_BASE_URL = env("OSRM_BASE_URL", default="https://router.project-osrm.org")

# Dynamic pickup routes (driver → passenger). Separate from the fixed service route.
NAVIGATION = {
    "OSRM_BASE_URL": env("NAVIGATION_OSRM_BASE_URL", default=OSRM_BASE_URL),
    "OSRM_TIMEOUT_SECONDS": env.float("NAVIGATION_OSRM_TIMEOUT_SECONDS", default=6.0),
    # Identical requests from the same ~15 m origin reuse one OSRM result.
    "PICKUP_ROUTE_CACHE_SECONDS": env.int("PICKUP_ROUTE_CACHE_SECONDS", default=20),
    # A driver position older than this cannot be used as a route origin.
    "DRIVER_LOCATION_MAX_AGE_SECONDS": env.int("DRIVER_LOCATION_MAX_AGE_SECONDS", default=120),
}
DISPATCH = {
    # How long one driver holds an exclusive offer before it passes on.
    "OFFER_TIMEOUT_SECONDS": env.int("DISPATCH_OFFER_TIMEOUT_SECONDS", default=15),
    # Drivers shortlisted in PostGIS before the OSRM matrix call.
    "CANDIDATE_POOL_SIZE": env.int("DISPATCH_CANDIDATE_POOL_SIZE", default=5),
    # ETAs within this many seconds count as equally good, and only then does
    # the fairness tie-breaker (longest-idle driver first) apply.
    "FAIRNESS_TIE_SECONDS": env.int("DISPATCH_FAIRNESS_TIE_SECONDS", default=45),
    # A request left waiting with no live offer is put through a fresh round
    # after this long, so drivers who came online later still get a chance.
    "REDISPATCH_INTERVAL_SECONDS": env.int("DISPATCH_REDISPATCH_INTERVAL_SECONDS", default=30),
}
SCHEDULER_EXPIRE_INTERVAL_SECONDS = env.int("SCHEDULER_EXPIRE_INTERVAL_SECONDS", default=30)

LOGGING = {
    "version": 1,
    "disable_existing_loggers": False,
    "formatters": {"simple": {"format": "%(asctime)s %(levelname)s %(name)s: %(message)s"}},
    "handlers": {"console": {"class": "logging.StreamHandler", "formatter": "simple"}},
    "root": {"handlers": ["console"], "level": env("LOG_LEVEL", default="INFO")},
    "loggers": {
        "django.channels.server": {"level": "WARNING"},
    },
}

CSRF_TRUSTED_ORIGINS = env.list("CSRF_TRUSTED_ORIGINS", default=[])

# --- Production safety -------------------------------------------------------
# Development (DJANGO_DEBUG=true) may use localhost / 10.0.2.2 / LAN IPs and the
# in-memory layers. Production refuses configurations that silently break
# security or multi-worker realtime.

if not DEBUG:
    if "*" in ALLOWED_HOSTS:
        raise RuntimeError("DJANGO_ALLOWED_HOSTS must list real host names in production (no '*')")
    if CHANNEL_LAYER_BACKEND == "memory" or CACHE_BACKEND == "memory":
        raise RuntimeError("Use Redis for CHANNEL_LAYER_BACKEND and CACHE_BACKEND in production")
    SECURE_PROXY_SSL_HEADER = ("HTTP_X_FORWARDED_PROTO", "https")
    SECURE_SSL_REDIRECT = env.bool("SECURE_SSL_REDIRECT", default=False)
    SECURE_HSTS_SECONDS = env.int("SECURE_HSTS_SECONDS", default=0)
    SECURE_CONTENT_TYPE_NOSNIFF = True
    SESSION_COOKIE_SECURE = True
    CSRF_COOKIE_SECURE = True
    X_FRAME_OPTIONS = "DENY"
