from django.contrib import admin

from .models import DriverOffer


@admin.register(DriverOffer)
class DriverOfferAdmin(admin.ModelAdmin):
    list_display = ("id", "request", "driver", "rank", "eta_seconds", "status", "offered_at", "expires_at")
    list_filter = ("status", "ranking_source")
    search_fields = ("request__id", "driver__vehicle_number")
    readonly_fields = tuple(f.name for f in DriverOffer._meta.fields)

    def has_add_permission(self, request):
        return False

    def has_change_permission(self, request, obj=None):
        return False
