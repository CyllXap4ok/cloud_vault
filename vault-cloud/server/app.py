import base64
import binascii
import hashlib
import hmac
import json
import os
import re
import secrets
import smtplib
import ssl
from contextlib import asynccontextmanager
from email.message import EmailMessage
from pathlib import Path
from typing import Annotated
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request as HttpRequest, urlopen
from uuid import UUID

import psycopg
from argon2 import PasswordHasher
from argon2.exceptions import VerificationError, VerifyMismatchError
from fastapi import Depends, FastAPI, Header, HTTPException, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb
from pydantic import BaseModel, Field
from starlette.concurrency import run_in_threadpool

# Сервер хранит только шифротекст. Ключ хранилища (root) никогда не покидает
# клиент: пароль пользователя и ключ восстановления обрабатываются на устройстве,
# поэтому восстановить доступ к данным без них невозможно — даже владельцем сервера.

BLOCK = 1024 * 1024
MAX_FILE = 32 * BLOCK
QUOTA = 512 * BLOCK
MAX_OBJECTS = 2000
OVERHEAD = 40  # 24 байта nonce + 16 байт тега

LOGIN_PATTERN = r"^[a-z0-9_]{3,32}$"
EMAIL_PATTERN = r"^[^@\s]{1,64}@[^@\s]{1,190}\.[A-Za-z]{2,24}$"
CODE_PATTERN = r"^\d{6}$"

ACCESS_TTL = "60 minutes"
REFRESH_TTL = "90 days"
CODE_TTL = "20 minutes"
CODE_COOLDOWN = "45 seconds"
MAX_CODE_ATTEMPTS = 6

SCHEMA_FILE = Path(__file__).with_name("schema.sql")


@asynccontextmanager
async def lifespan(_app: FastAPI):
    """Обновляет схему БД до актуальной при каждом старте (скрипт идемпотентный)."""
    with db() as c:
        c.execute(SCHEMA_FILE.read_text(encoding="utf-8"))
    yield


app = FastAPI(
    docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan
)
hasher = PasswordHasher(time_cost=3, memory_cost=65536, parallelism=1)
dummy_hash = hasher.hash(secrets.token_urlsafe(32))

ALLOW_SIGNUP = os.getenv("ALLOW_SIGNUP") == "1"
ECHO_CODES = os.getenv("AUTH_ECHO_CODES") == "1"

SMTP_HOST = os.getenv("SMTP_HOST", "").strip()
SMTP_PORT = int(os.getenv("SMTP_PORT", "587") or 587)
SMTP_USER = os.getenv("SMTP_USER", "").strip()
SMTP_PASSWORD = os.getenv("SMTP_PASSWORD", "")
SMTP_FROM = os.getenv("SMTP_FROM", "").strip() or SMTP_USER
SMTP_TLS = os.getenv("SMTP_TLS", "1") == "1"
PUBLIC_URL = os.getenv("PUBLIC_URL", "").rstrip("/")

PROVIDERS = {
    "google": {
        "title": "Google",
        "authorize": "https://accounts.google.com/o/oauth2/v2/auth",
        "token": "https://oauth2.googleapis.com/token",
        "profile": "https://openidconnect.googleapis.com/v1/userinfo",
        "scope": "openid email profile",
        "id_env": "GOOGLE_CLIENT_ID",
        "secret_env": "GOOGLE_CLIENT_SECRET",
    },
    "yandex": {
        "title": "Яндекс",
        "authorize": "https://oauth.yandex.ru/authorize",
        "token": "https://oauth.yandex.ru/token",
        "profile": "https://login.yandex.ru/info?format=json",
        "scope": "login:email login:info",
        "id_env": "YANDEX_CLIENT_ID",
        "secret_env": "YANDEX_CLIENT_SECRET",
    },
}


def provider_settings(name: str):
    cfg = PROVIDERS.get(name)
    if not cfg:
        return None
    client_id = os.getenv(cfg["id_env"], "").strip()
    client_secret = os.getenv(cfg["secret_env"], "").strip()
    if not client_id or not client_secret:
        return None
    return {**cfg, "client_id": client_id, "client_secret": client_secret}


