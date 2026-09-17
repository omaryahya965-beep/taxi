import json
from pathlib import Path

from django.core.management.base import BaseCommand, CommandError

from common.exceptions import ApiError
from services.models import Service
from services.routing import RouteBuildError, build_route_osrm, linestring_to_feature, parse_waypoints

from ._helpers import get_service


class Command(BaseCommand):
    help = (
        "Build a road-following route from ordered mandatory waypoints using OSRM (OpenStreetMap). "
        "Always writes a GeoJSON preview; with --save stores it as the service route (unverified)."
    )

    def add_arguments(self, parser):
        parser.add_argument("--service", required=True, help="service slug or UUID")
        parser.add_argument("--waypoints", required=True, help="JSON file: a list, or an object with a 'waypoints' list")
        parser.add_argument("--save", action="store_true", help="store as Service.route_geom (unverified)")
        parser.add_argument("--preview", default=None, help="GeoJSON preview output path")
        parser.add_argument("--osrm-url", default=None, help="override OSRM_BASE_URL")
        parser.add_argument(
            "--allow-two-points",
            action="store_true",
            help="permit start+end only (use only when there is truly a single possible road)",
        )

    def handle(self, *args, **options):
        service = get_service(options["service"])
        path = Path(options["waypoints"])
        if not path.exists():
            raise CommandError(f"{path} not found")
        raw = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(raw, dict):
            raw = raw.get("waypoints", [])

        try:
            waypoints = parse_waypoints(raw, min_points=2 if options["allow_two_points"] else 3)
        except RouteBuildError as exc:
            raise CommandError(str(exc))
        except ApiError:
            raise CommandError("every waypoint needs real numeric lat/lng (fill in the placeholders first)")
        try:
            result = build_route_osrm(waypoints, base_url=options["osrm_url"])
        except RouteBuildError as exc:
            raise CommandError(str(exc))

        preview = Path(options["preview"] or f"route_previews/{service.slug}.geojson")
        preview.parent.mkdir(parents=True, exist_ok=True)
        features = [linestring_to_feature(result.line, {"name": service.name_ar, "distance_m": round(result.distance_m)})]
        features += [
            {
                "type": "Feature",
                "properties": {"name": w.name, "order": i},
                "geometry": {"type": "Point", "coordinates": [w.lng, w.lat]},
            }
            for i, w in enumerate(waypoints)
        ]
        preview.write_text(
            json.dumps({"type": "FeatureCollection", "features": features}, ensure_ascii=False), encoding="utf-8"
        )

        self.stdout.write(
            f"Route: {len(result.line.coords)} points, {result.distance_m / 1000:.2f} km, "
            f"{result.duration_s / 60:.1f} min. Preview: {preview} (open in geojson.io and check every street)."
        )
        if options["save"]:
            service.set_route(result.line, Service.RouteSource.OSRM, waypoints=[w.as_dict() for w in waypoints])
            service.full_clean()
            service.save()
            self.stdout.write(self.style.SUCCESS(f"Saved to '{service.slug}' as UNVERIFIED (version {service.version})."))
        else:
            self.stdout.write("Dry run: nothing saved (pass --save).")
