import uuid

from django.core.management.base import CommandError

from services.models import Service


def get_service(identifier: str) -> Service:
    service = Service.objects.filter(slug=identifier).first()
    if service is None:
        try:
            service = Service.objects.filter(pk=uuid.UUID(identifier)).first()
        except ValueError:
            service = None
    if service is None:
        raise CommandError(f"service '{identifier}' not found (use slug or UUID)")
    return service
