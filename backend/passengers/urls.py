from django.urls import path

from .views import CancelRequestView, CurrentRequestView, GuestSessionView, WaitHereView

urlpatterns = [
    path("session/", GuestSessionView.as_view(), name="passenger-session"),
    path("request/current/", CurrentRequestView.as_view(), name="passenger-current-request"),
    path("wait-here/", WaitHereView.as_view(), name="passenger-wait-here"),
    path("request/<uuid:pk>/cancel/", CancelRequestView.as_view(), name="passenger-cancel-request"),
]
