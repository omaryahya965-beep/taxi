import json
from pathlib import Path

from django.contrib.gis.geos import Point
from django.core.management.base import BaseCommand, CommandError

from services.routing import RouteBuildError, geojson_to_multilinestring

from ._helpers import get_service


def _single_point(raw: str):
    """The one Point feature in a traced network export, if there is exactly one.

    Tracing tools commonly export the office/start marker alongside the covered
    streets in the same FeatureCollection. The street network itself ignores
    Points (see routing._extract_linestrings); this reads that marker back out
    so it does not have to be re-entered by hand in the admin.
    """
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise CommandError(f"invalid GeoJSON: {exc}")
    features = data.get("features", []) if data.get("type") == "FeatureCollection" else [data]
    points = [
        (f.get("geometry") or {}).get("coordinates")
        for f in features
        if ((f.get("geometry") or {}) if f.get("type") == "Feature" else f).get("type") == "Point"
    ]
    points = [p for p in points if isinstance(p, list) and len(p) >= 2]
    if len(points) != 1:
        raise CommandError(
            f"--office-from-point needs exactly one Point feature in the file (found {len(points)})"
        )
    lng, lat = float(points[0][0]), float(points[0][1])
    return Point(lng, lat, srid=4326)


class Command(BaseCommand):
    help = (
        "Replace a service's covered-streets network (service_area_geom) from a GeoJSON file "
        "(e.g. a FeatureCollection of LineStrings traced on geojson.io). Independent of the "
        "primary route: never touches route_verified or corridor_validation_enabled."
    )

    def add_arguments(self, parser):
        parser.add_argument("--service", required=True, help="service slug or UUID")
        parser.add_argument("--file", required=True, help="GeoJSON MultiLineString / FeatureCollection of LineStrings")
        parser.add_argument(
            "--office-from-point",
            action="store_true",
            help="also set office_point from the single Point feature in the same file",
        )

    def handle(self, *args, **options):
        service = get_service(options["service"])
        path = Path(options["file"])
        if not path.exists():
            raise CommandError(f"{path} not found")
        raw = path.read_text(encoding="utf-8")
        try:
            multiline = geojson_to_multilinestring(raw)
        except RouteBuildError as exc:
            raise CommandError(str(exc))
        service.set_service_area(multiline)
        office = None
        if options["office_from_point"]:
            office = _single_point(raw)
            service.office_point = office
        service.full_clean()
        service.save()
        suffix = f", office set to ({office.y}, {office.x})" if office is not None else ""
        self.stdout.write(
            self.style.SUCCESS(
                f"Imported {multiline.num_geom} street(s) into '{service.slug}' service area "
                f"(version {service.version}){suffix}."
            )
        )
