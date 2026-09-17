from django.core.management.base import BaseCommand, CommandError
from django.utils import timezone

from ._helpers import get_service


class Command(BaseCommand):
    help = "Mark a route as visually verified; optionally enable corridor validation."

    def add_arguments(self, parser):
        parser.add_argument("--service", required=True, help="service slug or UUID")
        parser.add_argument("--enable-corridor", action="store_true")
        parser.add_argument("--corridor-width", type=int, default=None, help="metres")

    def handle(self, *args, **options):
        service = get_service(options["service"])
        if service.route_geom is None:
            raise CommandError("service has no route geometry to verify")
        service.route_verified = True
        service.route_verified_at = timezone.now()
        if options["corridor_width"]:
            service.corridor_width_m = options["corridor_width"]
        if options["enable_corridor"]:
            service.corridor_validation_enabled = True
        service.full_clean()
        service.save()
        corridor = "ON" if service.corridor_validation_enabled else "off"
        self.stdout.write(
            self.style.SUCCESS(
                f"'{service.slug}' verified; corridor validation {corridor} "
                f"({service.corridor_width_m} m); version {service.version}."
            )
        )
