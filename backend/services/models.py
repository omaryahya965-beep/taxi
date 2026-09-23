import uuid

from django.contrib.gis.db import models
from django.core.exceptions import ValidationError
from django.core.validators import MaxValueValidator, MinValueValidator

# Fields whose change must invalidate the Flutter route cache (version bump).
VERSIONED_FIELDS = (
    "name_ar",
    "name_en",
    "start_name",
    "start_name_en",
    "end_name",
    "end_name_en",
    "route_geom",
    "service_area_geom",
    "center",
    "corridor_width_m",
    "corridor_validation_enabled",
    "area_validation_enabled",
    "service_area_width_m",
    "map_padding_m",
    "request_ttl_min",
    "ack_ttl_min",
    "default_zoom",
    "min_zoom",
    "max_zoom",
    "is_active",
)


class ActiveServiceQuerySet(models.QuerySet):
    def active(self):
        return self.filter(is_active=True)


class Service(models.Model):
    class RouteSource(models.TextChoices):
        NONE = "none", "بدون مسار"
        OSRM = "osrm", "OSRM (OpenStreetMap)"
        GEOJSON = "geojson", "GeoJSON مستورد"
        MANUAL = "manual", "رسم يدوي"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    slug = models.SlugField("المعرّف", max_length=80, unique=True)
    name_ar = models.CharField("الاسم بالعربية", max_length=120)
    name_en = models.CharField("الاسم بالإنجليزية", max_length=120, blank=True)
    start_name = models.CharField("نقطة البداية", max_length=120)
    start_name_en = models.CharField("نقطة البداية (EN)", max_length=120, blank=True)
    end_name = models.CharField("نقطة النهاية", max_length=120)
    end_name_en = models.CharField("نقطة النهاية (EN)", max_length=120, blank=True)

    # PRIMARY route: this service's single driving centerline. Every service
    # line is one row of this generic model -- there is deliberately no
    # per-line subclass or field.
    route_geom = models.LineStringField("مسار الطريق الرئيسي (خط مركزي)", srid=4326, null=True, blank=True)
    route_source = models.CharField("مصدر المسار", max_length=16, choices=RouteSource.choices, default=RouteSource.NONE)

    # SERVICE AREA: the broader network of streets actually covered around the
    # route (e.g. traced from a reference map), kept as a separate geometry
    # from the primary centerline. Optional: when absent, the service area is
    # approximated by buffering route_geom alone (see services/geometry.py).
    # Never used for passenger validation -- that stays on corridor_width_m /
    # corridor_validation_enabled.
    service_area_geom = models.MultiLineStringField(
        "شبكة شوارع منطقة الخدمة", srid=4326, null=True, blank=True,
        help_text=(
            "شبكة الشوارع المغطّاة فعلياً حول المسار (وليس خطاً واحداً). اختياري: "
            "تُستخدم لتوسيع منطقة الخدمة وتركيز الخريطة، ولا تؤثر على قبول طلبات الركاب."
        ),
    )
    route_waypoints = models.JSONField(
        "نقاط المسار الإلزامية",
        default=list,
        blank=True,
        help_text='قائمة نقاط بالترتيب: [{"name": "...", "lat": 31.9, "lng": 35.2}, ...]',
    )
    route_verified = models.BooleanField(
        "تم التحقق من المسار بصرياً",
        default=False,
        help_text="لا يمكن تفعيل التحقق من الممر قبل التحقق من المسار على الخريطة.",
    )
    route_verified_at = models.DateTimeField(null=True, blank=True)
    # Used for the camera when no geometry is available yet.
    center = models.PointField("مركز الخريطة الافتراضي", srid=4326, null=True, blank=True)

    # Reference anchor (e.g. the dispatch office): shown to both apps as a
    # landmark and used as the expected starting point when building
    # route_waypoints for the primary route via OSRM.
    office_point = models.PointField("نقطة المكتب المرجعية", srid=4326, null=True, blank=True)

    corridor_width_m = models.PositiveIntegerField(
        "عرض ممر الخدمة (متر)", default=1500, validators=[MinValueValidator(25), MaxValueValidator(20000)]
    )
    corridor_validation_enabled = models.BooleanField("تفعيل التحقق من الممر", default=False)

    # Independent of the centerline corridor above: this validates against the
    # service-area polygon (the shaded zone both apps draw), not against a
    # fixed distance from route_geom. Off until the area is visually verified.
    area_validation_enabled = models.BooleanField(
        "تفعيل التحقق من منطقة الخدمة",
        default=False,
        help_text="يرفض طلب «أنا هون» خارج منطقة الخدمة المرسومة. فعّله بعد التحقق البصري من شكل المنطقة.",
    )

    # Map focus (not passenger validation): the service area is the corridor of
    # streets around the route centerline; the camera frames it plus padding.
    service_area_width_m = models.PositiveIntegerField(
        "نصف عرض منطقة الخدمة حول المسار (متر)",
        default=300,
        validators=[MinValueValidator(15), MaxValueValidator(5000)],
        help_text=(
            "يُستخدم لتركيز الخريطة وسياق المسار فقط، وليس لرفض طلبات الركاب. "
            "قيمة كبيرة (250-400م) عند الاعتماد على المسار الرئيسي وحده لتقريب المنطقة؛ "
            "قيمة صغيرة (20-60م) عند توفر شبكة شوارع منطقة الخدمة (تتبع الشوارع الفعلية بالفعل)."
        ),
    )
    map_padding_m = models.PositiveIntegerField(
        "هامش الخريطة حول منطقة الخدمة (متر)",
        default=150,
        validators=[MaxValueValidator(5000)],
    )

    # No longer read by wait_here: WAITING presence expiry is now driven by
    # settings.TRANSPORT["PASSENGER_STALE_TIMEOUT_MINUTES"] (a heartbeat-
    # renewed grace period, the same for every service), not a per-service
    # flat TTL from creation -- see passengers/lifecycle.py::wait_here and
    # ::heartbeat. Kept on the model (admin-editable, still serialized) only
    # because dropping it is a separate, unrelated schema change.
    request_ttl_min = models.PositiveIntegerField(
        "مدة صلاحية طلب الانتظار (دقيقة)", default=20, validators=[MinValueValidator(1), MaxValueValidator(240)]
    )
    ack_ttl_min = models.PositiveIntegerField(
        "مدة صلاحية الطلب بعد القبول (دقيقة)", default=15, validators=[MinValueValidator(1), MaxValueValidator(240)]
    )

    default_zoom = models.FloatField("التكبير الافتراضي", default=15.0)
    min_zoom = models.FloatField("أقل تكبير", default=12.0, validators=[MinValueValidator(1), MaxValueValidator(22)])
    max_zoom = models.FloatField("أعلى تكبير", default=19.0, validators=[MinValueValidator(1), MaxValueValidator(22)])

    # GENERATED, never hand-edited: the authoritative operational polygon
    # (buffer/union of route_geom + service_area_geom, see services/geometry.py),
    # its derived map bounds/center, and a fingerprint of the inputs it was built
    # from. Regenerated in save() only when those inputs change; runtime just
    # reads it. The source geometries above are never overwritten by this.
    area_polygon = models.GeometryField("منطقة الخدمة المولّدة", srid=4326, null=True, blank=True, editable=False)
    map_derived = models.JSONField(null=True, blank=True, editable=False)
    area_inputs_hash = models.CharField(max_length=64, blank=True, default="", editable=False)

    is_active = models.BooleanField("فعّال", default=True)
    version = models.PositiveIntegerField("الإصدار", default=1, editable=False)

    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    objects = ActiveServiceQuerySet.as_manager()

    class Meta:
        verbose_name = "مسار سيرفس"
        verbose_name_plural = "مسارات السيرفس"
        ordering = ("created_at",)
        constraints = [
            models.CheckConstraint(
                condition=models.Q(min_zoom__lte=models.F("max_zoom")),
                name="service_zoom_range_valid",
            ),
            # Corridor validation against an unverified route would reject real passengers.
            models.CheckConstraint(
                condition=models.Q(corridor_validation_enabled=False) | models.Q(route_verified=True),
                name="service_corridor_requires_verified_route",
            ),
        ]

    def __str__(self):
        return self.name_ar

    def clean(self):
        if self.min_zoom > self.max_zoom:
            raise ValidationError({"min_zoom": "أقل تكبير يجب ألا يتجاوز أعلى تكبير"})
        if not (self.min_zoom <= self.default_zoom <= self.max_zoom):
            raise ValidationError({"default_zoom": "التكبير الافتراضي يجب أن يكون ضمن النطاق"})
        if self.corridor_validation_enabled and not (self.route_verified and self.route_geom):
            raise ValidationError(
                {"corridor_validation_enabled": "تحقق من المسار على الخريطة أولاً قبل تفعيل التحقق من الممر"}
            )
        if self.route_geom is not None and len(self.route_geom.coords) < 2:
            raise ValidationError({"route_geom": "المسار يجب أن يحتوي نقطتين على الأقل"})
        if self.service_area_geom is not None and self.service_area_geom.num_geom < 1:
            raise ValidationError({"service_area_geom": "يجب أن تحتوي شبكة منطقة الخدمة على خط واحد على الأقل"})

    def save(self, *args, **kwargs):
        from . import geometry

        if not self._state.adding:
            previous = Service.objects.filter(pk=self.pk).only(*VERSIONED_FIELDS).first()
            if previous is not None and self._versioned_values(previous) != self._versioned_values(self):
                self.version = previous.version + 1
                if "update_fields" in kwargs and kwargs["update_fields"] is not None:
                    kwargs["update_fields"] = set(kwargs["update_fields"]) | {"version"}
        # The persisted polygon is rebuilt here -- and only here -- when (and
        # only when) one of the fields it is derived from changed. Slow (seconds)
        # but it is an operator action (import / admin / API PUT), never a live
        # passenger/driver request.
        if geometry.is_stale(self):
            geometry.regenerate(self)
            if "update_fields" in kwargs and kwargs["update_fields"] is not None:
                kwargs["update_fields"] = set(kwargs["update_fields"]) | {
                    "area_polygon",
                    "map_derived",
                    "area_inputs_hash",
                }
        super().save(*args, **kwargs)

    @staticmethod
    def _versioned_values(obj):
        values = []
        for field in VERSIONED_FIELDS:
            value = getattr(obj, field)
            values.append(value.ewkt if hasattr(value, "ewkt") else value)
        return values

    def set_route(self, line, source: str, *, waypoints=None):
        """Replace the PRIMARY route geometry. A new geometry is always unverified.

        Never touches service_area_geom: the covered-streets network is a
        separate, independently maintained geometry (see set_service_area).
        """
        self.route_geom = line
        self.route_source = source
        if waypoints is not None:
            self.route_waypoints = waypoints
        self.route_verified = False
        self.route_verified_at = None
        self.corridor_validation_enabled = False

    def set_service_area(self, multiline):
        """Replace the service-area street network. Purely a map-focus concern:
        never gates route_verified / corridor_validation_enabled."""
        self.service_area_geom = multiline
