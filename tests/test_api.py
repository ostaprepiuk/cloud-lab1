"""Тести: cache-aside та ідемпотентні записи.

Запуск:  pip install -r requirements.txt -r requirements-dev.txt && pytest -v
Використовують SQLite та fakeredis, тож ні Postgres, ні Redis не потрібні.
"""
import os
import uuid

os.environ["DATABASE_URL"] = "sqlite:///./test.db"
os.environ["REDIS_URL"] = "redis://fake"
os.environ["CACHE_ENABLED"] = "true"
if os.path.exists("test.db"):
    os.remove("test.db")

import fakeredis  # noqa: E402
import pytest  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

import main  # noqa: E402

main.set_redis(fakeredis.FakeRedis(decode_responses=True))
client = TestClient(main.app)


@pytest.fixture
def pet_id():
    return client.post("/pets", json={"name": "Murka", "species": "cat"}).json()["id"]


def count_schedules():
    with main.SessionLocal() as db:
        return db.query(main.FeedSchedule).count()


def test_cache_aside_miss_then_hit(pet_id):
    s = client.post("/schedules", json={"time": "08:00", "portion_size": 50, "pet_id": pet_id}).json()
    first = client.get(f"/schedules/{s['id']}")
    queries_after_first = main.DB_QUERIES["count"]
    second = client.get(f"/schedules/{s['id']}")
    assert first.headers["X-Cache"] == "MISS"
    assert second.headers["X-Cache"] == "HIT"
    assert first.json() == second.json()
    # Попадання в кеш не робить жодного SQL-запиту
    assert main.DB_QUERIES["count"] == queries_after_first


def test_pet_and_list(pet_id):
    assert client.get(f"/pets/{pet_id}").json()["name"] == "Murka"
    assert isinstance(client.get("/schedules").json(), list)
    assert client.get("/pets/999999").status_code == 404


def test_idempotency_one_write_two_identical_responses(pet_id):
    key = str(uuid.uuid4())
    body = {"time": "09:30", "portion_size": 70, "pet_id": pet_id}
    before = count_schedules()
    r1 = client.post("/schedules", json=body, headers={"Idempotency-Key": key})
    r2 = client.post("/schedules", json=body, headers={"Idempotency-Key": key})
    assert r1.status_code == r2.status_code == 201
    assert r1.json() == r2.json()
    assert r1.headers["Idempotent-Replayed"] == "false"
    assert r2.headers["Idempotent-Replayed"] == "true"
    assert count_schedules() == before + 1  # рівно один запис у БД


def test_idempotency_key_with_other_body_rejected(pet_id):
    key = str(uuid.uuid4())
    client.post("/schedules", json={"time": "10:00", "portion_size": 10, "pet_id": pet_id},
                headers={"Idempotency-Key": key})
    r = client.post("/schedules", json={"time": "11:00", "portion_size": 10, "pet_id": pet_id},
                    headers={"Idempotency-Key": key})
    assert r.status_code == 422


def test_without_key_each_post_writes(pet_id):
    before = count_schedules()
    body = {"time": "12:00", "portion_size": 20, "pet_id": pet_id}
    client.post("/schedules", json=body)
    client.post("/schedules", json=body)
    assert count_schedules() == before + 2