def db():
    return psycopg.connect(
        host="db", dbname="vault", user="vault",
        password=os.environ["POSTGRES_PASSWORD"],
        connect_timeout=5, row_factory=dict_row,
    )


@app.exception_handler(RequestValidationError)
async def bad_request(_request, _exc):
    # Не возвращаем клиенту входные значения полей, включая пароль.
    return JSONResponse({"detail": "invalid request"}, status_code=422)


class Credentials(BaseModel):
    login: str = Field(min_length=3, max_length=254)
    password: str = Field(min_length=1, max_length=128)


class Envelope(BaseModel):
    salt: str = Field(min_length=20, max_length=32)
    p: str = Field(min_length=64, max_length=128)  # root под паролем
    r: str = Field(min_length=64, max_length=128)  # root под ключом восстановления
    v: str = Field(min_length=40, max_length=64)  # доказательство знания root


class Signup(BaseModel):
    login: str = Field(pattern=LOGIN_PATTERN)
    email: str = Field(max_length=254)
    password: str = Field(min_length=12, max_length=128)
    box: Envelope


class EnvelopeUpdate(BaseModel):
    password: str = Field(min_length=12, max_length=128)
    box: Envelope


class RefreshIn(BaseModel):
    refresh: str = Field(min_length=32, max_length=128)


class EmailIn(BaseModel):
    email: str = Field(max_length=254)


class CodeIn(BaseModel):
    email: str = Field(max_length=254)
    code: str = Field(pattern=CODE_PATTERN)


class RecoverIn(BaseModel):
    login: str = Field(min_length=3, max_length=254)
    proof: str = Field(min_length=40, max_length=64)


class PollIn(BaseModel):
    poll: str = Field(min_length=32, max_length=128)


class Spec(BaseModel):
    size: int = Field(ge=0, le=MAX_FILE)
    n: int = Field(ge=0, le=32)
    meta: str = Field(max_length=4096)
    thumb: str = Field(default="", max_length=175000)


def decoded(s: str) -> bytes:
    try:
        raw = base64.b64decode(s, validate=True)
        if base64.b64encode(raw).decode("ascii") != s:
            raise ValueError()
        return raw
    except (binascii.Error, ValueError):
        raise HTTPException(422, "invalid base64")


def digest(token: str) -> bytes:
    return hashlib.sha256(token.encode("utf-8")).digest()


def digest_bytes(raw: bytes) -> bytes:
    return hashlib.sha256(raw).digest()


def normalize_email(value: str) -> str:
    email = value.strip().lower()
    if not re.match(EMAIL_PATTERN, email):
        raise HTTPException(422, "invalid email")
    return email


def envelope_of(value) -> dict:
    return dict(value) if isinstance(value, dict) else {}


# --- Почта (только подтверждение адреса, ключей не касается) ---------------

def send_mail(to: str, subject: str, text: str) -> bool:
    if not SMTP_HOST:
        print(f"[mail:dev] to={to} subject={subject}\n{text}", flush=True)
        return False
    message = EmailMessage()
    message["From"] = SMTP_FROM
    message["To"] = to
    message["Subject"] = subject
    message.set_content(text)
    context = ssl.create_default_context()
    try:
        if SMTP_PORT == 465:
            with smtplib.SMTP_SSL(SMTP_HOST, SMTP_PORT, timeout=20, context=context) as client:
                if SMTP_USER:
                    client.login(SMTP_USER, SMTP_PASSWORD)
                client.send_message(message)
        else:
            with smtplib.SMTP(SMTP_HOST, SMTP_PORT, timeout=20) as client:
                client.ehlo()
                if SMTP_TLS:
                    client.starttls(context=context)
                    client.ehlo()
                if SMTP_USER:
                    client.login(SMTP_USER, SMTP_PASSWORD)
                client.send_message(message)
        return True
    except (smtplib.SMTPException, OSError) as error:
        print(f"[mail] не удалось отправить письмо: {error!r}", flush=True)
        return False


VERIFY_TEXT = (
    "Код подтверждения почты для Сейф Облако: {code}\n"
    "Код действует 20 минут. Если вы не регистрировались, просто "
    "проигнорируйте письмо."
)


