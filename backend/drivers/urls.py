from django.urls import path

from .views import (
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
    path("reports/", DriverReportView.as_view(), name="driver-reports"),
]
