import os

from fastapi import Form, HTTPException, Request
from fastapi.templating import Jinja2Templates
from sqlalchemy.orm import Session

from app.models import User
from app.security import (
    SESSION_COOKIE, csrf_ok, get_csrf, get_session as get_session_id,
)

templates = Jinja2Templates(directory=os.path.join(os.path.dirname(__file__), "templates"))


def current_user(request: Request, db: Session):
    uid = get_session_id(request.cookies.get(SESSION_COOKIE))
    if uid is None:
        return None
    user = db.get(User, uid)
    if user is None or not user.is_active:
        return None
    return user


def render(request: Request, name: str, user=None, status_code: int = 200, **ctx):
    return templates.TemplateResponse(
        request, name,
        {"user": user, "csrf": get_csrf(request.cookies.get(SESSION_COOKIE)), **ctx},
        status_code=status_code,
    )


def verify_csrf(request: Request, csrf_token: str = Form("")):
    if not csrf_ok(request.cookies.get(SESSION_COOKIE), csrf_token):
        raise HTTPException(status_code=400, detail="CSRF token missing or invalid")