def issue_code(c, login: str) -> str:
    recent = c.execute("""
        SELECT 1 FROM email_codes
        WHERE login=%s AND created_at > now() - interval '""" + CODE_COOLDOWN + """'
    """, (login,)).fetchone()
    if recent:
        raise HTTPException(429, "try later")
    code = f"{secrets.randbelow(10 ** 6):06d}"
    code_hash = digest_bytes(f"verify|{login}|{code}".encode())
    c.execute("""
        INSERT INTO email_codes(login, purpose, code_hash, attempts, created_at, expires_at)
        VALUES (%s, 'verify', %s, 0, now(), now() + interval '""" + CODE_TTL + """')
        ON CONFLICT (login, purpose) DO UPDATE SET
            code_hash = EXCLUDED.code_hash,
            attempts = 0,
            created_at = now(),
            expires_at = EXCLUDED.expires_at
    """, (login, code_hash))
    return code


def mail_code(c, login: str, email: str | None) -> tuple[bool, str | None]:
    code = issue_code(c, login)
    sent = False
    if email:
        sent = send_mail(
            email, "Сейф Облако: подтверждение адреса", VERIFY_TEXT.format(code=code)
        )
    return sent, (code if ECHO_CODES else None)


def check_code(c, login: str, code: str) -> None:
    row = c.execute("""
        SELECT code_hash, attempts FROM email_codes
        WHERE login=%s AND purpose='verify' AND expires_at > now()
    """, (login,)).fetchone()
    if row is None:
        raise HTTPException(400, "code expired")
    given = digest_bytes(f"verify|{login}|{code}".encode())
    if not hmac.compare_digest(given, row["code_hash"]):
        c.execute("""
            UPDATE email_codes SET attempts = attempts + 1
            WHERE login=%s AND purpose='verify'
        """, (login,))
        if row["attempts"] + 1 >= MAX_CODE_ATTEMPTS:
            c.execute("DELETE FROM email_codes WHERE login=%s", (login,))
        raise HTTPException(400, "invalid code")
    c.execute("DELETE FROM email_codes WHERE login=%s", (login,))


# --- Сессии ---------------------------------------------------------------

def rate(request: Request, key: str):
    ip = request.headers.get("x-client-ip", "unknown")[:128]
    exceeded = False
    with db() as c:
        for bucket, limit in ((f"ip:{ip}", 30), (f"bucket:{key}", 8)):
            row = c.execute("""
                INSERT INTO auth_attempts VALUES
                    (%s, date_trunc('minute', now()), 1)
                ON CONFLICT (bucket, minute)
                DO UPDATE SET hits = auth_attempts.hits + 1
                RETURNING hits
            """, (bucket,)).fetchone()
            exceeded |= row["hits"] > limit
    if exceeded:
        raise HTTPException(429, "try later")


def new_session(c, login: str) -> dict:
    token = secrets.token_urlsafe(32)
    refresh = secrets.token_urlsafe(48)
    c.execute("""
        INSERT INTO sessions(token_hash, refresh_hash, login, expires_at, refresh_expires_at)
        VALUES (%s, %s, %s, now() + interval '""" + ACCESS_TTL + """',
                now() + interval '""" + REFRESH_TTL + """')
    """, (digest(token), digest(refresh), login))
    return {"token": token, "refresh": refresh}


def session_payload(c, login: str, *, with_recovery: bool = False) -> dict:
    row = c.execute(
        "SELECT envelope, email, email_verified FROM accounts WHERE login=%s",
        (login,),
    ).fetchone()
    envelope = envelope_of(row["envelope"])
    p = envelope.get("p")
    box = {"salt": envelope.get("salt"), "p": p}
    if with_recovery:
        box["r"] = envelope.get("r")
    return {
        **new_session(c, login),
        "login": login,
        "box": box,
        "has_password": bool(p),
        "email": row["email"],
        "verified": row["email_verified"],
    }


