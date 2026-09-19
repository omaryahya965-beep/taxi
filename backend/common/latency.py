"""Debug-only correlated timing of explicit actions (LATENCY_LOGS=true).

A client sends ``X-Action-Id`` with "ابدأ السيرفس" / "إنهاء السيرفس" /
"أنا هون" / "إلغاء"; the request handler, the commit hook and the Channels
publish each print one line with that id and an absolute epoch-ms stamp, and
the id is carried inside the realtime event so the *receiving* client can log
its own stamps under the same id. Off by default: with the setting false every
function here returns immediately, so it has no production behaviour.
"""

import contextvars
import functools
import time

from django.conf import settings

_action_id = contextvars.ContextVar("latency_action_id", default=None)
_t0 = contextvars.ContextVar("latency_t0", default=None)


def enabled() -> bool:
    return bool(getattr(settings, "LATENCY_LOGS", False))


def current_id():
    return _action_id.get() if enabled() else None


def mark(step: str, action_id=None):
    if not enabled():
        return
    action_id = action_id or _action_id.get()
    if not action_id:
        return
    t0 = _t0.get()
    since = f" +{(time.perf_counter() - t0) * 1000:.1f}ms" if t0 else ""
    print(f"[LATENCY][{action_id}] {step} at={time.time() * 1000:.0f}{since}", flush=True)


def traced(name: str):
    """Decorate an APIView method: stamp request-received and handler-done."""

    def wrap(fn):
        @functools.wraps(fn)
        def inner(self, request, *args, **kwargs):
            if not enabled():
                return fn(self, request, *args, **kwargs)
            action_id = request.headers.get("X-Action-Id")
            if not action_id:
                return fn(self, request, *args, **kwargs)
            _action_id.set(action_id)
            _t0.set(time.perf_counter())
            mark(f"{name}:request-received")
            try:
                return fn(self, request, *args, **kwargs)
            finally:
                mark(f"{name}:handler-done(db committed)")

        return inner

    return wrap
