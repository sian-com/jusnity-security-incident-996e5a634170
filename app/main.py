"""教材用の小さな保存先 API（架空データ・非公式の学習用）。solution：多層の修正済み。

業務の自動化（メールで届いた申込書を保存先へ置く仕組み）と、
保存先の公開設定・ACL を、クラウドの保存先サービスに見立てて最小限で再現する。
実在のクラウドサービスや製品の仕様を写したものではない。
"""
import datetime
import os
import uuid

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, PlainTextResponse
from pydantic import BaseModel, Field

SERVICE = "jusnity-renewal-storage-lab"
VARIANT = "hardened-solution"
FORMS_BUCKET = "lab-renewal-forms"
DATABASE_URL = os.environ["DATABASE_URL"]

app = FastAPI(title="Lab renewal storage", docs_url=None, redoc_url=None, openapi_url=None)


class MailIntake(BaseModel):
    sender: str = Field(min_length=3, max_length=200)
    subject: str = Field(max_length=200)
    attachment_name: str = Field(max_length=200)
    attachment_text: str = Field(min_length=1, max_length=20000)


class BucketSettings(BaseModel):
    public_read: bool | None = None
    public_list: bool | None = None


def db():
    return psycopg.connect(DATABASE_URL, autocommit=True)


def err(status: int, detail: str) -> JSONResponse:
    return JSONResponse(status_code=status, content={"detail": detail})


def principal_of(conn, request: Request):
    """戻り値: (principal_dict または None, 認証ヘッダーが不正なら True)"""
    auth = request.headers.get("authorization")
    if auth is None:
        return None, False
    if not auth.lower().startswith("bearer "):
        return None, True
    row = conn.execute(
        "SELECT principal, role FROM lab_principals WHERE token = %s", (auth[7:].strip(),)
    ).fetchone()
    if row is None:
        return None, True
    return {"principal": row[0], "role": row[1]}, False


def actor_name(who, bad: bool) -> str:
    if bad:
        return "invalid-credential"
    return who["principal"] if who else "anonymous"


def bucket_row(conn, bucket: str):
    row = conn.execute(
        "SELECT bucket_name, account, public_read, public_list, intended_public "
        "FROM storage_buckets WHERE bucket_name = %s",
        (bucket,),
    ).fetchone()
    if row is None:
        return None
    return dict(zip(("bucket_name", "account", "public_read", "public_list", "intended_public"), row))


def is_staff(who) -> bool:
    return bool(who) and who["role"] in ("staff", "admin")


def log_access(conn, actor: str, action: str, bucket: str, key, decision: str, status: int) -> None:
    """保存先へのアクセスを記録する（申込書の中身・氏名・連絡先・トークンは入れない）。"""
    conn.execute(
        "INSERT INTO storage_access_logs (actor, action, bucket_name, object_key, decision, status_code) "
        "VALUES (%s, %s, %s, %s, %s, %s)",
        (actor, action, bucket[:200], (key[:500] if key else None), decision, status),
    )


def respond(conn, actor, action, bucket, key, status, decision, response):
    log_access(conn, actor, action, bucket, key, decision, status)
    return response


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) FROM storage_buckets").fetchone()[0]
    return {"service": SERVICE, "variant": VARIANT, "buckets": n}


def list_bucket(conn, bucket: str, who, actor: str):
    b = bucket_row(conn, bucket)
    if b is None:
        if is_staff(who):
            return respond(conn, actor, "LIST", bucket, None, 404, "not_found", err(404, "not_found"))
        # 匿名・非職員には存在しない保存先も一覧不可と同じ 403 にする（有無を教えない）
        return respond(conn, actor, "LIST", bucket, None, 403, "denied", err(403, "access_denied"))
    if not (is_staff(who) or b["public_list"]):
        return respond(conn, actor, "LIST", bucket, None, 403, "denied", err(403, "access_denied"))
    rows = conn.execute(
        "SELECT object_key, length(body), uploaded_at FROM storage_objects "
        "WHERE bucket_name = %s ORDER BY object_key",
        (bucket,),
    ).fetchall()
    body = {
        "bucket": bucket,
        "objects": [{"key": k, "size": s, "uploaded_at": u.isoformat()} for k, s, u in rows],
    }
    return respond(conn, actor, "LIST", bucket, None, 200, "allowed", body)


@app.get("/storage/{bucket}")
def get_bucket(bucket: str, request: Request):
    with db() as conn:
        who, bad = principal_of(conn, request)
        actor = actor_name(who, bad)
        if bad:
            return respond(conn, actor, "LIST", bucket, None, 401, "denied_unauthenticated",
                           err(401, "authentication_required"))
        return list_bucket(conn, bucket, who, actor)


