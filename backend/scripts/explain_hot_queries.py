"""EXPLAIN ANALYZE the hot ORM queries on synthetic data, then roll everything back.

    python scripts/explain_hot_queries.py [--rows 50000]

Nothing is persisted: the data is created inside a transaction that is always
rolled back. Use it after schema/index changes to confirm index usage.
"""

import argparse
import os
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
os.environ.setdefault("DJANGO_SETTINGS_MODULE", "config.settings")

import django  # noqa: E402

django.setup()

from django.db import connection, transaction  # noqa: E402
from django.utils import timezone  # noqa: E402

from drivers.models import Driver  # noqa: E402
from passengers.models import ACTIVE_STATUSES, TERMINAL_STATUSES, PassengerRequest  # noqa: E402
from services.models import Service  # noqa: E402


class Rollback(Exception):
    pass


def seed(rows: int):
    services = [
        Service.objects.create(slug=f"explain-{uuid.uuid4().hex[:8]}", name_ar="x", start_name="a", end_name="b")
        for _ in range(20)
    ]
    ids = ",".join(f"'{s.id}'::uuid" for s in services)
    with connection.cursor() as cur:
        cur.execute(
            """
            INSERT INTO passengers_guestpassenger (id, installation_id, secret_hash, platform, is_blocked, created_at, last_seen_at)
            SELECT gen_random_uuid(), gen_random_uuid(), md5(g::text), '', false, now(), now() - (g %% 40) * interval '1 day'
            FROM generate_series(1, %s) g
            """,
            [rows],
        )
        # ~5% active, the rest terminal history spread over the last 3 days.
        cur.execute(
            f"""
            WITH g AS (
              SELECT p.id AS passenger_id, row_number() OVER () AS n
              FROM passengers_guestpassenger p
            ), svc AS (SELECT array[{ids}] AS arr)
            INSERT INTO passengers_passengerrequest
              (id, passenger_id, service_id, direction, location, status, expires_at, created_at, updated_at,
               acknowledged_at, picked_up_at)
            SELECT gen_random_uuid(), g.passenger_id, svc.arr[1 + (g.n % 20)],
                   CASE WHEN g.n % 2 = 0 THEN 'a_to_b' ELSE 'b_to_a' END,
                   ST_SetSRID(ST_MakePoint(35.15 + random() * 0.1, 31.85 + random() * 0.1), 4326),
                   CASE WHEN g.n % 20 = 0 THEN 'waiting'
                        WHEN g.n % 20 = 1 THEN 'acknowledged'
                        WHEN g.n % 3 = 0 THEN 'cancelled'
                        WHEN g.n % 3 = 1 THEN 'expired'
                        ELSE 'picked_up' END,
                   now() + ((g.n % 40) - 10) * interval '1 minute',
                   now() - (g.n % 4320) * interval '1 minute',
                   now() - (g.n % 4320) * interval '1 minute',
                   CASE WHEN g.n % 20 = 0 OR g.n % 3 IN (0, 1) AND g.n % 20 > 1 THEN NULL ELSE now() END,
                   CASE WHEN g.n % 20 > 1 AND g.n % 3 = 2 THEN now() ELSE NULL END
            FROM g, svc
            """
        )
        cur.execute("ANALYZE passengers_passengerrequest; ANALYZE passengers_guestpassenger;")
    return services


def show(title, qs):
    print(f"\n=== {title}\n{qs.explain(analyze=True, buffers=True)}")


def main(rows: int):
    try:
        with transaction.atomic():
            services = seed(rows)
            now = timezone.now()
            svc = services[3]
            sample = PassengerRequest.objects.filter(service=svc).values_list("passenger_id", flat=True).first()

            show(
                "driver snapshot (partition, active, not expired)",
                PassengerRequest.objects.active(now).in_partition(svc.id, "a_to_b").order_by("created_at"),
            )
            show(
                "passenger current request",
                PassengerRequest.objects.active(now).filter(passenger_id=sample, service_id=svc.id).order_by("-updated_at")[:1],
            )
            show(
                "expiry job batch",
                PassengerRequest.objects.filter(status__in=ACTIVE_STATUSES, expires_at__lte=now).order_by("expires_at")[:500],
            )
            show(
                "retention: terminal rows older than 24h",
                PassengerRequest.objects.filter(
                    status__in=TERMINAL_STATUSES, updated_at__lt=now - timezone.timedelta(hours=24)
                ).values("id"),
            )
            show(
                "visible drivers for a partition",
                Driver.objects.visible(svc.id, "a_to_b"),
            )
            raise Rollback
    except Rollback:
        print("\n(rolled back; nothing persisted)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--rows", type=int, default=50000)
    main(parser.parse_args().rows)
