from django.urls import path

from .views import DriverLoginView, DriverRegisterView, LogoutView, MeView, ThrottledTokenRefreshView

urlpatterns = [
    path("driver/login/", DriverLoginView.as_view(), name="driver-login"),
    path("driver/register/", DriverRegisterView.as_view(), name="driver-register"),
    path("token/refresh/", ThrottledTokenRefreshView.as_view(), name="token-refresh"),
    path("logout/", LogoutView.as_view(), name="logout"),
    path("me/", MeView.as_view(), name="auth-me"),
]
