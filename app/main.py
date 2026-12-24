import os
import sqlite3
from contextlib import contextmanager
from fastapi import FastAPI, HTTPException, Response
from prometheus_client import Counter
from prometheus_fastapi_instrumentator import Instrumentator
from pydantic import BaseModel

app = FastAPI(title="items-api")

# Request count and latency for every route, served at /metrics. The probes and
# the scrapes themselves are left out so they don't drown out real traffic.
Instrumentator(excluded_handlers=["^/health$", "^/metrics$"]).instrument(app).expose(
    app, include_in_schema=False
)

ITEMS_CREATED = Counter("items_created_total", "Items created.")
ITEMS_DELETED = Counter("items_deleted_total", "Items deleted.")

DB_PATH = os.environ.get("DB_PATH", "items.db")


def init_db():
    with sqlite3.connect(DB_PATH) as conn:
        conn.execute(
            "CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)"
        )


init_db()


@contextmanager
def get_conn():
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    try:
        yield conn
        conn.commit()
    finally:
        conn.close()


class ItemIn(BaseModel):
    name: str


class ItemOut(BaseModel):
    id: int
    name: str


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/items", response_model=list[ItemOut])
def list_items():
    with get_conn() as conn:
        rows = conn.execute("SELECT id, name FROM items").fetchall()
    return [dict(r) for r in rows]


@app.post("/items", response_model=ItemOut, status_code=201)
def create_item(item: ItemIn):
    with get_conn() as conn:
        cur = conn.execute("INSERT INTO items (name) VALUES (?)", (item.name,))
    ITEMS_CREATED.inc()  # after the commit, so failed writes aren't counted
    return {"id": cur.lastrowid, "name": item.name}


@app.delete("/items/{item_id}", status_code=204)
def delete_item(item_id: int):
    with get_conn() as conn:
        result = conn.execute("DELETE FROM items WHERE id = ?", (item_id,))
        if result.rowcount == 0:
            raise HTTPException(status_code=404, detail="item not found")
    ITEMS_DELETED.inc()
    return Response(status_code=204)
