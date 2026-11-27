import base64
import binascii
import hashlib
import os
import secrets
from typing import Annotated
from uuid import UUID

import psycopg
from argon2 import PasswordHasher
from argon2.exceptions import VerifyMismatchError
from fastapi import Depends, FastAPI, Header, HTTPException, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb
from pydantic import BaseModel, Field
from starlette.concurrency import run_in_threadpool

BLOCK = 1024 * 1024
MAX_FILE = 32 * BLOCK
QUOTA = 512 * BLOCK
MAX_OBJECTS = 500
OVERHEAD = 40  # 24 байта nonce + 16 байт тега

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
hasher = PasswordHasher(time_cost=3, memory_cost=65536, parallelism=1)
dummy_hash = hasher.hash(secrets.token_urlsafe(32))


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
    login: str = Field(pattern=r"^[a-z0-9_]{3,32}$")
    password: str = Field(min_length=12, max_length=128)


class Envelope(BaseModel):
    salt: str = Field(max_length=24)
    p: str = Field(max_length=96)
    r: str = Field(max_length=96)


class Signup(Credentials):
    box: Envelope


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


def rate(request: Request, login: str):
    ip = request.headers.get("x-client-ip", "unknown")[:128]
    exceeded = False
    with db() as c:
        for bucket, limit in ((f"ip:{ip}", 12), (f"login:{login}", 8)):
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


def session(c, login: str, box: dict):
    token = secrets.token_urlsafe(32)
    c.execute("""
        INSERT INTO sessions VALUES (%s, %s, now() + interval '30 minutes')
    """, (digest(token), login))
    return {"token": token, "box": box}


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


@app.get("/health")
def health():
    with db() as c:
        c.execute("SELECT 1").fetchone()
    return {"ok": True}


@app.post("/v1/signup")
def signup(data: Signup, request: Request):
    if os.getenv("ALLOW_SIGNUP") != "1":
        raise HTTPException(403, "registration closed")
    rate(request, data.login)
    box = data.box.model_dump()
    if [len(decoded(box[k])) for k in ("salt", "p", "r")] != [16, 72, 72]:
        raise HTTPException(422, "invalid envelope")
    password_hash = hasher.hash(data.password)
    with db() as c:
        row = c.execute("""
            INSERT INTO accounts VALUES (%s, %s, %s)
            ON CONFLICT DO NOTHING RETURNING login
        """, (data.login, password_hash, Jsonb(box))).fetchone()
        if not row:
            raise HTTPException(409, "login unavailable")
        return session(c, data.login, box)


@app.post("/v1/login")
def login(data: Credentials, request: Request):
    rate(request, data.login)
    with db() as c:
        row = c.execute(
            "SELECT * FROM accounts WHERE login=%s", (data.login,)
        ).fetchone()
    try:
        ok = hasher.verify(row["password_hash"] if row else dummy_hash, data.password)
    except VerifyMismatchError:
        ok = False
    if not ok or row is None:
        raise HTTPException(401, "invalid credentials")
    with db() as c:
        return session(c, data.login, row["envelope"])


@app.delete("/v1/session", status_code=204)
def logout(user: Owner):
    with db() as c:
        c.execute("DELETE FROM sessions WHERE token_hash=%s", (user[1],))
    return Response(status_code=204)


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
            SELECT id::text AS id, spec->>'meta' AS meta
            FROM objects WHERE owner=%s AND ready ORDER BY touched_at DESC
        """, (user[0],)).fetchall()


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
