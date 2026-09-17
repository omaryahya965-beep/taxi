"""Database-level guarantees the application relies on (indexes and constraints)."""

import pytest
from django.db import connection

pytestmark = pytest.mark.django_db


def indexes(table):
    with connection.cursor() as cur:
        cur.execute("SELECT indexname, indexdef FROM pg_indexes WHERE tablename = %s", [table])
        return dict(cur.fetchall())


def test_one_active_request_is_a_partial_unique_index():
    idx = indexes("passengers_passengerrequest")
    definition = idx["uniq_active_request_per_passenger_partition"]
    assert "UNIQUE" in definition
    assert "(passenger_id, service_id, direction)" in definition
    assert "waiting" in definition and "acknowledged" in definition


@pytest.mark.parametrize(
    "name,columns,statuses",
    [
        ("request_partition_active_idx", "(service_id, direction, expires_at)", ("waiting", "acknowledged")),
        ("request_active_expiry_idx", "(expires_at)", ("waiting", "acknowledged")),
        ("request_terminal_updated_idx", "(updated_at)", ("picked_up", "cancelled", "expired")),
    ],
)
def test_hot_path_indexes_are_partial(name, columns, statuses):
    definition = indexes("passengers_passengerrequest")[name]
    assert columns in definition
    assert "WHERE" in definition
    for status in statuses:
        assert status in definition


@pytest.mark.parametrize(
    "table,column",
    [
        ("passengers_passengerrequest", "location"),
        ("drivers_driver", "location"),
        ("services_service", "route_geom"),
    ],
)
def test_spatial_columns_have_gist_indexes(table, column):
    assert any("USING gist" in d and f"({column})" in d for d in indexes(table).values())


def test_redundant_indexes_are_not_created():
    driver_idx = indexes("drivers_driver")
    # service_id is served by driver_partition_idx (leading column).
    assert not any(d.endswith("(service_id)") for d in driver_idx.values())
    assert "driver_partition_idx" in driver_idx
    event_idx = indexes("drivers_driverlocationevent")
    assert not any(d.endswith("(driver_id)") for d in event_idx.values())
    guest_idx = indexes("passengers_guestpassenger")
    assert not any("installation_id" in d for d in guest_idx.values())