def auth(authorization: str = Header("")):
    scheme, _, token = authorization.partition(" ")
    if scheme.lower() != "bearer" or not 32 <= len(token) <= 128:
        raise HTTPException(401, "sign in required")
    key = digest(token)
    with db() as c:
        row = c.execute("""
            SELECT login FROM sessions
            WHERE token_hash=%s AND expires_at > now()
        """, (key,)).fetchone()
    if row is None:
        raise HTTPException(401, "sign in required")
    return row["login"], key


Owner = Annotated[tuple[str, bytes], Depends(auth)]


# --- Вход и регистрация ---------------------------------------------------

@app.get("/health")
def health():
    with db() as c:
        c.execute("SELECT 1").fetchone()
    return {"ok": True}


@app.get("/v1/auth/providers")
def providers():
    enabled = [name for name in PROVIDERS if provider_settings(name)]
    return {
        "providers": enabled,
        "signup": ALLOW_SIGNUP,
        "echo_codes": ECHO_CODES,
        "mail": bool(SMTP_HOST),
        "zero_knowledge": True,
    }


@app.post("/v1/auth/signup")
def signup(data: Signup, request: Request):
    if not ALLOW_SIGNUP:
        raise HTTPException(403, "registration closed")
    email = normalize_email(data.email)
    rate(request, f"signup:{data.login}")
    salt = decoded(data.box.salt)
    p = decoded(data.box.p)
    r = decoded(data.box.r)
    v = decoded(data.box.v)
    if [len(salt), len(p), len(r), len(v)] != [16, 72, 72, 32]:
        raise HTTPException(422, "invalid envelope")
    envelope = {
        "salt": data.box.salt,
        "p": data.box.p,
        "r": data.box.r,
        # Хранится двойной хеш доказательства: он не даёт ни войти, ни расшифровать.
        "v": base64.b64encode(digest_bytes(v)).decode("ascii"),
    }
    password_hash = hasher.hash(data.password)
    with db() as c:
        row = c.execute("""
            INSERT INTO accounts(login, email, email_verified, password_hash, envelope)
            VALUES (%s, %s, false, %s, %s)
            ON CONFLICT DO NOTHING
            RETURNING login
        """, (data.login, email, password_hash, Jsonb(envelope))).fetchone()
        if not row:
            raise HTTPException(409, "login unavailable")
        payload = session_payload(c, data.login)
        sent, code = mail_code(c, data.login, email)
    return {**payload, "mail_sent": sent, "dev_code": code}


@app.post("/v1/auth/login")
def login(data: Credentials, request: Request):
    account = data.login.strip().lower()
    rate(request, f"login:{account}")
    with db() as c:
        row = c.execute("""
            SELECT * FROM accounts
            WHERE login=%s OR lower(email)=%s
        """, (account, account)).fetchone()
    try:
        ok = hasher.verify(
            (row["password_hash"] if row and row["password_hash"] else dummy_hash),
            data.password,
        )
    except (VerifyMismatchError, VerificationError):
        ok = False
    if not ok or row is None or not row["password_hash"]:
        raise HTTPException(401, "invalid credentials")
    with db() as c:
        return session_payload(c, row["login"])


@app.post("/v1/auth/recover")
def recover(data: RecoverIn, request: Request):
    """Вход по ключу восстановления.

    Клиент присылает доказательство знания root-ключа (он выводится только из
    ключа восстановления). Сервер сравнивает двойной хеш и выдаёт сессию: после
    этого клиент задаёт новый пароль и новый ключ восстановления. Сервер при
    этом по-прежнему не знает ни root, ни пароль.
    """
    account = data.login.strip().lower()
    rate(request, f"recover:{account}")
    with db() as c:
        row = c.execute("""
            SELECT login, envelope FROM accounts
            WHERE login=%s OR lower(email)=%s
        """, (account, account)).fetchone()
        expected = envelope_of(row["envelope"]).get("v") if row else None
        given = digest_bytes(decoded(data.proof))
        if row is None or not expected:
            raise HTTPException(401, "invalid recovery key")
        try:
            stored = base64.b64decode(expected, validate=True)
        except (binascii.Error, ValueError):
            raise HTTPException(401, "invalid recovery key")
        if not hmac.compare_digest(stored, given):
            raise HTTPException(401, "invalid recovery key")
        # Восстановление завершает все прежние сессии этого аккаунта.
        c.execute("DELETE FROM sessions WHERE login=%s", (row["login"],))
        return session_payload(c, row["login"], with_recovery=True)


