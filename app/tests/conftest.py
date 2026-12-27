import os

os.environ["DATABASE_URL"] = "postgresql://accessdesk:accessdesk@db:5432/accessdesk_test"
os.environ["REDIS_URL"] = "redis://cache:6379/1"
os.environ["COOKIE_SECURE"] = "0"

import bcrypt
import psycopg
import pytest
from fastapi.testclient import TestClient
from sqlalchemy import text

_ADMIN_DSN = "postgresql://accessdesk:accessdesk@db:5432/postgres"
_TEST_DB = "accessdesk_test"

with psycopg.connect(_ADMIN_DSN, autocommit=True) as conn:
    exists = conn.execute(
        "SELECT 1 FROM pg_database WHERE datname = %s", (_TEST_DB,)
    ).fetchone()
    if not exists:
        conn.execute(f'CREATE DATABASE "{_TEST_DB}"')

from app.db import Base, SessionLocal, engine  # noqa: E402
from app.models import Resource, User  # noqa: E402
from app.main import app  # noqa: E402
from app.security import SESSION_COOKIE, _redis, get_csrf  # noqa: E402


@pytest.fixture(scope="session", autouse=True)
def _schema():
    Base.metadata.drop_all(bind=engine)
    Base.metadata.create_all(bind=engine)
    yield
    Base.metadata.drop_all(bind=engine)


@pytest.fixture(autouse=True)
def _clean_state():
    with engine.begin() as conn:
        conn.execute(text(
            "TRUNCATE audit_log, access_requests, resources, users RESTART IDENTITY CASCADE"
        ))
    _redis.flushdb()
    yield


def _hash(password: str) -> str:
    return bcrypt.hashpw(password.encode(), bcrypt.gensalt()).decode()


@pytest.fixture
def users():
    with SessionLocal() as db:
        emp = User(username="employee", password_hash=_hash("emp-pass"),
                   display_name="Employee", role="employee")
        emp2 = User(username="employee2", password_hash=_hash("emp-pass"),
                    display_name="Employee Two", role="employee")
        approver = User(username="approver", password_hash=_hash("appr-pass"),
                        display_name="Approver", role="approver")
        resource = Resource(name="server-1", description="Server")
        db.add_all([emp, emp2, approver, resource])
        db.commit()
        return {
            "employee_id": emp.id,
            "employee2_id": emp2.id,
            "approver_id": approver.id,
            "resource_id": resource.id,
        }


@pytest.fixture
def client():
    with TestClient(app) as c:
        yield c


@pytest.fixture
def login(client):
    def _login(username: str, password: str):
        return client.post(
            "/login",
            data={"username": username, "password": password},
            follow_redirects=False,
        )
    return _login


@pytest.fixture
def csrf(client):
    def _csrf() -> str:
        return get_csrf(client.cookies.get(SESSION_COOKIE)) or ""
    return _csrf
