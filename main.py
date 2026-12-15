"""Pet Feeder API — лабораторна 2.

Модель навантаження "мало записів — багато читань":
  * pets       — "автори" (власник розкладу годування)
  * schedules  — "пости"  (розклад годування конкретного улюбленця)

Найнавантаженіші операції читання (список розкладів, розклад за id,
дані улюбленця) працюють за схемою cache-aside через Redis.
POST /schedules підтримує заголовок Idempotency-Key (бонусне завдання 7).
"""
import json
import logging
import os
import time
from typing import Optional

import redis
from fastapi import Depends, FastAPI, Header, HTTPException, Query, Response
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field
from sqlalchemy import (Column, ForeignKey, Integer, String, create_engine,
                        event, inspect, text)
from sqlalchemy.orm import Session, declarative_base, sessionmaker

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("petfeeder")

# ---------------------------------------------------------------- config
DATABASE_URL = os.getenv("DATABASE_URL", "postgresql://user:pass@localhost/db")
REDIS_URL = os.getenv("REDIS_URL", "")
CACHE_ENABLED = os.getenv("CACHE_ENABLED", "true").lower() == "true"
CACHE_TTL = int(os.getenv("CACHE_TTL", "45"))  # секунд, вимога: 30–60
CACHE_INVALIDATE_ON_WRITE = os.getenv("CACHE_INVALIDATE_ON_WRITE", "false").lower() == "true"
IDEMPOTENCY_TTL = 24 * 60 * 60

# ---------------------------------------------------------------- database
engine_kwargs = {}
if not DATABASE_URL.startswith("sqlite"):
    # 4 задачі * (10 + 10) = 80 з'єднань максимум — вкладається в ліміт db.t3.micro
    engine_kwargs = dict(pool_size=10, max_overflow=10, pool_pre_ping=True)
else:
    engine_kwargs = dict(connect_args={"check_same_thread": False})

engine = create_engine(DATABASE_URL, **engine_kwargs)
SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)
Base = declarative_base()

# Лічильник SQL-запитів цього інстансу (для порівняння навантаження на БД з кешем і без)
DB_QUERIES = {"count": 0}


@event.listens_for(engine, "before_cursor_execute")
def _count_queries(conn, cursor, statement, parameters, context, executemany):
    DB_QUERIES["count"] += 1


class Pet(Base):
    __tablename__ = "pets"
    id = Column(Integer, primary_key=True, index=True)
    name = Column(String, nullable=False)
    species = Column(String, nullable=False, default="cat")


class FeedSchedule(Base):
    __tablename__ = "schedules"
    id = Column(Integer, primary_key=True, index=True)
    time = Column(String, index=True)
    portion_size = Column(Integer)
    pet_id = Column(Integer, ForeignKey("pets.id"), index=True, nullable=True)


def init_db() -> None:
    Base.metadata.create_all(bind=engine)
    # Таблиця schedules існувала з лаби 1 без pet_id — додаємо колонку, якщо її нема
    cols = {c["name"] for c in inspect(engine).get_columns("schedules")}
    if "pet_id" not in cols:
        with engine.begin() as conn:
            conn.execute(text("ALTER TABLE schedules ADD COLUMN pet_id INTEGER REFERENCES pets(id)"))
        log.info("migrated: schedules.pet_id added")


init_db()

# ---------------------------------------------------------------- cache
_redis: Optional[redis.Redis] = None


def get_redis() -> Optional[redis.Redis]:
    global _redis
    if not REDIS_URL:
        return None
    if _redis is None:
        _redis = redis.Redis.from_url(REDIS_URL, socket_timeout=0.5,
                                      socket_connect_timeout=0.5, decode_responses=True)
    return _redis


def set_redis(client: Optional[redis.Redis]) -> None:
    """Для тестів: підставити fakeredis."""
    global _redis
    _redis = client


def cache_get(key: str):
    if not CACHE_ENABLED:
        return None
    r = get_redis()
    if r is None:
        return None
    try:
        raw = r.get(key)
        return json.loads(raw) if raw is not None else None
    except redis.RedisError as e:  # кеш недоступний — працюємо без нього
        log.warning("cache get failed: %s", e)
        return None


def cache_set(key: str, value) -> None:
    if not CACHE_ENABLED:
        return
    r = get_redis()
    if r is None:
        return
    try:
        r.set(key, json.dumps(value), ex=CACHE_TTL)
    except redis.RedisError as e:
        log.warning("cache set failed: %s", e)


def cache_delete(*keys: str) -> None:
    r = get_redis()
    if r is None or not CACHE_ENABLED:
        return
    try:
        r.delete(*keys)
    except redis.RedisError as e:
        log.warning("cache delete failed: %s", e)


def cached(key: str, loader, response: Response):
    """Cache-aside: спершу кеш; якщо промах — БД, запис у кеш з TTL, повернення."""
    value = cache_get(key)
    if value is not None:
        response.headers["X-Cache"] = "HIT"
        return value
    value = loader()
    if value is not None:
        cache_set(key, value)
    response.headers["X-Cache"] = "MISS" if CACHE_ENABLED and get_redis() else "BYPASS"
    return value


