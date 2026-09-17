from django.db import models


class Direction(models.TextChoices):
    A_TO_B = "a_to_b", "من البداية إلى النهاية"
    B_TO_A = "b_to_a", "من النهاية إلى البداية"


def validate_direction(value):
    from .exceptions import Errors

    if value not in Direction.values:
        raise Errors.invalid_direction()
    return value
