from django.urls import path

from .views import (
    AcknowledgeView,
    DriverLocationView,
    DriverMeView,
    DriverPassengersView,
    DriverReportView,
    EndServiceView,
    PickupView,
    StartServiceView,
)

urlpatterns = [
    path("me/", DriverMeView.as_view(), name="driver-me"),
    path("start-service/", StartServiceView.as_view(), name="driver-start-service"),
    path("end-service/", EndServiceView.as_view(), name="driver-end-service"),
    path("location/", DriverLocationView.as_view(), name="driver-location"),
    path("passengers/", DriverPassengersView.as_view(), name="driver-passengers"),
    path("passengers/<uuid:pk>/acknowledge/", AcknowledgeView.as_view(), name="driver-acknowledge"),
    path("passengers/<uuid:pk>/pickup/", PickupView.as_view(), name="driver-pickup"),
    path("reports/", DriverReportView.as_view(), name="driver-reports"),
]
