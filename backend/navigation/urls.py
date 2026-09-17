from django.urls import path

from .views import PickupRouteView

urlpatterns = [
    path("pickup-route/", PickupRouteView.as_view(), name="navigation-pickup-route"),
]
