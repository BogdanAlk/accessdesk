"""Начальные данные AccessDesk: пользователи и ресурсы."""
import os

import bcrypt
from sqlalchemy import select

from app.db import SessionLocal
from app.models import Resource, User

EMPLOYEE_PASSWORD = os.environ.get("SEED_EMPLOYEE_PASSWORD", "employee-dev-pass")
APPROVER_PASSWORD = os.environ.get("SEED_APPROVER_PASSWORD", "approver-dev-pass")


def _hash(password: str) -> str:
    return bcrypt.hashpw(password.encode(), bcrypt.gensalt()).decode()


def main() -> None:
    with SessionLocal() as db:
        users = [
            ("employee", "employee", "Сотрудник (учебный)", EMPLOYEE_PASSWORD),
            ("approver", "approver", "Согласующий (учебный)", APPROVER_PASSWORD),
        ]
        for username, role, display_name, password in users:
            if db.scalar(select(User).where(User.username == username)):
                print(f"user {username}: already exists")
                continue
            db.add(User(username=username, role=role, display_name=display_name,
                        password_hash=_hash(password)))
            print(f"user {username}: created")

        for name, description in [
            ("server-1", "Учебный сервер 1"),
            ("reporting-db", "БД отчётности"),
        ]:
            if db.scalar(select(Resource).where(Resource.name == name)):
                print(f"resource {name}: already exists")
                continue
            db.add(Resource(name=name, description=description))
            print(f"resource {name}: created")

        db.commit()


if __name__ == "__main__":
    main()
