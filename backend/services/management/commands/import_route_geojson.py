from pathlib import Path

from django.core.management.base import BaseCommand, CommandError

from services.models import Service
from services.routing import RouteBuildError, geojson_to_linestring

from ._helpers import get_service


class Command(BaseCommand):
    help = "Replace a service route with a LineString from a GeoJSON file (stored unverified)."

    def add_arguments(self, parser):
        parser.add_argument("--service", required=True, help="service slug or UUID")
        parser.add_argument("--file", required=True, help="GeoJSON LineString / Feature / FeatureCollection")

    def handle(self, *args, **options):
        service = get_service(options["service"])
        path = Path(options["file"])
        if not path.exists():
            raise CommandError(f"{path} not found")
        try:
            line = geojson_to_linestring(path.read_text(encoding="utf-8"))
        except RouteBuildError as exc:
            raise CommandError(str(exc))
        service.set_route(line, Service.RouteSource.GEOJSON)
        service.full_clean()
        service.save()
        self.stdout.write(
            self.style.SUCCESS(
                f"Imported {len(line.coords)} points into '{service.slug}' (UNVERIFIED, version {service.version})."
            )
        )