@app.post("/v1/auth/refresh")
def refresh_session(data: RefreshIn, request: Request):
    key = digest(data.refresh)
    rate(request, f"refresh:{key.hex()[:16]}")
    with db() as c:
        row = c.execute("""
            SELECT login FROM sessions
            WHERE refresh_hash=%s AND refresh_expires_at > now()
            FOR UPDATE
        """, (key,)).fetchone()
        if row is None:
            raise HTTPException(401, "sign in required")
        c.execute("DELETE FROM sessions WHERE refresh_hash=%s", (key,))
        return session_payload(c, row["login"])


@app.get("/v1/auth/me")
def me(user: Owner):
    with db() as c:
        row = c.execute(
            "SELECT login, email, email_verified FROM accounts WHERE login=%s",
            (user[0],),
        ).fetchone()
    if row is None:
        raise HTTPException(401, "sign in required")
    return {
        "login": row["login"],
        "email": row["email"],
        "verified": row["email_verified"],
    }


@app.delete("/v1/session", status_code=204)
def logout(user: Owner):
    with db() as c:
        c.execute("DELETE FROM sessions WHERE token_hash=%s", (user[1],))
    return Response(status_code=204)


@app.post("/v1/auth/verify")
def verify_request(data: EmailIn, request: Request):
    email = normalize_email(data.email)
    rate(request, f"verify:{email}")
    with db() as c:
        row = c.execute(
            "SELECT login, email_verified FROM accounts WHERE lower(email)=%s",
            (email,),
        ).fetchone()
        if row is None:
            return {"sent": True, "dev_code": None}
        if row["email_verified"]:
            return {"sent": False, "verified": True, "dev_code": None}
        try:
            sent, code = mail_code(c, row["login"], email)
        except HTTPException:
            return {"sent": True, "dev_code": None}
    return {"sent": sent, "dev_code": code}


@app.post("/v1/auth/verify/confirm")
def verify_confirm(data: CodeIn, request: Request):
    email = normalize_email(data.email)
    rate(request, f"verifyok:{email}")
    with db() as c:
        row = c.execute(
            "SELECT login FROM accounts WHERE lower(email)=%s", (email,)
        ).fetchone()
        if row is None:
            raise HTTPException(400, "invalid code")
        check_code(c, row["login"], data.code)
        c.execute(
            "UPDATE accounts SET email_verified=true WHERE login=%s", (row["login"],)
        )
    return {"verified": True}


@app.put("/v1/account/envelope", status_code=204)
def set_envelope(data: EnvelopeUpdate, user: Owner):
    """Новый конверт ключа: смена пароля, восстановление, первичная настройка.

    Сервер только сохраняет присланное: он не может ни распечатать, ни проверить
    содержимое конверта.
    """
    salt = decoded(data.box.salt)
    p = decoded(data.box.p)
    r = decoded(data.box.r)
    v = decoded(data.box.v)
    if [len(salt), len(p), len(r), len(v)] != [16, 72, 72, 32]:
        raise HTTPException(422, "invalid envelope")
    envelope = {
        "salt": data.box.salt,
        "p": data.box.p,
        "r": data.box.r,
        "v": base64.b64encode(digest_bytes(v)).decode("ascii"),
    }
    with db() as c:
        c.execute("""
            UPDATE accounts SET envelope=%s, password_hash=%s WHERE login=%s
        """, (Jsonb(envelope), hasher.hash(data.password), user[0]))
        # Смена пароля закрывает остальные сессии этого аккаунта.
        c.execute("""
            DELETE FROM sessions WHERE login=%s AND token_hash<>%s
        """, (user[0], user[1]))
    return Response(status_code=204)


# --- Вход через Google и Яндекс -------------------------------------------

