from sqlalchemy import select

from app.db import SessionLocal
from app.models import AccessRequest, AuditLog


def _login(client, login, username="employee", password="emp-pass"):
    r = login(username, password)
    assert r.status_code == 303


def _create_request(client, users, csrf, justification="Нужен доступ для задачи"):
    return client.post(
        "/requests",
        data={"resource_id": users["resource_id"],
              "justification": justification,
              "csrf_token": csrf()},
        follow_redirects=False,
    )


def _new_request_id(client, users, login, csrf):
    _login(client, login)
    r = _create_request(client, users, csrf)
    assert r.status_code == 303
    req_id = int(r.headers["location"].rsplit("/", 1)[1])
    client.cookies.clear()
    return req_id


def test_employee_creates_request_with_audit(client, users, login, csrf):
    _login(client, login)
    r = _create_request(client, users, csrf)
    assert r.status_code == 303
    assert r.headers["location"].startswith("/requests/")
    with SessionLocal() as db:
        req = db.scalars(select(AccessRequest)).one()
        assert req.status == "pending"
        assert req.requester_id == users["employee_id"]
        assert "request_created" in db.scalars(select(AuditLog.action)).all()


def test_create_request_without_csrf_is_rejected(client, users, login):
    _login(client, login)
    r = client.post("/requests", data={"resource_id": users["resource_id"],
                                       "justification": "x"},
                    follow_redirects=False)
    assert r.status_code == 400
    with SessionLocal() as db:
        assert db.scalars(select(AccessRequest)).all() == []


def test_foreign_request_returns_404(client, users, login, csrf):
    req_id = _new_request_id(client, users, login, csrf)
    _login(client, login, "employee2", "emp-pass")
    assert client.get(f"/requests/{req_id}").status_code == 404


def test_employee_cannot_approve(client, users, login, csrf):
    req_id = _new_request_id(client, users, login, csrf)
    _login(client, login, "employee2", "emp-pass")
    r = client.post(f"/requests/{req_id}/approve",
                    data={"csrf_token": csrf()}, follow_redirects=False)
    assert r.status_code == 403
    with SessionLocal() as db:
        assert db.get(AccessRequest, req_id).status == "pending"


def test_approver_approves_with_audit(client, users, login, csrf):
    req_id = _new_request_id(client, users, login, csrf)
    _login(client, login, "approver", "appr-pass")
    r = client.post(f"/requests/{req_id}/approve",
                    data={"csrf_token": csrf()}, follow_redirects=False)
    assert r.status_code == 303
    with SessionLocal() as db:
        req = db.get(AccessRequest, req_id)
        assert req.status == "approved"
        assert req.approver_id == users["approver_id"]
        assert req.decided_at is not None
        assert "request_approved" in db.scalars(select(AuditLog.action)).all()


def test_double_decision_returns_409(client, users, login, csrf):
    req_id = _new_request_id(client, users, login, csrf)
    _login(client, login, "approver", "appr-pass")
    first = client.post(f"/requests/{req_id}/approve",
                        data={"csrf_token": csrf()}, follow_redirects=False)
    second = client.post(f"/requests/{req_id}/reject",
                         data={"csrf_token": csrf()}, follow_redirects=False)
    assert first.status_code == 303
    assert second.status_code == 409


def test_employee_cannot_see_approvals_and_audit(client, users, login):
    _login(client, login)
    assert client.get("/approvals").status_code == 403
    assert client.get("/audit").status_code == 403


def test_approver_sees_pending_queue(client, users, login, csrf):
    _new_request_id(client, users, login, csrf)
    _login(client, login, "approver", "appr-pass")
    page = client.get("/approvals")
    assert page.status_code == 200
    assert "server-1" in page.text
    assert "employee" in page.text
