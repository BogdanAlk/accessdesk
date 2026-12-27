import os

import psycopg
import redis
from fastapi import Depends, FastAPI, Form, Request
from fastapi.responses import JSONResponse, RedirectResponse
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.audit import write_audit
from app.db import get_session
from app.deps import current_user, render, verify_csrf
from app.models import User
from app.requests_router import router as requests_router
from app.security import (
    LOGIN_MAX_FAILURES, LOGIN_WINDOW,
    SESSION_COOKIE, SESSION_TTL, create_session, delete_session,
    get_session as get_session_id, login_locked, record_login_failure,
    reset_login_failures, verify_password,
)

app = FastAPI(title="AccessDesk")
app.include_router(requests_router)

# Cookie с сессией помечаем Secure, когда приложение работает за HTTPS-прокси.
COOKIE_SECURE = os.getenv("COOKIE_SECURE", "0") == "1"

DATABASE_URL = os.getenv("DATABASE_URL", "postgresql://accessdesk:accessdesk@db:5432/accessdesk")
REDIS_URL = os.getenv("REDIS_URL", "redis://cache:6379/0")


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/readyz")
def readyz():
    checks = {}
    try:
        with psycopg.connect(DATABASE_URL, connect_timeout=2) as conn:
            conn.execute("SELECT 1")
        checks["postgres"] = "ok"
    except Exception as exc:
        checks["postgres"] = f"error: {exc.__class__.__name__}"
    try:
        redis.Redis.from_url(REDIS_URL, socket_timeout=2).ping()
        checks["redis"] = "ok"
    except Exception as exc:
        checks["redis"] = f"error: {exc.__class__.__name__}"
    ready = all(v == "ok" for v in checks.values())
    return JSONResponse(status_code=200 if ready else 503,
                        content={"status": "ready" if ready else "not_ready", "checks": checks})


@app.get("/")
def index(request: Request, db: Session = Depends(get_session)):
    user = current_user(request, db)
    if user is None:
        return RedirectResponse("/login", status_code=303)
    return render(request, "index.html", user=user)


@app.get("/login")
def login_form(request: Request, db: Session = Depends(get_session)):
    if current_user(request, db) is not None:
        return RedirectResponse("/", status_code=303)
    return render(request, "login.html", error=None)


@app.post("/login")
def login_submit(request: Request, username: str = Form(...), password: str = Form(...),
                 db: Session = Depends(get_session)):
    attempted = username.strip().lower()[:64]

    if login_locked(attempted):
        write_audit(db, "login_rate_limited", actor_username=attempted, request=request)
        db.commit()
        return render(request, "login.html",
                      error="Слишком много попыток входа. Попробуйте позже.",
                      status_code=429)

    user = db.scalar(select(User).where(User.username == attempted))
    if user is None or not user.is_active or not verify_password(password, user.password_hash):
        locked_now = record_login_failure(attempted)
        write_audit(db, "login_failed", actor_username=attempted, request=request,
                    details={"reason": "bad_credentials"})
        if locked_now:
            write_audit(db, "login_locked", actor_username=attempted, request=request,
                        details={"max_failures": LOGIN_MAX_FAILURES,
                                 "window_seconds": LOGIN_WINDOW})
        db.commit()
        return render(request, "login.html", error="Неверный логин или пароль", status_code=401)

    reset_login_failures(attempted)
    sid = create_session(user.id)
    write_audit(db, "login_success", actor=user, request=request)
    db.commit()
    response = RedirectResponse("/", status_code=303)
    response.set_cookie(SESSION_COOKIE, sid, max_age=SESSION_TTL,
                        httponly=True, samesite="lax", secure=COOKIE_SECURE, path="/")
    return response


@app.post("/logout")
def logout(request: Request, _csrf: None = Depends(verify_csrf),
           db: Session = Depends(get_session)):
    sid = request.cookies.get(SESSION_COOKIE)
    user_id = get_session_id(sid)
    user = db.get(User, user_id) if user_id is not None else None
    delete_session(sid)
    if user is not None:
        write_audit(db, "logout", actor=user, request=request)
        db.commit()
    response = RedirectResponse("/login", status_code=303)
    response.delete_cookie(SESSION_COOKIE, path="/")
    return response
