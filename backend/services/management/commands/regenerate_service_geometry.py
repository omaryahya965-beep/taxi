import time

from django.core.management.base import BaseCommand, CommandError

from services import geometry
from services.models import Service

from ._helpers import get_service


class Command(BaseCommand):
    help = (
        "Rebuild the persisted service-area polygon/bounds (slow: seconds per service). "
        "Normally unnecessary -- Service.save() regenerates it whenever route_geom, "
        "service_area_geom, service_area_width_m, map_padding_m or center change. Use after a "
        "geometry algorithm change, or --check in deploy scripts to fail on stale/not-ready services."
    )

    def add_arguments(self, parser):
        parser.add_argument("--service", help="service slug or UUID (default: every service)")
        parser.add_argument("--force", action="store_true", help="rebuild even if the stored polygon looks current")
        parser.add_argument("--check", action="store_true", help="only report stale/not-ready services; exit 1 if any")

    def handle(self, *args, **options):
        services = [get_service(options["service"])] if options["service"] else list(Service.objects.all())
        bad = 0
        for service in services:
            state = "not-ready" if not geometry.is_ready(service) else ("stale" if geometry.is_stale(service) else "ok")
            if options["check"]:
                self.stdout.write(f"{service.slug}: {state}")
                bad += state != "ok"
                continue
            if state == "ok" and not options["force"]:
                self.stdout.write(f"{service.slug}: up to date")
                continue
            t = time.perf_counter()
            geometry.regenerate(service)
            service.save(update_fields=["area_polygon", "map_derived", "area_inputs_hash"])
            self.stdout.write(f"{service.slug}: regenerated in {time.perf_counter() - t:.1f}s")
        if options["check"] and bad:
            raise CommandError(f"{bad} service(s) stale or not ready")
