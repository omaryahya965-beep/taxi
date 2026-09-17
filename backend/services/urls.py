from django.urls import path

from drivers.views import ServiceActiveDriversView

from .views import ServiceAreaUpdateView, ServiceDetailView, ServiceListView, ServiceRouteUpdateView

urlpatterns = [
    path("services/", ServiceListView.as_view(), name="service-list"),
    path("services/<uuid:pk>/", ServiceDetailView.as_view(), name="service-detail"),
    path("services/<uuid:pk>/route/", ServiceRouteUpdateView.as_view(), name="service-route-update"),
    path("services/<uuid:pk>/service-area/", ServiceAreaUpdateView.as_view(), name="service-area-update"),
    path("services/<uuid:pk>/drivers/", ServiceActiveDriversView.as_view(), name="service-active-drivers"),
]
