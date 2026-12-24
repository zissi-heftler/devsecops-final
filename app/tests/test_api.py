import sqlite3
import pytest
from fastapi.testclient import TestClient
from prometheus_client import REGISTRY
from main import app, DB_PATH, init_db


@pytest.fixture(autouse=True)
def clean_db():
    """Wipe items table before each test for isolation."""
    init_db()
    with sqlite3.connect(DB_PATH) as conn:
        conn.execute("DELETE FROM items")
    yield


@pytest.fixture()
def client():
    return TestClient(app)


# --- /health ---

def test_health(client):
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json() == {"status": "ok"}


# --- GET /items ---

def test_list_items_empty(client):
    r = client.get("/items")
    assert r.status_code == 200
    assert r.json() == []


def test_list_items_after_insert(client):
    client.post("/items", json={"name": "apple"})
    r = client.get("/items")
    assert r.status_code == 200
    items = r.json()
    assert len(items) == 1
    assert items[0]["name"] == "apple"
    assert "id" in items[0]


# --- POST /items ---

def test_create_item_returns_201(client):
    r = client.post("/items", json={"name": "banana"})
    assert r.status_code == 201


def test_create_item_response_shape(client):
    r = client.post("/items", json={"name": "cherry"})
    body = r.json()
    assert body["name"] == "cherry"
    assert isinstance(body["id"], int)


def test_create_multiple_items(client):
    client.post("/items", json={"name": "a"})
    client.post("/items", json={"name": "b"})
    r = client.get("/items")
    assert len(r.json()) == 2


def test_create_item_missing_name(client):
    r = client.post("/items", json={})
    assert r.status_code == 422


def test_items_have_unique_ids(client):
    r1 = client.post("/items", json={"name": "x"})
    r2 = client.post("/items", json={"name": "y"})
    assert r1.json()["id"] != r2.json()["id"]


# --- DELETE /items/{id} ---

def test_delete_item(client):
    item_id = client.post("/items", json={"name": "to-delete"}).json()["id"]
    r = client.delete(f"/items/{item_id}")
    assert r.status_code == 204
    assert client.get("/items").json() == []


def test_delete_nonexistent_item(client):
    r = client.delete("/items/9999")
    assert r.status_code == 404


def test_delete_only_target_item(client):
    id_a = client.post("/items", json={"name": "keep"}).json()["id"]
    id_b = client.post("/items", json={"name": "remove"}).json()["id"]
    client.delete(f"/items/{id_b}")
    items = client.get("/items").json()
    assert len(items) == 1
    assert items[0]["id"] == id_a


# --- /metrics ---

def sample(name, **labels):
    """Current value of one metric sample. The registry is shared by all tests,
    so compare before and after instead of expecting absolute values."""
    return REGISTRY.get_sample_value(name, labels) or 0.0


def test_metrics_responds(client):
    r = client.get("/metrics")
    assert r.status_code == 200
    assert "items_created_total" in r.text
    assert "items_deleted_total" in r.text


def test_health_and_metrics_are_not_in_request_metrics(client):
    client.get("/health")
    client.get("/metrics")
    body = client.get("/metrics").text
    assert 'handler="/health"' not in body
    assert 'handler="/metrics"' not in body


def test_created_and_deleted_counters_increase(client):
    created = sample("items_created_total")
    deleted = sample("items_deleted_total")
    item_id = client.post("/items", json={"name": "counted"}).json()["id"]
    client.delete(f"/items/{item_id}")
    assert sample("items_created_total") == created + 1
    assert sample("items_deleted_total") == deleted + 1


def test_failed_requests_do_not_increase_item_counters(client):
    created = sample("items_created_total")
    deleted = sample("items_deleted_total")
    client.post("/items", json={})
    client.delete("/items/9999")
    assert sample("items_created_total") == created
    assert sample("items_deleted_total") == deleted


def test_server_error_is_counted():
    # Drop the table to force a real 500, as in the MONITORING_PLAN.md demo.
    # The clean_db fixture recreates it before the next test.
    with sqlite3.connect(DB_PATH) as conn:
        conn.execute("DROP TABLE items")
    labels = {"handler": "/items", "method": "GET", "status": "5xx"}
    before = sample("http_requests_total", **labels)
    r = TestClient(app, raise_server_exceptions=False).get("/items")
    assert r.status_code == 500
    assert sample("http_requests_total", **labels) == before + 1
