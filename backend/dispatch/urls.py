from django.urls import path

from .views import DeclineOfferView, MyOfferView

urlpatterns = [
    path("driver/offer/", MyOfferView.as_view(), name="driver-offer"),
    path("driver/passengers/<uuid:pk>/decline/", DeclineOfferView.as_view(), name="driver-decline"),
]
