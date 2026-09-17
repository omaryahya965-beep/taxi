from django.contrib import admin
from django.contrib.gis.admin import GISModelAdmin

from .models import Driver, DriverLocationEvent, DriverReport


@admin.register(Driver)
class DriverAdmin(GISModelAdmin):
    list_display = ("vehicle_number", "user", "service", "direction", "status", "available_seats", "seat_capacity", "last_seen")
    list_filter = ("status", "service", "direction")
    search_fields = ("vehicle_number", "user__email", "user__full_name")
    autocomplete_fields = ("user",)
    readonly_fields = ("id", "last_seen", "shift_started_at", "created_at", "updated_at")
    gis_widget_kwargs = {"attrs": {"default_lat": 31.905, "default_lon": 35.197, "default_zoom": 13}}


@admin.register(DriverLocationEvent)
class DriverLocationEventAdmin(GISModelAdmin):
    list_display = ("driver", "service", "direction", "status", "available_seats", "recorded_at")
    list_filter = ("service", "direction", "status")
    date_hierarchy = "recorded_at"


@admin.register(DriverReport)
class DriverReportAdmin(GISModelAdmin):
    list_display = ("driver", "service", "report_type", "created_at")
    list_filter = ("report_type", "service")
    date_hierarchy = "created_at"
