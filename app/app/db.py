import os

from sqlalchemy import create_engine
from sqlalchemy.orm import DeclarativeBase, sessionmaker

DATABASE_URL = os.getenv(
    "DATABASE_URL", "postgresql://accessdesk:accessdesk@db:5432/accessdesk"
)

# psycopg.connect в main.py ждёт postgresql://, а SQLAlchemy — имя драйвера в URL.
SQLALCHEMY_URL = DATABASE_URL.replace("postgresql://", "postgresql+psycopg://", 1)

engine = create_engine(SQLALCHEMY_URL, pool_pre_ping=True)
SessionLocal = sessionmaker(bind=engine, autoflush=False, expire_on_commit=False)


class Base(DeclarativeBase):
    """Общий базовый класс для всех моделей (таблиц)."""


def get_session():
    """FastAPI-зависимость: сессия на один запрос."""
    with SessionLocal() as session:
        yield session