# ---------------------------------------------------------------- schemas
class PetIn(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    species: str = Field(default="cat", max_length=50)


class ScheduleIn(BaseModel):
    time: str = Field(pattern=r"^\d{2}:\d{2}$", examples=["08:30"])
    portion_size: int = Field(gt=0, le=1000)
    pet_id: Optional[int] = None


def pet_dict(p: Pet) -> dict:
    return {"id": p.id, "name": p.name, "species": p.species}


def schedule_dict(s: FeedSchedule) -> dict:
    return {"id": s.id, "time": s.time, "portion_size": s.portion_size, "pet_id": s.pet_id}


# ---------------------------------------------------------------- app
app = FastAPI(title="Pet Feeder API")


def get_db():
    db = SessionLocal()
    try:
        yield db
    finally:
        db.close()


@app.get("/health")
def health_check():
    return {"status": "ok"}


@app.get("/stats")
def stats(db: Session = Depends(get_db)):
    """Службовий ендпоінт: скільки SQL-запитів зробив цей інстанс + загальна статистика Postgres."""
    result = {"instance_db_queries": DB_QUERIES["count"], "cache_enabled": CACHE_ENABLED,
              "cache_ttl": CACHE_TTL}
    if engine.dialect.name == "postgresql":
        row = db.execute(text(
            "SELECT xact_commit, tup_returned, tup_fetched, tup_inserted "
            "FROM pg_stat_database WHERE datname = current_database()")).mappings().first()
        result["postgres"] = dict(row) if row else None
    return result


# ---- pets ("автори")
@app.post("/pets", status_code=201)
def create_pet(body: PetIn, db: Session = Depends(get_db)):
    pet = Pet(name=body.name, species=body.species)
    db.add(pet)
    db.commit()
    db.refresh(pet)
    return pet_dict(pet)


@app.get("/pets/{pet_id}")
def get_pet(pet_id: int, response: Response, db: Session = Depends(get_db)):
    def load():
        p = db.get(Pet, pet_id)
        return pet_dict(p) if p else None

    data = cached(f"pet:{pet_id}", load, response)
    if data is None:
        raise HTTPException(status_code=404, detail="Pet not found")
    return data


# ---- schedules ("пости")
@app.get("/schedules")
def get_schedules(response: Response, limit: int = Query(20, ge=1, le=100),
                  db: Session = Depends(get_db)):
    def load():
        rows = db.query(FeedSchedule).order_by(FeedSchedule.id.desc()).limit(limit).all()
        return [schedule_dict(s) for s in rows]

    return cached(f"schedules:list:{limit}", load, response)


@app.get("/schedules/{schedule_id}")
def get_schedule(schedule_id: int, response: Response, db: Session = Depends(get_db)):
    def load():
        s = db.get(FeedSchedule, schedule_id)
        return schedule_dict(s) if s else None

    data = cached(f"schedule:{schedule_id}", load, response)
    if data is None:
        raise HTTPException(status_code=404, detail="Schedule not found")
    return data


def _create_schedule(body: ScheduleIn, db: Session) -> dict:
    if body.pet_id is not None and db.get(Pet, body.pet_id) is None:
        raise HTTPException(status_code=422, detail="pet_id does not exist")
    s = FeedSchedule(time=body.time, portion_size=body.portion_size, pet_id=body.pet_id)
    db.add(s)
    db.commit()
    db.refresh(s)
    if CACHE_INVALIDATE_ON_WRITE:
        cache_delete("schedules:list:20", "schedules:list:50", "schedules:list:100")
    return schedule_dict(s)


@app.post("/schedules", status_code=201)
def create_schedule(body: ScheduleIn, db: Session = Depends(get_db),
                    idempotency_key: Optional[str] = Header(default=None, alias="Idempotency-Key")):
    if not idempotency_key:
        return _create_schedule(body, db)

    r = get_redis()
    if r is None:
        raise HTTPException(status_code=503, detail="Idempotency store unavailable")

    key = f"idem:{idempotency_key}"
    request_fp = json.dumps(body.model_dump(), sort_keys=True)

    # Атомарно "бронюємо" ключ: SET NX. Якщо ключ уже є — це повтор.
    acquired = r.set(key, json.dumps({"state": "processing", "fp": request_fp}),
                     nx=True, ex=IDEMPOTENCY_TTL)
    if not acquired:
        for _ in range(20):  # чекаємо до ~2 с, якщо перший запит ще виконується
            stored = json.loads(r.get(key) or "null")
            if stored is None:
                break
            if stored["fp"] != request_fp:
                raise HTTPException(status_code=422,
                                    detail="Idempotency-Key reused with a different body")
            if stored["state"] == "done":
                return JSONResponse(status_code=stored["status"], content=stored["body"],
                                    headers={"Idempotent-Replayed": "true"})
            time.sleep(0.1)
        raise HTTPException(status_code=409, detail="Request with this key is in progress")

    try:
        result = _create_schedule(body, db)
    except Exception:
        r.delete(key)  # не зберігаємо невдалу спробу — клієнт може повторити
        raise
    r.set(key, json.dumps({"state": "done", "fp": request_fp, "status": 201, "body": result}),
          ex=IDEMPOTENCY_TTL)
    return JSONResponse(status_code=201, content=result,
                        headers={"Idempotent-Replayed": "false"})
