from django.urls import path

from .views import (
    ApproachRequestView,
    CancelApproachView,
    DriverLocationView,
    DriverMeView,
    DriverPassengersView,
    DriverReportView,
    EndServiceView,
    StartServiceView,
)

urlpatterns = [
    path("me/", DriverMeView.as_view(), name="driver-me"),
    path("start-service/", StartServiceView.as_view(), name="driver-start-service"),
    path("end-service/", EndServiceView.as_view(), name="driver-end-service"),
    path("location/", DriverLocationView.as_view(), name="driver-location"),
    path("passengers/", DriverPassengersView.as_view(), name="driver-passengers"),
    path("requests/<uuid:pk>/approach/", ApproachRequestView.as_view(), name="driver-approach-request"),
    path("requests/<uuid:pk>/cancel-approach/", CancelApproachView.as_view(), name="driver-cancel-approach"),
    path("reports/", DriverReportView.as_view(), name="driver-reports"),
]
