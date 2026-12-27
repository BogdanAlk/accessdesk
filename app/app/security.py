import hmac
import os
import secrets

import bcrypt
import redis

REDIS_URL = os.getenv("REDIS_URL", "redis://cache:6379/0")
SESSION_TTL = 3600
SESSION_COOKIE = "accessdesk_session"

# Защита от перебора пароля
LOGIN_MAX_FAILURES = 5      # сколько неудачных попыток допускаем
LOGIN_WINDOW = 900          # окно подсчёта, секунд (15 минут)
LOGIN_LOCK_TTL = 900        # длительность блокировки, секунд (15 минут)

_redis = redis.Redis.from_url(REDIS_URL, decode_responses=True)


def verify_password(password: str, password_hash: str) -> bool:
    try:
        return bcrypt.checkpw(password.encode(), password_hash.encode())
    except ValueError:
        return False


def _fail_key(username: str) -> str:
    return f"login_fail:{username}"


def _lock_key(username: str) -> str:
    return f"login_lock:{username}"


def login_locked(username: str) -> bool:
    """Заблокирован ли вход для этого логина."""
    return bool(_redis.exists(_lock_key(username)))


def record_login_failure(username: str) -> bool:
    """Учесть неудачную попытку. True — порог достигнут, логин заблокирован."""
    key = _fail_key(username)
    count = _redis.incr(key)
    if count == 1:
        _redis.expire(key, LOGIN_WINDOW)
    elif _redis.ttl(key) < 0:
        _redis.expire(key, LOGIN_WINDOW)
    if count >= LOGIN_MAX_FAILURES:
        _redis.set(_lock_key(username), "1", ex=LOGIN_LOCK_TTL)
        _redis.delete(key)
        return True
    return False


def reset_login_failures(username: str) -> None:
    """Успешный вход обнуляет счётчик неудач."""
    _redis.delete(_fail_key(username))


def create_session(user_id: int) -> str:
    sid = secrets.token_urlsafe(32)
    csrf = secrets.token_urlsafe(32)
    _redis.hset(f"session:{sid}", mapping={"user_id": str(user_id), "csrf": csrf})
    _redis.expire(f"session:{sid}", SESSION_TTL)
    return sid


def get_session(sid: str):
    if not sid:
        return None
    data = _redis.hgetall(f"session:{sid}")
    if not data:
        return None
    _redis.expire(f"session:{sid}", SESSION_TTL)
    uid = data.get("user_id")
    return int(uid) if uid else None


def get_csrf(sid: str):
    if not sid:
        return None
    return _redis.hget(f"session:{sid}", "csrf")


def csrf_ok(sid: str, token: str) -> bool:
    expected = get_csrf(sid)
    if not expected or not token:
        return False
    return hmac.compare_digest(expected, token)


def delete_session(sid: str) -> None:
    if sid:
        _redis.delete(f"session:{sid}")
