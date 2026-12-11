"""教材用の小さな設定監視（架空。実在の監視製品を写したものではない）。solution：修正済み。

一定の間隔で全アカウントの保存先の設定とオブジェクトの ACL を読み、
外部から見える状態を posture_findings に記録し、直ったら解消済みにする。
"""
import os
import sys
import time

import psycopg

NAME = "lab-posture-monitor"
DATABASE_URL = os.environ["DATABASE_URL"]
INTERVAL = float(os.environ.get("MONITOR_INTERVAL_SECONDS", "2"))


def current_issues(conn):
    """いま外部から見える状態の (account, resource, issue) の一覧を返す。"""
    issues = []
    # 監視の範囲は固定リストにしない。後から作られたアカウントの保存先も含めて全部を見る
    rows = conn.execute(  # LAB-L3-SCOPE
        "SELECT bucket_name, account, public_read, public_list, intended_public "
        "FROM storage_buckets ORDER BY bucket_name"
    ).fetchall()
    for bucket, account, public_read, public_list, intended_public in rows:
        if intended_public:
            continue
        if public_read:
            issues.append((account, bucket, "bucket_public_read"))
        if public_list:
            issues.append((account, bucket, "bucket_public_list"))
    # 公開でない保存先の中で、オブジェクト単位の公開 ACL が付いたものも検知する
    for bucket, key, account in conn.execute(  # LAB-L3-ACL
        "SELECT o.bucket_name, o.object_key, b.account FROM storage_objects o "
        "JOIN storage_buckets b USING (bucket_name) "
        "WHERE o.acl = 'public-read' AND NOT b.intended_public ORDER BY 1, 2"
    ).fetchall():
        issues.append((account, f"{bucket}/{key}", "object_public_acl"))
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
        (NAME, scanned, "all-accounts"),
    )


def main():
    print(f"{NAME} started interval={INTERVAL}s scope=all-accounts", flush=True)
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
