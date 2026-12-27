from typing import Any, Optional

from sqlalchemy.orm import Session

from app.models import AuditLog, User


def write_audit(db: Session, action: str, *, actor: Optional[User] = None,
                actor_username: Optional[str] = None, request=None,
                object_type: Optional[str] = None, object_id: Optional[int] = None,
                details: Optional[dict[str, Any]] = None) -> None:
    ip = None
    if request is not None and request.client is not None:
        ip = request.client.host
    db.add(AuditLog(
        action=action,
        actor_id=actor.id if actor else None,
        actor_username=actor.username if actor else actor_username,
        object_type=object_type,
        object_id=object_id,
        ip=ip,
        details=details or {},
    ))
