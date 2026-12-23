"""
Read-only smoke tests for production, run by cd.yml after the production rollout.

GET requests only: nothing is written to the production database. The same
service is exercised by test_e2e.py on dev, which does write.
Requires the app at E2E_BASE_URL (default http://localhost:8080); cd.yml provides it
with `kubectl port-forward svc/items-api -n production 8080:80`.
"""
import os
import requests
import pytest

BASE_URL = os.environ.get("E2E_BASE_URL", "http://localhost:8080")


@pytest.mark.e2e
def test_health_is_ok():
    r = requests.get(f"{BASE_URL}/health", timeout=5)
    assert r.status_code == 200
    assert r.json() == {"status": "ok"}


@pytest.mark.e2e
def test_list_items_responds():
    r = requests.get(f"{BASE_URL}/items", timeout=5)
    assert r.status_code == 200
    assert isinstance(r.json(), list)
