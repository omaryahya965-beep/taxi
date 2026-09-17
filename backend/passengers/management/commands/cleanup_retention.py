from django.core.management.base import BaseCommand

from passengers.retention import run_retention_cleanup


class Command(BaseCommand):
    help = "Apply retention policies (old terminal requests, location history, stale guest sessions)."

    def handle(self, *args, **options):
        self.stdout.write(str(run_retention_cleanup()))
