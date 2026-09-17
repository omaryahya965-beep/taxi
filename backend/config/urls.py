from django.contrib import admin
from django.urls import include, path

from common.views import health

admin.site.site_header = "إدارة السيرفسات"
admin.site.site_title = "إدارة السيرفسات"

urlpatterns = [
    path("admin/", admin.site.urls),
    path("api/health/", health, name="health"),
    path("api/auth/", include("accounts.urls")),
    path("api/v1/", include("services.urls")),
    path("api/v1/passenger/", include("passengers.urls")),
    path("api/v1/driver/", include("drivers.urls")),
    path("api/v1/navigation/", include("navigation.urls")),
    path("api/v1/", include("dispatch.urls")),
]
