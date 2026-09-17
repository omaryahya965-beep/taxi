from django.contrib.gis.geos import Point
from django.core.management.base import BaseCommand

from services.models import Service


class Command(BaseCommand):
    help = (
        "Create the Ramallah <-> Khirbat al-Tira service if missing. No route geometry is seeded: "
        "build it with build_route_osrm from verified waypoints, then verify_route."
    )

    def handle(self, *args, **options):
        service, created = Service.objects.get_or_create(
            slug="ramallah-khirbat-al-tira",
            defaults={
                "name_ar": "رام الله - خربة الطيرة",
                "name_en": "Ramallah - Khirbat al-Tira",
                "start_name": "رام الله",
                "start_name_en": "Ramallah",
                "end_name": "خربة الطيرة",
                "end_name_en": "Khirbat al-Tira",
                "center": Point(35.197, 31.905, srid=4326),
                "corridor_width_m": 1500,
                "corridor_validation_enabled": False,
                # Visually verified against the real traced service area (light-blue
                # bubble, mask, framing) before being turned on for this service.
                "area_validation_enabled": True,
                "request_ttl_min": 20,
                "ack_ttl_min": 15,
                "default_zoom": 15.0,
                "min_zoom": 12.0,
                "max_zoom": 19.0,
                "is_active": True,
            },
        )
        state = "created" if created else "already exists"
        self.stdout.write(self.style.SUCCESS(f"service '{service.slug}' {state} (id {service.id})"))
