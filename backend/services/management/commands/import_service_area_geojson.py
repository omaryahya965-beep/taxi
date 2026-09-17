from pathlib import Path

from django.core.management.base import BaseCommand, CommandError

from services.routing import RouteBuildError, geojson_to_multilinestring

from ._helpers import get_service


class Command(BaseCommand):
    help = (
        "Replace a service's covered-streets network (service_area_geom) from a GeoJSON file "
        "(e.g. a FeatureCollection of LineStrings traced on geojson.io). Independent of the "
        "primary route: never touches route_verified or corridor_validation_enabled."
    )

    def add_arguments(self, parser):
        parser.add_argument("--service", required=True, help="service slug or UUID")
        parser.add_argument("--file", required=True, help="GeoJSON MultiLineString / FeatureCollection of LineStrings")

    def handle(self, *args, **options):
        service = get_service(options["service"])
        path = Path(options["file"])
        if not path.exists():
            raise CommandError(f"{path} not found")
        try:
            multiline = geojson_to_multilinestring(path.read_text(encoding="utf-8"))
        except RouteBuildError as exc:
            raise CommandError(str(exc))
        service.set_service_area(multiline)
        service.full_clean()
        service.save()
        self.stdout.write(
            self.style.SUCCESS(
                f"Imported {multiline.num_geom} street(s) into '{service.slug}' service area (version {service.version})."
            )
        )
