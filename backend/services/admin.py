import json
import math

from django import forms
from django.contrib import admin, messages
from django.contrib.gis.admin import GISModelAdmin
from django.utils import timezone
from django.utils.html import format_html

from .models import Service
from .routing import (
    RouteBuildError,
    build_route_osrm,
    geojson_to_linestring,
    geojson_to_multilinestring,
    parse_waypoints,
)


def _haversine_m(lat1, lng1, lat2, lng2) -> float:
    """Quick great-circle distance for the admin's office-anchor sanity check."""
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lng2 - lng1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(math.sqrt(a))


# First OSRM waypoint farther than this from Service.office_point triggers a warning
# (not a hard error: some services may legitimately start elsewhere).
_OFFICE_ANCHOR_WARNING_M = 150


class ServiceAdminForm(forms.ModelForm):
    route_geojson_input = forms.CharField(
        label="استبدال المسار الرئيسي بـ GeoJSON",
        required=False,
        widget=forms.Textarea(attrs={"rows": 6, "dir": "ltr", "style": "font-family: monospace; width: 100%"}),
        help_text=(
            "الصق LineString أو Feature أو FeatureCollection (إحداثيات [lng, lat]) للخط المركزي الوحيد. "
            "المسار الجديد يُحفظ غير متحقق منه، ويُطفأ التحقق من الممر تلقائياً."
        ),
    )
    route_waypoints = forms.JSONField(
        label="نقاط المسار الإلزامية (لـ OSRM)",
        required=False,
        widget=forms.Textarea(attrs={"rows": 6, "dir": "ltr", "style": "font-family: monospace; width: 100%"}),
        help_text=(
            '[{"name": "دوار المنارة", "lat": 31.9038, "lng": 35.2034}, ...] بالترتيب من البداية للنهاية. '
            "يُفضّل أن تكون أول نقطة قريبة من نقطة المكتب المرجعية أدناه."
        ),
    )
    service_area_geojson_input = forms.CharField(
        label="استبدال شبكة منطقة الخدمة بـ GeoJSON",
        required=False,
        widget=forms.Textarea(attrs={"rows": 8, "dir": "ltr", "style": "font-family: monospace; width: 100%"}),
        help_text=(
            "شبكة الشوارع المغطّاة (وليس خطاً واحداً): ارسم كل شارع كخط منفصل على geojson.io أو خرائط جوجل "
            "(My Maps) ثم صدّرها كـ GeoJSON والصقها هنا كاملة (FeatureCollection من عدة LineString، أو "
            "MultiLineString مباشرة). هذا منفصل تماماً عن المسار الرئيسي أعلاه، ولا يُطفئ التحقق منه."
        ),
    )

    class Meta:
        model = Service
        fields = "__all__"

    def clean_route_geojson_input(self):
        raw = self.cleaned_data.get("route_geojson_input", "").strip()
        if not raw:
            return None
        try:
            return geojson_to_linestring(raw)
        except RouteBuildError as exc:
            raise forms.ValidationError(str(exc))

    def clean_service_area_geojson_input(self):
        raw = self.cleaned_data.get("service_area_geojson_input", "").strip()
        if not raw:
            return None
        try:
            return geojson_to_multilinestring(raw)
        except RouteBuildError as exc:
            raise forms.ValidationError(str(exc))

    def clean(self):
        cleaned = super().clean()

        line = cleaned.get("route_geojson_input")
        if line is not None:
            cleaned["route_geom"] = line
            cleaned["route_source"] = Service.RouteSource.GEOJSON
            cleaned["route_verified"] = False
            cleaned["corridor_validation_enabled"] = False
        elif self.instance.pk and "route_geom" in self.changed_data:
            # Geometry edited on the map widget: must be re-verified.
            cleaned["route_source"] = Service.RouteSource.MANUAL
            cleaned["route_verified"] = False
            cleaned["corridor_validation_enabled"] = False

        area = cleaned.get("service_area_geojson_input")
        if area is not None:
            # Map-focus only: never resets route_verified / corridor_validation_enabled.
            cleaned["service_area_geom"] = area

        return cleaned


