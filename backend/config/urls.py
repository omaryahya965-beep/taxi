from django.contrib import admin
from django.urls import include, path

from common.views import cron_maintenance, health

admin.site.site_header = "إدارة السيرفسات"
admin.site.site_title = "إدارة السيرفسات"

urlpatterns = [
    path("admin/", admin.site.urls),
    path("api/health/", health, name="health"),
    path("api/internal/cron/", cron_maintenance, name="cron-maintenance"),
    path("api/auth/", include("accounts.urls")),
    path("api/v1/", include("services.urls")),
    path("api/v1/passenger/", include("passengers.urls")),
    path("api/v1/driver/", include("drivers.urls")),
]
