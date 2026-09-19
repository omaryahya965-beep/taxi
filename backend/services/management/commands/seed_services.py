import json
from pathlib import Path

from django.contrib.gis.geos import Point
from django.core.management.base import BaseCommand, CommandError

from services.models import Service

DEFAULT_CATALOGUE = Path(__file__).resolve().parents[2] / "route_data" / "services.json"


class Command(BaseCommand):
    help = (
        "Create any service listed in the catalogue (services/route_data/services.json) "
        "that does not exist yet. Existing services are never modified, so live tuning "
        "(widths, validation flags, zooms) is safe to re-run against. No geometry is "
        "seeded: import it per service with import_route_geojson / "
        "import_service_area_geojson."
    )

    def add_arguments(self, parser):
        parser.add_argument(
            "--catalogue",
            default=str(DEFAULT_CATALOGUE),
            help="JSON file describing the services (defaults to services/route_data/services.json)",
        )
        parser.add_argument("--service", help="only seed this slug (default: every entry)")

    def handle(self, *args, **options):
        path = Path(options["catalogue"])
        if not path.exists():
            raise CommandError(f"{path} not found")
        try:
            catalogue = json.loads(path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            raise CommandError(f"invalid catalogue JSON: {exc}")
        entries = catalogue.get("services")
        if not isinstance(entries, list) or not entries:
            raise CommandError("catalogue must contain a non-empty 'services' list")

        only = options.get("service")
        seeded = 0
        for entry in entries:
            slug = entry.get("slug")
            if not slug:
                raise CommandError("every catalogue entry needs a 'slug'")
            if only and slug != only:
                continue
            seeded += 1
            defaults = {k: v for k, v in entry.items() if k not in ("slug", "center")}
            center = entry.get("center")
            if center:
                defaults["center"] = Point(center["lng"], center["lat"], srid=4326)
            service, created = Service.objects.get_or_create(slug=slug, defaults=defaults)
            state = "created" if created else "already exists (left untouched)"
            self.stdout.write(self.style.SUCCESS(f"service '{service.slug}' {state} (id {service.id})"))

        if only and seeded == 0:
            raise CommandError(f"no catalogue entry with slug '{only}'")