def http_json(url: str, *, form: dict | None = None, headers: dict | None = None):
    data = urlencode(form).encode("ascii") if form else None
    request = HttpRequest(url, data=data, headers=headers or {})
    if form:
        request.add_header("Content-Type", "application/x-www-form-urlencoded")
    try:
        with urlopen(request, timeout=15) as response:
            return json.loads(response.read().decode("utf-8"))
    except (HTTPError, URLError, ValueError, TimeoutError) as error:
        print(f"[oauth] запрос к провайдеру не удался: {error!r}", flush=True)
        raise HTTPException(502, "provider error")


def profile_of(provider: str, cfg: dict, code: str) -> tuple[str, str | None]:
    redirect = f"{PUBLIC_URL}/v1/oauth/{provider}/callback"
    if provider == "google":
        tokens = http_json(cfg["token"], form={
            "code": code,
            "client_id": cfg["client_id"],
            "client_secret": cfg["client_secret"],
            "redirect_uri": redirect,
            "grant_type": "authorization_code",
        })
        access = tokens.get("access_token")
        if not access:
            raise HTTPException(502, "provider error")
        info = http_json(cfg["profile"], headers={"Authorization": f"Bearer {access}"})
        subject, email = info.get("sub"), info.get("email")
    else:
        basic = base64.b64encode(
            f"{cfg['client_id']}:{cfg['client_secret']}".encode()
        ).decode()
        tokens = http_json(cfg["token"], form={
            "grant_type": "authorization_code",
            "code": code,
        }, headers={"Authorization": f"Basic {basic}"})
        access = tokens.get("access_token")
        if not access:
            raise HTTPException(502, "provider error")
        info = http_json(cfg["profile"], headers={"Authorization": f"Bearer {access}"})
        subject, email = info.get("id"), info.get("default_email")
    if not subject:
        raise HTTPException(502, "provider error")
    email = email.strip().lower() if isinstance(email, str) else None
    return str(subject), email


def login_for(c, provider: str, subject: str, email: str | None) -> str:
    row = c.execute("""
        SELECT login FROM oauth_identities WHERE provider=%s AND subject=%s
    """, (provider, subject)).fetchone()
    if row:
        return row["login"]
    login_name = None
    if email:
        row = c.execute(
            "SELECT login FROM accounts WHERE lower(email)=%s", (email,)
        ).fetchone()
        if row:
            login_name = row["login"]
            c.execute(
                "UPDATE accounts SET email_verified=true WHERE login=%s",
                (login_name,),
            )
    if login_name is None:
        base = re.sub(r"[^a-z0-9_]", "", (email or provider).split("@")[0].lower())
        base = base[:32] or "user"
        if len(base) < 3:
            base = (base + "user")[:32]
        login_name, attempt = base, 0
        while c.execute(
            "SELECT 1 FROM accounts WHERE login=%s", (login_name,)
        ).fetchone():
            attempt += 1
            suffix = f"_{attempt}"
            login_name = base[: 32 - len(suffix)] + suffix
        # Конверт ключа создаст клиент: ключ выводится из пароля на устройстве.
        c.execute("""
            INSERT INTO accounts(login, email, email_verified, envelope)
            VALUES (%s, %s, %s, %s)
        """, (login_name, email, bool(email), Jsonb({})))
    c.execute("""
        INSERT INTO oauth_identities(provider, subject, login)
        VALUES (%s, %s, %s) ON CONFLICT DO NOTHING
    """, (provider, subject, login_name))
    return login_name


PAGE = """<!doctype html>
<html lang="ru"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Сейф Облако</title>
<style>
  body{{margin:0;min-height:100vh;display:flex;align-items:center;
       justify-content:center;background:#f4f6f5;color:#10211f;
       font:16px/1.5 system-ui,-apple-system,Segoe UI,Roboto,sans-serif}}
  main{{max-width:420px;padding:32px;text-align:center}}
  h1{{font-size:22px;margin:16px 0 8px}}
  p{{color:#4a5c59;margin:0}}
  .mark{{font-size:44px;line-height:1}}
</style></head>
<body><main><div class="mark">{mark}</div><h1>{title}</h1><p>{text}</p></main></body></html>"""


def page(title: str, text: str, mark: str = "✅") -> HTMLResponse:
    return HTMLResponse(PAGE.format(mark=mark, title=title, text=text))


