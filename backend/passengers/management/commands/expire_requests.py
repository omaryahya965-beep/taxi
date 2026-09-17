from django.core.management.base import BaseCommand

from passengers.lifecycle import expire_due_requests


class Command(BaseCommand):
    help = "Expire passenger requests past expires_at and broadcast their removal (one pass)."

    def handle(self, *args, **options):
        self.stdout.write(f"expired {expire_due_requests()} requests")
