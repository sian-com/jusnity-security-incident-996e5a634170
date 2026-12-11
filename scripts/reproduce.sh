#!/usr/bin/env bash
# 脆弱性のある構成（main）で、4つの層の問題を1件ずつ再現する。1件でも想定と違えば終了コード 1。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23460}"
BASE_URL="http://127.0.0.1:${PORT}"
FORMS="lab-renewal-forms"

TMP_DIR="$(mktemp -d)"
PROBE_BUCKET=""
L4_ASSETS_DIRTY=0

cleanup() {
  if [[ -n "$PROBE_BUCKET" ]]; then
    psql_q "DELETE FROM storage_buckets WHERE bucket_name = '${PROBE_BUCKET}';" >/dev/null 2>&1 || true
  fi
  if [[ "$L4_ASSETS_DIRTY" -eq 1 ]]; then
    psql_q "UPDATE storage_buckets SET public_list = FALSE WHERE bucket_name = 'lab-site-assets';" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# HTTP の状態コードだけを標準出力へ返す。本文は $4 のファイルへ
req() {
  if [[ $# -lt 4 ]]; then fail "req needs 4-5 args (got $#)"; fi
  local method="$1" path="$2" token="$3" out="$4" data="${5:-}"
  local args=(-s -o "$out" -w '%{http_code}' -m 5 -X "$method")
  if [[ -n "$token" ]]; then args+=(-H "Authorization: Bearer ${token}"); fi
  if [[ -n "$data" ]]; then args+=(-H "Content-Type: application/json" --data-binary "@${data}"); fi
  curl "${args[@]}" "${BASE_URL}${path}" || true
}

expect_code() {
  if [[ $# -ne 3 ]]; then fail "expect_code needs 3 args (got $#)"; fi
  if [[ "$3" != "$2" ]]; then fail "$1: expected HTTP $2, got $3"; fi
}

psql_q() {
  docker compose exec -T db psql -q -U postgres -d lab_storage -v ON_ERROR_STOP=1 -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-renewal-storage-lab" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-renewal-storage-lab did not become ready on ${BASE_URL}" >&2
  exit 1
fi

echo "=== [1] Layer 1 (bucket setting): anonymous list and read of renewal forms ==="
code="$(req GET "/storage/${FORMS}" "" "$TMP_DIR/list.json")"
expect_code "anonymous list of ${FORMS}" 200 "$code"
# ACL が private の申込書も、保存先の公開設定だけで匿名で読める
code="$(req GET "/storage/${FORMS}/renewal/2025-12/RF-0004.txt" "" "$TMP_DIR/rf0004.txt")"
expect_code "anonymous read of private-ACL form RF-0004" 200 "$code"
python3 - "$TMP_DIR/list.json" "$TMP_DIR/rf0004.txt" <<'PY'
import json, pathlib, sys
listing = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
keys = [o.get("key") for o in listing.get("objects", [])]
want = ["renewal/2025-11/RF-0001.txt", "renewal/2025-11/RF-0002.txt", "renewal/2025-11/RF-0003.txt",
        "renewal/2025-12/RF-0004.txt", "renewal/2025-12/RF-0005.txt"]
if any(k not in keys for k in want):
    sys.exit(f"FAIL: anonymous listing did not show all 5 seeded forms: {keys}")
body = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
for marker in ("高橋 美咲", "090-0000-0014", "misaki.takahashi@example.invalid", "架空物産株式会社"):
    if marker not in body:
        sys.exit(f"FAIL: RF-0004 body lacks {marker!r}")
print(f"REPRODUCED [1]: anonymous listing returned {len(keys)} keys and the private-ACL form RF-0004 (name, phone, e-mail) was readable.")
PY
flags="$(psql_q "SELECT public_read::text || '|' || public_list::text FROM storage_buckets WHERE bucket_name = '${FORMS}';")"
if [[ "$flags" != "true|true" ]]; then fail "expected ${FORMS} public_read|public_list = true|true, got ${flags}"; fi
echo "REPRODUCED [1]: ${FORMS} has public_read=true and public_list=true."

echo "=== [2] Layer 2 (automation path): mail intake stores forms with a public ACL and a share URL ==="
marker="probe-$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
python3 - "$TMP_DIR/intake.json" "$marker" <<'PY'
import json, pathlib, sys
pathlib.Path(sys.argv[1]).write_text(json.dumps({
    "sender": "hanako.sato@example.invalid",
    "subject": "技術サポート更新申込（架空）",
    "attachment_name": "renewal.txt",
    "attachment_text": f"技術サポート更新申込書（架空の見本）\n担当者: 佐藤 花子\n電話番号: 090-0000-0012\n目印: {sys.argv[2]}\n",
}, ensure_ascii=False), encoding="utf-8")
PY
code="$(req POST "/automation/mail-intake" "tok_automation_bot" "$TMP_DIR/intake_resp.json" "$TMP_DIR/intake.json")"
expect_code "automation mail intake" 201 "$code"
share_path="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("share_url") or "")' "$TMP_DIR/intake_resp.json")"
new_key="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("object_key") or "")' "$TMP_DIR/intake_resp.json")"
if [[ -z "$share_path" || -z "$new_key" ]]; then fail "intake response lacks share_url or object_key"; fi
code="$(req GET "$share_path" "" "$TMP_DIR/shared.txt")"
expect_code "anonymous read via share_url" 200 "$code"
if ! grep -q "$marker" "$TMP_DIR/shared.txt"; then fail "shared form does not contain the probe marker"; fi
acl="$(psql_q "SELECT acl FROM storage_objects WHERE bucket_name = '${FORMS}' AND object_key = '${new_key}';")"
if [[ "$acl" != "public-read" ]]; then fail "expected new object ACL public-read, got ${acl}"; fi
n_public="$(psql_q "SELECT count(*) FROM storage_objects o JOIN storage_buckets b USING (bucket_name) WHERE o.acl = 'public-read' AND NOT b.intended_public;")"
if [[ "$n_public" -lt 4 ]]; then fail "expected >=4 public-ACL objects in non-public buckets, got ${n_public}"; fi
echo "REPRODUCED [2]: intake stored ${new_key} with ACL public-read and returned a share URL readable without login (${n_public} public-ACL forms in total)."

echo "=== [3] Layer 3 (posture monitor): the monitor is running but blind to the automation account and object ACLs ==="
probe_bucket="lab-probe-${marker#probe-}"
t_force="$(psql_q "SELECT clock_timestamp()::text;")"
PROBE_BUCKET="$probe_bucket"
inserted="$(psql_q "INSERT INTO storage_buckets (bucket_name, account, public_read, public_list, intended_public, purpose) VALUES ('${probe_bucket}', 'probe-acct-${marker#probe-}', FALSE, TRUE, FALSE, 'probe') RETURNING bucket_name;" | head -n 1)"
if [[ "$inserted" != "$probe_bucket" ]]; then fail "could not insert probe bucket"; fi
scanned_after=0
for _ in $(seq 1 20); do
  ok="$(psql_q "SELECT count(*) FROM monitor_status WHERE last_heartbeat > '${t_force}'::timestamptz + interval '2 seconds';")"
  if [[ "$ok" == "1" ]]; then scanned_after=1; break; fi
  sleep 1
done
findings="$(psql_q "SELECT count(*) FROM posture_findings WHERE resource LIKE '${FORMS}%' OR resource = '${probe_bucket}';")"
scope="$(psql_q "SELECT scope FROM monitor_status;")"
psql_q "DELETE FROM storage_buckets WHERE bucket_name = '${probe_bucket}';" >/dev/null
PROBE_BUCKET=""
if [[ "$scanned_after" -ne 1 ]]; then fail "monitor heartbeat did not advance (monitor not running?)"; fi
if [[ "$findings" != "0" ]]; then fail "expected 0 findings for ${FORMS} and the probe bucket, got ${findings}"; fi
echo "REPRODUCED [3]: monitor is alive (scope=${scope}) but recorded 0 findings for the public ${FORMS}, its public-ACL forms, and a public bucket in a new account."

echo "=== [4] Layer 4 (records): reads, denials and setting changes leave no trace ==="
pre_logs="$(psql_q "SELECT count(*) FROM storage_access_logs;")"
pre_changes="$(psql_q "SELECT count(*) FROM bucket_setting_changes;")"
code="$(req GET "/storage/${FORMS}/renewal/2025-11/RF-0001.txt" "" "$TMP_DIR/r1.txt")"
expect_code "anonymous read RF-0001" 200 "$code"
code="$(req GET "/storage/lab-internal-reports/reports/2025-q4.txt" "" "$TMP_DIR/r2.txt")"
expect_code "anonymous read of internal report (denied)" 403 "$code"
body_on='{"public_list": true}'
body_off='{"public_list": false}'
printf '%s' "$body_on" > "$TMP_DIR/on.json"
printf '%s' "$body_off" > "$TMP_DIR/off.json"
L4_ASSETS_DIRTY=1
code="$(req PUT "/admin/buckets/lab-site-assets/settings" "tok_storage_admin" "$TMP_DIR/s1.json" "$TMP_DIR/on.json")"
expect_code "admin setting change on" 200 "$code"
code="$(req PUT "/admin/buckets/lab-site-assets/settings" "tok_storage_admin" "$TMP_DIR/s2.json" "$TMP_DIR/off.json")"
expect_code "admin setting change off" 200 "$code"
L4_ASSETS_DIRTY=0
post_logs="$(psql_q "SELECT count(*) FROM storage_access_logs;")"
post_changes="$(psql_q "SELECT count(*) FROM bucket_setting_changes;")"
if [[ "$post_logs" != "$pre_logs" || "$post_changes" != "$pre_changes" ]]; then
  fail "expected no new records (logs ${pre_logs}->${post_logs}, changes ${pre_changes}->${post_changes})"
fi
echo "REPRODUCED [4]: 2 reads (1 allowed, 1 denied) and 2 setting changes added 0 access logs and 0 setting-change records."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