@admin.register(Service)
class ServiceAdmin(GISModelAdmin):
    form = ServiceAdminForm
    list_display = (
        "name_ar",
        "slug",
        "is_active",
        "route_status",
        "service_area_status",
        "area_validation_enabled",
        "corridor_validation_enabled",
        "request_ttl_min",
        "version",
        "updated_at",
    )
    list_filter = ("is_active", "route_verified", "route_source")
    search_fields = ("name_ar", "name_en", "slug")
    readonly_fields = (
        "id",
        "version",
        "route_verified_at",
        "created_at",
        "updated_at",
        "route_geojson_preview",
        "service_area_geojson_preview",
    )
    prepopulated_fields = {"slug": ("name_en",)}
    gis_widget_kwargs = {"attrs": {"default_lat": 31.905, "default_lon": 35.197, "default_zoom": 13}}
    actions = (
        "rebuild_route_from_osrm",
        "mark_route_verified",
        "disable_corridor_validation",
    )
    fieldsets = (
        (
            "المسار",
            {"fields": ("id", "slug", "name_ar", "name_en", "start_name", "start_name_en", "end_name", "end_name_en", "is_active")},
        ),
        (
            "هندسة المسار الرئيسي (خط مركزي واحد)",
            {
                "fields": (
                    "route_geom",
                    "route_geojson_input",
                    "route_waypoints",
                    "route_source",
                    "route_verified",
                    "route_verified_at",
                    "route_geojson_preview",
                )
            },
        ),
        (
            "منطقة الخدمة (شبكة شوارع مغطّاة، منفصلة عن المسار الرئيسي)",
            {
                "fields": (
                    "service_area_geom",
                    "service_area_geojson_input",
                    "service_area_geojson_preview",
                    "area_validation_enabled",
                )
            },
        ),
        (
            "نقاط مرجعية وخريطة",
            {"fields": ("center", "office_point", "service_area_width_m", "map_padding_m", "default_zoom", "min_zoom", "max_zoom")},
        ),
        ("الممر والصلاحية", {"fields": ("corridor_width_m", "corridor_validation_enabled", "request_ttl_min", "ack_ttl_min")}),
        ("النظام", {"fields": ("version", "created_at", "updated_at")}),
    )

    @admin.display(description="حالة المسار")
    def route_status(self, obj):
        if obj.route_geom is None:
            return format_html('<span style="color:#b91c1c">{}</span>', "لا يوجد مسار")
        label = "متحقق" if obj.route_verified else "غير متحقق"
        color = "#15803d" if obj.route_verified else "#b45309"
        return format_html('<span style="color:{}">{} ({} نقطة)</span>', color, label, len(obj.route_geom.coords))

    @admin.display(description="منطقة الخدمة")
    def service_area_status(self, obj):
        if obj.service_area_geom is None:
            return format_html('<span style="color:#6b7280">{}</span>', "تقريب من المسار الرئيسي فقط")
        streets = obj.service_area_geom.num_geom
        return format_html('<span style="color:#0f766e">{} شارع مُتتبَّع</span>', streets)

    @admin.display(description="GeoJSON المسار الرئيسي الحالي (للمراجعة على geojson.io)")
    def route_geojson_preview(self, obj):
        if obj.route_geom is None:
            return "-"
        data = {"type": "LineString", "coordinates": [[x, y] for x, y in obj.route_geom.coords]}
        return format_html(
            '<textarea readonly rows="4" dir="ltr" style="width:100%;font-family:monospace">{}</textarea>',
            json.dumps(data),
        )

    @admin.display(description="GeoJSON شبكة منطقة الخدمة الحالية (للمراجعة على geojson.io)")
    def service_area_geojson_preview(self, obj):
        if obj.service_area_geom is None:
            return "-"
        data = {
            "type": "MultiLineString",
            "coordinates": [[[x, y] for x, y in line.coords] for line in obj.service_area_geom],
        }
        return format_html(
            '<textarea readonly rows="6" dir="ltr" style="width:100%;font-family:monospace">{}</textarea>',
            json.dumps(data),
        )

    def save_model(self, request, obj, form, change):
        if obj.route_verified and not form.initial.get("route_verified"):
            obj.route_verified_at = timezone.now()
        super().save_model(request, obj, form, change)

    @admin.action(description="إعادة بناء المسار الرئيسي من OSRM حسب النقاط الإلزامية")
    def rebuild_route_from_osrm(self, request, queryset):
        for service in queryset:
            try:
                waypoints = parse_waypoints(service.route_waypoints)
                result = build_route_osrm(waypoints)
            except RouteBuildError as exc:
                self.message_user(request, f"{service}: {exc}", messages.ERROR)
                continue
            service.set_route(result.line, Service.RouteSource.OSRM, waypoints=[w.as_dict() for w in waypoints])
            service.save()
            self.message_user(
                request,
                f"{service}: تم بناء المسار الرئيسي ({len(result.line.coords)} نقطة، {result.distance_m / 1000:.2f} كم). "
                "راجعه على الخريطة ثم علّمه كمتحقق.",
                messages.SUCCESS,
            )
            if service.office_point is not None:
                first = waypoints[0]
                distance = _haversine_m(service.office_point.y, service.office_point.x, first.lat, first.lng)
                if distance > _OFFICE_ANCHOR_WARNING_M:
                    self.message_user(
                        request,
                        f"{service}: أول نقطة في المسار تبعد {distance:.0f}م عن نقطة المكتب المرجعية. "
                        "تأكد أن المسار يبدأ فعلياً من المكتب، أو حدّث نقطة المكتب إن تغيّرت.",
                        messages.WARNING,
                    )

    @admin.action(description="تعليم المسار الرئيسي كمتحقق منه (بعد مراجعته على الخريطة)")
    def mark_route_verified(self, request, queryset):
        updated = 0
        for service in queryset.exclude(route_geom=None):
            service.route_verified = True
            service.route_verified_at = timezone.now()
            service.save(update_fields=["route_verified", "route_verified_at", "updated_at"])
            updated += 1
        self.message_user(request, f"تم تعليم {updated} مسار كمتحقق منه.", messages.SUCCESS)

    @admin.action(description="إيقاف التحقق من الممر")
    def disable_corridor_validation(self, request, queryset):
        for service in queryset:
            service.corridor_validation_enabled = False
            service.save(update_fields=["corridor_validation_enabled", "updated_at"])
