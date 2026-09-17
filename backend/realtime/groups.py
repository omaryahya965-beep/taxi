"""Channel-layer group names.

Groups are partitioned by service + direction so a client can never receive
events from another route or direction:

* ``service_<service_id>_<direction>``        waiting-passenger events; only active
                                              drivers of that partition may join.
* ``service_<service_id>_<direction>_fleet``  driver position/availability events;
                                              passengers and drivers may join.
* ``guest_<guest_id>``                        one passenger's own request events.
* ``user_<user_id>``                          control messages for one driver's sockets
                                              (e.g. subscription revocation).
"""


def passengers_group(service_id, direction: str) -> str:
    return f"service_{service_id}_{direction}"


def fleet_group(service_id, direction: str) -> str:
    return f"service_{service_id}_{direction}_fleet"


def guest_group(guest_id) -> str:
    return f"guest_{guest_id}"


def user_group(user_id) -> str:
    return f"user_{user_id}"
