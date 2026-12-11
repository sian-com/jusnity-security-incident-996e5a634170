"""教材用の小さな保存先 API（架空データ・非公式の学習用）。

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
VARIANT = "vulnerable-main"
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


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) FROM storage_buckets").fetchone()[0]
    return {"service": SERVICE, "variant": VARIANT, "buckets": n}


def list_bucket(conn, bucket: str, who):
    b = bucket_row(conn, bucket)
    if b is None:
        return err(404, "not_found")
    # 匿名でも、保存先の public_list が有効なら一覧を返す
    if not (is_staff(who) or b["public_list"]):
        return err(403, "access_denied")
    rows = conn.execute(
        "SELECT object_key, length(body), uploaded_at FROM storage_objects "
        "WHERE bucket_name = %s ORDER BY object_key",
        (bucket,),
    ).fetchall()
    return {
        "bucket": bucket,
        "objects": [{"key": k, "size": s, "uploaded_at": u.isoformat()} for k, s, u in rows],
    }


@app.get("/storage/{bucket}")
def get_bucket(bucket: str, request: Request):
    with db() as conn:
        who, bad = principal_of(conn, request)
        if bad:
            return err(401, "authentication_required")
        return list_bucket(conn, bucket, who)


@app.get("/storage/{bucket}/{key:path}")
def get_object(bucket: str, key: str, request: Request):
    with db() as conn:
        who, bad = principal_of(conn, request)
        if bad:
            return err(401, "authentication_required")
        if not key:
            return list_bucket(conn, bucket, who)
        b = bucket_row(conn, bucket)
        obj = None
        if b is not None:
            obj = conn.execute(
                "SELECT acl, content_type, body FROM storage_objects WHERE bucket_name = %s AND object_key = %s",
                (bucket, key),
            ).fetchone()
        if obj is None:
            return err(404, "not_found")
        acl, content_type, body = obj
        # 匿名でも、保存先の public_read か、オブジェクトの公開 ACL のどちらかがあれば返す
        if is_staff(who) or b["public_read"] or acl == "public-read":
            return PlainTextResponse(body, media_type=content_type)
        return err(403, "access_denied")


@app.post("/automation/mail-intake")
def mail_intake(payload: MailIntake, request: Request):
    """メールで届いた申込書の添付を、保存先へ置く業務自動化の入口（教材用）。"""
    with db() as conn:
        who, bad = principal_of(conn, request)
        if bad or who is None:
            return err(401, "authentication_required")
        if who["role"] != "automation":
            return err(403, "forbidden")
        now = datetime.datetime.now(datetime.timezone.utc)
        key = f"renewal/{now:%Y-%m}/RF-{uuid.uuid4().hex[:10]}.txt"
        # 担当者がリンクだけで開けるように、取り込んだ申込書に公開 ACL を付けている
        acl = "public-read"
        conn.execute(
            "INSERT INTO storage_objects (bucket_name, object_key, acl, body, uploaded_by) VALUES (%s, %s, %s, %s, %s)",
            (FORMS_BUCKET, key, acl, payload.attachment_text, who["principal"]),
        )
        return JSONResponse(
            status_code=201,
            content={"object_key": key, "acl": acl, "share_url": f"/storage/{FORMS_BUCKET}/{key}"},
        )


@app.put("/admin/buckets/{bucket}/settings")
def put_settings(bucket: str, payload: BucketSettings, request: Request):
    with db() as conn:
        who, bad = principal_of(conn, request)
        if bad or who is None:
            return err(401, "authentication_required")
        if who["role"] != "admin":
            return err(403, "forbidden")
        b = bucket_row(conn, bucket)
        if b is None:
            return err(404, "not_found")
        new_read = b["public_read"] if payload.public_read is None else payload.public_read
        new_list = b["public_list"] if payload.public_list is None else payload.public_list
        # 公開にしてよい保存先かどうかを確かめず、そのまま設定を変える。変更の履歴も残らない
        conn.execute(
            "UPDATE storage_buckets SET public_read = %s, public_list = %s WHERE bucket_name = %s",
            (new_read, new_list, bucket),
        )
        return {"bucket": bucket, "public_read": new_read, "public_list": new_list}
