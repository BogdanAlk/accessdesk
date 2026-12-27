from datetime import datetime, timezone

from fastapi import APIRouter, Depends, Form, HTTPException, Request
from fastapi.responses import RedirectResponse
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.audit import write_audit
from app.db import get_session
from app.deps import current_user, render, verify_csrf
from app.models import AccessRequest, AuditLog, Resource, User

router = APIRouter()

STATUS_LABELS = {"pending": "Ожидает", "approved": "Одобрена", "rejected": "Отклонена"}


def _get_request(db: Session, user: User, req_id: int) -> AccessRequest:
    req = db.get(AccessRequest, req_id)
    if req is None or (req.requester_id != user.id and user.role != "approver"):
        raise HTTPException(status_code=404)
    return req


@router.get("/requests")
def list_requests(request: Request, db: Session = Depends(get_session)):
    user = current_user(request, db)
    if user is None:
        return RedirectResponse("/login", status_code=303)
    rows = db.execute(
        select(AccessRequest, Resource.name)
        .join(Resource, Resource.id == AccessRequest.resource_id)
        .where(AccessRequest.requester_id == user.id)
        .order_by(AccessRequest.created_at.desc(), AccessRequest.id.desc())
    ).all()
    return render(request, "requests.html", user=user, rows=rows, status_labels=STATUS_LABELS)


@router.get("/requests/new")
def new_request_form(request: Request, db: Session = Depends(get_session)):
    user = current_user(request, db)
    if user is None:
        return RedirectResponse("/login", status_code=303)
    if user.role != "employee":
        raise HTTPException(status_code=403)
    resources = db.scalars(
        select(Resource).where(Resource.is_active.is_(True)).order_by(Resource.name)
    ).all()
    return render(request, "request_new.html", user=user, resources=resources,
                  error=None, justification="")


@router.post("/requests")
def create_request(request: Request, resource_id: int = Form(...),
                   justification: str = Form(""),
                   _csrf: None = Depends(verify_csrf),
                   db: Session = Depends(get_session)):
    user = current_user(request, db)
    if user is None:
        return RedirectResponse("/login", status_code=303)
    if user.role != "employee":
        raise HTTPException(status_code=403)
    resources = db.scalars(
        select(Resource).where(Resource.is_active.is_(True)).order_by(Resource.name)
    ).all()
    resource = db.get(Resource, resource_id)
    text = justification.strip()
    if resource is None or not resource.is_active or not text or len(text) > 2000:
        return render(request, "request_new.html", user=user, resources=resources,
                      error="Выберите ресурс и укажите обоснование (до 2000 символов).",
                      justification=justification[:2000], status_code=400)
    req = AccessRequest(requester_id=user.id, resource_id=resource.id,
                        justification=text, status="pending")
    db.add(req)
    db.flush()
    write_audit(db, "request_created", actor=user, request=request,
                object_type="access_request", object_id=req.id,
                details={"resource_id": resource.id, "requester_id": user.id})
    db.commit()
    return RedirectResponse(f"/requests/{req.id}", status_code=303)


@router.get("/requests/{req_id}")
def request_detail(req_id: int, request: Request, db: Session = Depends(get_session)):
    user = current_user(request, db)
    if user is None:
        return RedirectResponse("/login", status_code=303)
    req = _get_request(db, user, req_id)
    resource = db.get(Resource, req.resource_id)
    requester = db.get(User, req.requester_id)
    approver = db.get(User, req.approver_id) if req.approver_id else None
    return render(request, "request_detail.html", user=user, req=req, resource=resource,
                  requester=requester, approver=approver, status_labels=STATUS_LABELS)


def _decide(req_id: int, request: Request, new_status: str, db: Session):
    user = current_user(request, db)
    if user is None:
        return RedirectResponse("/login", status_code=303)
    if user.role != "approver":
        raise HTTPException(status_code=403)
    req = db.scalar(
        select(AccessRequest).where(AccessRequest.id == req_id).with_for_update()
    )
    if req is None:
        raise HTTPException(status_code=404)
    if req.status != "pending":
        raise HTTPException(status_code=409, detail="Заявка уже рассмотрена")
    req.status = new_status
    req.approver_id = user.id
    req.decided_at = datetime.now(timezone.utc)
    write_audit(db,
                "request_approved" if new_status == "approved" else "request_rejected",
                actor=user, request=request, object_type="access_request",
                object_id=req.id,
                details={"requester_id": req.requester_id, "resource_id": req.resource_id})
    db.commit()
    return RedirectResponse(f"/requests/{req_id}", status_code=303)


@router.post("/requests/{req_id}/approve")
def approve_request(req_id: int, request: Request,
                    _csrf: None = Depends(verify_csrf),
                    db: Session = Depends(get_session)):
    return _decide(req_id, request, "approved", db)


@router.post("/requests/{req_id}/reject")
def reject_request(req_id: int, request: Request,
                   _csrf: None = Depends(verify_csrf),
                   db: Session = Depends(get_session)):
    return _decide(req_id, request, "rejected", db)


@router.get("/approvals")
def approvals(request: Request, db: Session = Depends(get_session)):
    user = current_user(request, db)
    if user is None:
        return RedirectResponse("/login", status_code=303)
    if user.role != "approver":
        raise HTTPException(status_code=403)
    rows = db.execute(
        select(AccessRequest, Resource.name, User.username)
        .join(Resource, Resource.id == AccessRequest.resource_id)
        .join(User, User.id == AccessRequest.requester_id)
        .where(AccessRequest.status == "pending")
        .order_by(AccessRequest.created_at, AccessRequest.id)
    ).all()
    return render(request, "approvals.html", user=user, rows=rows)


@router.get("/audit")
def audit_page(request: Request, db: Session = Depends(get_session)):
    user = current_user(request, db)
    if user is None:
        return RedirectResponse("/login", status_code=303)
    if user.role != "approver":
        raise HTTPException(status_code=403)
    rows = db.scalars(select(AuditLog).order_by(AuditLog.id.desc()).limit(200)).all()
    return render(request, "audit.html", user=user, rows=rows)