@app.get("/storage/{bucket}/{key:path}")
def get_object(bucket: str, key: str, request: Request):
    with db() as conn:
        who, bad = principal_of(conn, request)
        actor = actor_name(who, bad)
        if bad:
            return respond(conn, actor, "GET", bucket, key or None, 401, "denied_unauthenticated",
                           err(401, "authentication_required"))
        if not key:
            return list_bucket(conn, bucket, who, actor)
        b = bucket_row(conn, bucket)
        obj = None
        if b is not None:
            obj = conn.execute(
                "SELECT acl, content_type, body FROM storage_objects WHERE bucket_name = %s AND object_key = %s",
                (bucket, key),
            ).fetchone()
        if is_staff(who):
            if obj is None:
                return respond(conn, actor, "GET", bucket, key, 404, "not_found", err(404, "not_found"))
            return respond(conn, actor, "GET", bucket, key, 200, "allowed",
                           PlainTextResponse(obj[2], media_type=obj[1]))
        # 匿名：保存先の public_read か、オブジェクトの公開 ACL があるときだけ返す
        if b is not None and obj is not None and (b["public_read"] or obj[0] == "public-read"):
            return respond(conn, actor, "GET", bucket, key, 200, "allowed",
                           PlainTextResponse(obj[2], media_type=obj[1]))
        if b is not None and obj is None and b["public_read"]:
            return respond(conn, actor, "GET", bucket, key, 404, "not_found", err(404, "not_found"))
        # 非公開の保存先は、存在しない鍵も同じ 403 にする（有無を教えない）
        return respond(conn, actor, "GET", bucket, key, 403, "denied", err(403, "access_denied"))


@app.post("/automation/mail-intake")
def mail_intake(payload: MailIntake, request: Request):
    """メールで届いた申込書の添付を、保存先へ置く業務自動化の入口（教材用）。"""
    with db() as conn:
        who, bad = principal_of(conn, request)
        actor = actor_name(who, bad)
        if bad or who is None:
            return respond(conn, actor, "PUT", FORMS_BUCKET, None, 401, "denied_unauthenticated",
                           err(401, "authentication_required"))
        if who["role"] != "automation":
            return respond(conn, actor, "PUT", FORMS_BUCKET, None, 403, "denied", err(403, "forbidden"))
        now = datetime.datetime.now(datetime.timezone.utc)
        key = f"renewal/{now:%Y-%m}/RF-{uuid.uuid4().hex[:10]}.txt"
        # 取り込んだ申込書は非公開。共有リンクは返さず、職員は認証付きで開く
        acl = "private"
        conn.execute(
            "INSERT INTO storage_objects (bucket_name, object_key, acl, body, uploaded_by) VALUES (%s, %s, %s, %s, %s)",
            (FORMS_BUCKET, key, acl, payload.attachment_text, who["principal"]),
        )
        return respond(conn, actor, "PUT", FORMS_BUCKET, key, 201, "allowed",
                       JSONResponse(status_code=201, content={"object_key": key, "acl": acl}))


def record_setting_denial(conn, actor: str, bucket: str, payload: BucketSettings, decision: str) -> None:
    fields = [
        (field, str(getattr(payload, field)).lower())
        for field in ("public_read", "public_list")
        if getattr(payload, field) is not None
    ] or [("settings", None)]
    for field, new_val in fields:
        conn.execute(
            "INSERT INTO bucket_setting_changes (changed_by, bucket_name, field, old_value, new_value, decision) "
            "VALUES (%s, %s, %s, %s, %s, %s)",
            (actor, bucket[:200], field, None, new_val, decision),
        )


def record_rejected(conn, actor: str, b: dict, payload: BucketSettings) -> None:
    for field in ("public_read", "public_list"):
        if getattr(payload, field) is True:
            conn.execute(
                "INSERT INTO bucket_setting_changes (changed_by, bucket_name, field, old_value, new_value, decision) "
                "VALUES (%s, %s, %s, %s, %s, 'rejected')",
                (actor, b["bucket_name"], field, str(b[field]).lower(), "true"),
            )


@app.put("/admin/buckets/{bucket}/settings")
def put_settings(bucket: str, payload: BucketSettings, request: Request):
    with db() as conn:
        who, bad = principal_of(conn, request)
        actor = actor_name(who, bad)
        if bad or who is None:
            record_setting_denial(conn, actor, bucket, payload, "denied_unauthenticated")
            return err(401, "authentication_required")
        if who["role"] != "admin":
            record_setting_denial(conn, actor, bucket, payload, "denied")
            return err(403, "forbidden")
        b = bucket_row(conn, bucket)
        if b is None:
            return err(404, "not_found")
        wants_public = payload.public_read is True or payload.public_list is True
        # 公開してよいと決めた保存先（intended_public）以外は、公開にする変更を受け付けない
        if wants_public and not b["intended_public"]:
            record_rejected(conn, who["principal"], b, payload)
            return err(409, "public_access_blocked")
        new_read = b["public_read"] if payload.public_read is None else payload.public_read
        new_list = b["public_list"] if payload.public_list is None else payload.public_list
        with conn.transaction():
            # 変更履歴は DB のトリガーが残す。誰の変更かをトランザクションの中だけ渡す
            conn.execute("SELECT set_config('lab.actor', %s, true)", (who["principal"],))
            conn.execute(
                "UPDATE storage_buckets SET public_read = %s, public_list = %s WHERE bucket_name = %s",
                (new_read, new_list, bucket),
            )
        return {"bucket": bucket, "public_read": new_read, "public_list": new_list}
