from sqlalchemy import select

from app.db import SessionLocal
from app.models import AuditLog


def test_login_wrong_password_creates_audit(client, users):
    r = client.post("/login", data={"username": "employee", "password": "wrong"})
    assert r.status_code == 401
    with SessionLocal() as db:
        actions = db.scalars(select(AuditLog.action)).all()
    assert "login_failed" in actions


def test_login_success_sets_cookie(client, users):
    r = client.post("/login", data={"username": "employee", "password": "emp-pass"},
                    follow_redirects=False)
    assert r.status_code == 303
    assert "accessdesk_session" in client.cookies
    page = client.get("/")
    assert page.status_code == 200
    assert "employee" in page.text


def test_requests_page_requires_login(client, users):
    r = client.get("/requests", follow_redirects=False)
    assert r.status_code == 303
    assert r.headers["location"] == "/login"


def test_login_locked_after_five_failures(client, users):
    for _ in range(5):
        r = client.post("/login", data={"username": "employee", "password": "wrong"})
        assert r.status_code == 401
    # даже правильный пароль не пускает, пока действует блокировка
    r = client.post("/login", data={"username": "employee", "password": "emp-pass"})
    assert r.status_code == 429
    with SessionLocal() as db:
        actions = db.scalars(select(AuditLog.action)).all()
    assert "login_locked" in actions
    assert "login_success" not in actions


def test_successful_login_resets_failures(client, users):
    for _ in range(4):
        assert client.post(
            "/login", data={"username": "employee", "password": "wrong"}
        ).status_code == 401
    r = client.post("/login", data={"username": "employee", "password": "emp-pass"},
                    follow_redirects=False)
    assert r.status_code == 303
    client.cookies.clear()
    # после успешного входа счётчик обнулён: ещё 4 ошибки не приводят к блокировке
    for _ in range(4):
        assert client.post(
            "/login", data={"username": "employee", "password": "wrong"}
        ).status_code == 401
    r = client.post("/login", data={"username": "employee", "password": "emp-pass"},
                    follow_redirects=False)
    assert r.status_code == 303
