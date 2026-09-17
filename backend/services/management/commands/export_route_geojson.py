import json

from django.core.management.base import BaseCommand, CommandError

from services.routing import linestring_to_feature

from ._helpers import get_service


class Command(BaseCommand):
    help = "Print a service route as GeoJSON (paste into geojson.io to review)."

    def add_arguments(self, parser):
        parser.add_argument("--service", required=True, help="service slug or UUID")

    def handle(self, *args, **options):
        service = get_service(options["service"])
        if service.route_geom is None:
            raise CommandError("service has no route geometry")
        feature = linestring_to_feature(
            service.route_geom,
            {"slug": service.slug, "verified": service.route_verified, "version": service.version},
        )
        self.stdout.write(json.dumps(feature, ensure_ascii=False))
