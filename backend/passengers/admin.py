from django.contrib import admin
from django.contrib.gis.admin import GISModelAdmin

from .models import GuestPassenger, PassengerRequest


@admin.register(PassengerRequest)
class PassengerRequestAdmin(GISModelAdmin):
    list_display = ("short_id", "service", "direction", "status", "acknowledged_by", "expires_at", "created_at")
    list_filter = ("status", "service", "direction")
    search_fields = ("id",)
    date_hierarchy = "created_at"
    readonly_fields = (
        "id",
        "passenger",
        "acknowledged_by",
        "acknowledged_at",
        "picked_up_at",
        "cancelled_at",
        "expired_at",
        "created_at",
        "updated_at",
    )
    # State changes must go through the API so realtime events are emitted.
    fields = ("id", "passenger", "service", "direction", "status", "location", "expires_at") + readonly_fields[2:]
    gis_widget_kwargs = {"attrs": {"default_lat": 31.905, "default_lon": 35.197, "default_zoom": 14}}

    def has_add_permission(self, request):
        return False

    def has_change_permission(self, request, obj=None):
        return False

    @admin.display(description="المعرّف")
    def short_id(self, obj):
        return str(obj.id)[:8]


@admin.register(GuestPassenger)
class GuestPassengerAdmin(admin.ModelAdmin):
    list_display = ("id", "platform", "is_blocked", "created_at", "last_seen_at")
    list_filter = ("is_blocked", "platform")
    readonly_fields = ("id", "installation_id", "secret_hash", "platform", "created_at", "last_seen_at")
    fields = ("id", "installation_id", "platform", "is_blocked", "created_at", "last_seen_at")

    def has_add_permission(self, request):
        return False