@app.post("/v1/oauth/{provider}/start")
def oauth_start(provider: str, request: Request):
    cfg = provider_settings(provider)
    if cfg is None:
        raise HTTPException(503, "provider disabled")
    if not PUBLIC_URL:
        raise HTTPException(503, "PUBLIC_URL is not set")
    rate(request, f"oauth:{provider}")
    state = secrets.token_urlsafe(24)
    poll = secrets.token_urlsafe(32)
    with db() as c:
        c.execute("DELETE FROM oauth_states WHERE expires_at < now()")
        c.execute("""
            INSERT INTO oauth_states(poll_hash, state, provider, expires_at)
            VALUES (%s, %s, %s, now() + interval '10 minutes')
        """, (digest(poll), state, provider))
    url = cfg["authorize"] + "?" + urlencode({
        "client_id": cfg["client_id"],
        "redirect_uri": f"{PUBLIC_URL}/v1/oauth/{provider}/callback",
        "response_type": "code",
        "scope": cfg["scope"],
        "state": state,
        "access_type": "offline",
        "prompt": "select_account",
    })
    return {"url": url, "poll": poll, "title": cfg["title"]}


@app.get("/v1/oauth/{provider}/callback")
def oauth_callback(provider: str, code: str = "", state: str = "", error: str = ""):
    cfg = provider_settings(provider)
    if cfg is None:
        return page("Провайдер отключён", "Вход через этого провайдера не настроен.", "⚠️")
    with db() as c:
        row = c.execute("""
            SELECT * FROM oauth_states
            WHERE state=%s AND provider=%s AND expires_at > now()
        """, (state, provider)).fetchone()
    if row is None:
        return page("Ссылка устарела", "Начни вход заново из приложения.", "⚠️")
    if error or not code:
        return page("Вход отменён", "Разреши доступ, чтобы продолжить.", "⚠️")
    subject, email = profile_of(provider, cfg, code)
    with db() as c:
        login_name = login_for(c, provider, subject, email)
        delivery = session_payload(c, login_name)
        c.execute("""
            UPDATE oauth_states SET delivery=%s WHERE state=%s
        """, (Jsonb(delivery), state))
    return page(
        "Готово",
        "Можно закрыть эту вкладку и вернуться в приложение Сейф Облако.",
    )


@app.post("/v1/oauth/poll")
def oauth_poll(data: PollIn):
    key = digest(data.poll)
    with db() as c:
        row = c.execute("""
            SELECT delivery FROM oauth_states
            WHERE poll_hash=%s AND expires_at > now()
        """, (key,)).fetchone()
        if row is None:
            raise HTTPException(404, "sign in expired")
        if not row["delivery"]:
            return {"status": "pending"}
        c.execute("DELETE FROM oauth_states WHERE poll_hash=%s", (key,))
        delivery = dict(row["delivery"])
    return {**delivery, "status": "ok"}


# --- Файлы и папки --------------------------------------------------------

def object_row(c, owner, fid, *, lock=False, public=False):
    sql = "SELECT * FROM objects WHERE owner=%s AND id=%s"
    if public:
        sql += " AND ready"
    if lock:
        sql += " FOR UPDATE"
    row = c.execute(sql, (owner, fid)).fetchone()
    if row is None:
        raise HTTPException(404, "not found")
    return row


@app.put("/v1/files/{fid}")
def start(fid: UUID, spec: Spec, user: Owner):
    owner = user[0]
    m, t = decoded(spec.meta), decoded(spec.thumb)
    if (spec.n != (spec.size + BLOCK - 1) // BLOCK
            or not 40 < len(m) <= 3072
            or (t and not 40 < len(t) <= 128 * 1024)):
        raise HTTPException(422, "invalid manifest")
    value = spec.model_dump()
    charge = spec.size + spec.n * OVERHEAD + len(spec.meta) + len(spec.thumb) + 256
    with db() as c:
        # Сериализуем резервирование квоты внутри одного аккаунта.
        c.execute("SELECT login FROM accounts WHERE login=%s FOR UPDATE", (owner,))
        old = c.execute("""
            SELECT spec, next_block, ready FROM objects
            WHERE owner=%s AND id=%s FOR UPDATE
        """, (owner, fid)).fetchone()
        if old:
            if old["spec"] != value:
                raise HTTPException(409, "different manifest")
            return {"next": old["next_block"], "ready": old["ready"]}
        used = c.execute("""
            SELECT count(*) AS n, COALESCE(sum(reserved),0) AS used
            FROM objects WHERE owner=%s
        """, (owner,)).fetchone()
        if used["n"] >= MAX_OBJECTS or used["used"] + charge > QUOTA:
            raise HTTPException(413, "storage quota exceeded")
        c.execute("""
            INSERT INTO objects(owner,id,spec,reserved) VALUES (%s,%s,%s,%s)
        """, (owner, fid, Jsonb(value), charge))
        return {"next": 0, "ready": False}


