import pytest
from django.test import Client


@pytest.mark.django_db
def test_cron_is_closed_without_the_secret(monkeypatch):
    monkeypatch.setenv("CRON_SECRET", "s3cret")
    client = Client()
    assert client.get("/api/internal/cron/").status_code == 404
    assert client.get("/api/internal/cron/", HTTP_AUTHORIZATION="Bearer wrong").status_code == 404


@pytest.mark.django_db
def test_cron_is_closed_when_no_secret_is_configured(monkeypatch):
    monkeypatch.delenv("CRON_SECRET", raising=False)
    assert Client().get("/api/internal/cron/", HTTP_AUTHORIZATION="Bearer ").status_code == 404


@pytest.mark.django_db
def test_cron_runs_jobs_on_a_deployment_specific_host(monkeypatch, settings):
    settings.ALLOWED_HOSTS = ["api.example.test"]
    monkeypatch.setenv("CRON_SECRET", "s3cret")
    response = Client().get(
        "/api/internal/cron/",
        HTTP_AUTHORIZATION="Bearer s3cret",
        HTTP_HOST="proj-abc123-team.vercel.app",
    )
    assert response.status_code == 200
    assert set(response.json()) == {"expired_requests", "stale_drivers_offline", "retention"}


@pytest.mark.django_db
def test_other_paths_keep_strict_host_validation(monkeypatch, settings):
    settings.ALLOWED_HOSTS = ["api.example.test"]
    monkeypatch.setenv("CRON_SECRET", "s3cret")
    response = Client().get(
        "/api/health/", HTTP_AUTHORIZATION="Bearer s3cret", HTTP_HOST="proj-abc123-team.vercel.app"
    )
    assert response.status_code == 400
