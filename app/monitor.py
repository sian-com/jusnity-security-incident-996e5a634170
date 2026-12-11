"""教材用の小さな設定監視（架空。実在の監視製品を写したものではない）。

一定の間隔で保存先の設定を読み、外部から見える設定を posture_findings に記録する。
"""
import os
import sys
import time

import psycopg

NAME = "lab-posture-monitor"
DATABASE_URL = os.environ["DATABASE_URL"]
INTERVAL = float(os.environ.get("MONITOR_INTERVAL_SECONDS", "2"))
# 監視の範囲はアカウントの固定リスト（既定は既存システムのアカウントだけ）
SCOPE = [a.strip() for a in os.environ.get("MONITOR_ACCOUNTS", "core-system").split(",") if a.strip()]


def current_issues(conn):
    """いま外部から見える状態の (account, resource, issue) の一覧を返す。"""
    issues = []
    rows = conn.execute(
        "SELECT bucket_name, account, public_read, public_list, intended_public "
        "FROM storage_buckets WHERE account = ANY(%s) ORDER BY bucket_name",
        (SCOPE,),
    ).fetchall()
    for bucket, account, public_read, public_list, intended_public in rows:
        if intended_public:
            continue
        if public_read:
            issues.append((account, bucket, "bucket_public_read"))
        if public_list:
            issues.append((account, bucket, "bucket_public_list"))
    # オブジェクト単位の ACL は見ていない
    return issues, len(rows)


def scan(conn):
    issues, scanned = current_issues(conn)
    current = {(resource, issue) for _, resource, issue in issues}
    for account, resource, issue in issues:
        cur = conn.execute(
            "INSERT INTO posture_findings (account, resource, issue) "
            "SELECT %s, %s, %s WHERE NOT EXISTS (SELECT 1 FROM posture_findings "
            "WHERE resource = %s AND issue = %s AND resolved_at IS NULL)",
            (account, resource, issue, resource, issue),
        )
        if cur.rowcount:
            print(f"FINDING account={account} resource={resource} issue={issue}", flush=True)
    for fid, resource, issue in conn.execute(
        "SELECT finding_id, resource, issue FROM posture_findings WHERE resolved_at IS NULL"
    ).fetchall():
        if (resource, issue) not in current:
            conn.execute("UPDATE posture_findings SET resolved_at = now() WHERE finding_id = %s", (fid,))
            print(f"RESOLVED resource={resource} issue={issue}", flush=True)
    conn.execute(
        "INSERT INTO monitor_status (monitor_name, last_heartbeat, scanned_buckets, scope) "
        "VALUES (%s, now(), %s, %s) ON CONFLICT (monitor_name) DO UPDATE SET "
        "last_heartbeat = EXCLUDED.last_heartbeat, scanned_buckets = EXCLUDED.scanned_buckets, scope = EXCLUDED.scope",
        (NAME, scanned, ",".join(SCOPE)),
    )


def main():
    print(f"{NAME} started interval={INTERVAL}s scope={','.join(SCOPE)}", flush=True)
    conn = None
    while True:
        try:
            if conn is None or conn.closed:
                conn = psycopg.connect(DATABASE_URL, autocommit=True)
            scan(conn)
        except Exception as exc:  # 監視が止まらないように、失敗は記録して次の回へ
            print(f"scan error: {type(exc).__name__}", file=sys.stderr, flush=True)
            try:
                if conn is not None:
                    conn.close()
            except Exception:
                pass
            conn = None
        time.sleep(INTERVAL)


if __name__ == "__main__":
    main()