def save_block(owner, fid, part, body):
    with db() as c:
        row = object_row(c, owner, fid, lock=True)
        spec = row["spec"]
        if not 0 <= part < spec["n"]:
            raise HTTPException(422, "invalid block index")
        expected = min(BLOCK, spec["size"] - part * BLOCK) + OVERHEAD
        if len(body) != expected:
            raise HTTPException(422, "invalid block length")
        if part < row["next_block"]:
            previous = c.execute("""
                SELECT ciphertext FROM blocks WHERE owner=%s AND id=%s AND part=%s
            """, (owner, fid, part)).fetchone()
            if previous and previous["ciphertext"] == body:
                return
            raise HTTPException(409, "different block")
        if row["ready"] or part != row["next_block"]:
            raise HTTPException(409, "unexpected block")
        c.execute("INSERT INTO blocks VALUES (%s,%s,%s,%s)", (owner, fid, part, body))
        c.execute("""
            UPDATE objects SET next_block=next_block+1,touched_at=now()
            WHERE owner=%s AND id=%s
        """, (owner, fid))


@app.put("/v1/files/{fid}/blocks/{part}", status_code=204)
async def put_block(fid: UUID, part: int, request: Request, user: Owner):
    body = bytearray()
    async for piece in request.stream():
        if len(body) + len(piece) > BLOCK + OVERHEAD:
            raise HTTPException(413, "block too large")
        body.extend(piece)
    await run_in_threadpool(save_block, user[0], fid, part, bytes(body))
    return Response(status_code=204)


@app.post("/v1/files/{fid}/finish")
def finish(fid: UUID, user: Owner):
    with db() as c:
        row = object_row(c, user[0], fid, lock=True)
        if row["next_block"] != row["spec"]["n"]:
            raise HTTPException(409, "upload incomplete")
        c.execute("""
            UPDATE objects SET ready=true,touched_at=now()
            WHERE owner=%s AND id=%s
        """, (user[0], fid))
    return {"ready": True}


@app.get("/v1/files")
def catalog(user: Owner):
    with db() as c:
        return c.execute("""
            SELECT id::text AS id, spec->>'meta' AS meta, touched_at
            FROM objects WHERE owner=%s AND ready ORDER BY touched_at DESC
        """, (user[0],)).fetchall()


@app.delete("/v1/files/{fid}", status_code=204)
def remove(fid: UUID, user: Owner):
    with db() as c:
        row = object_row(c, user[0], fid)
        c.execute("""
            DELETE FROM objects WHERE owner=%s AND id=%s
        """, (user[0], row["id"]))
    return Response(status_code=204)


@app.get("/v1/files/{fid}/thumb")
def thumb(fid: UUID, user: Owner):
    with db() as c:
        row = object_row(c, user[0], fid, public=True)
    return Response(decoded(row["spec"]["thumb"]), media_type="application/octet-stream")


@app.get("/v1/files/{fid}/blocks/{part}")
def get_block(fid: UUID, part: int, user: Owner):
    with db() as c:
        row = c.execute("""
            SELECT b.ciphertext
            FROM blocks b JOIN objects o USING (owner,id)
            WHERE b.owner=%s AND b.id=%s AND b.part=%s AND o.ready
        """, (user[0], fid, part)).fetchone()
    if not row:
        raise HTTPException(404, "not found")
    return Response(row["ciphertext"], media_type="application/octet-stream")
