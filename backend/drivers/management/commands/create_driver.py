from django.core.management.base import BaseCommand, CommandError
from django.db import transaction

from accounts.models import User
from drivers.models import Driver


class Command(BaseCommand):
    help = "Create (or update) a driver account. Drivers are provisioned by the operator, not self-registered."

    def add_arguments(self, parser):
        parser.add_argument("--email", required=True)
        parser.add_argument("--password", required=True)
        parser.add_argument("--name", default="")
        parser.add_argument("--phone", default="")
        parser.add_argument("--vehicle", default="", help="vehicle / service number")
        parser.add_argument("--seats", type=int, default=7)

    def handle(self, *args, **options):
        if not 1 <= options["seats"] <= 20:
            raise CommandError("--seats must be 1..20")
        email = options["email"].strip().lower()
        with transaction.atomic():
            user = User.objects.filter(email=email).first()
            created = user is None
            if created:
                user = User.objects.create_user(email, options["password"], full_name=options["name"], phone=options["phone"])
            else:
                user.set_password(options["password"])
                if options["name"]:
                    user.full_name = options["name"]
                user.save()
            driver, _ = Driver.objects.get_or_create(user=user)
            if options["vehicle"]:
                driver.vehicle_number = options["vehicle"]
            driver.seat_capacity = options["seats"]
            driver.available_seats = min(driver.available_seats, options["seats"]) if not created else options["seats"]
            driver.save()
        self.stdout.write(self.style.SUCCESS(f"{'created' if created else 'updated'} driver {email} (vehicle '{driver.vehicle_number}')"))
