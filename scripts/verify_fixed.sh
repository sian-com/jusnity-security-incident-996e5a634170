#!/usr/bin/env bash
# 修正済みの構成（solution）で、4つの層を別々に確かめる。1件でも想定と違えば終了コード 1。
# 層3・層4では DB の設定を一時的に書き換えて確かめ、確認の後で元に戻す。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23460}"
BASE_URL="http://127.0.0.1:${PORT}"
FORMS="lab-renewal-forms"
SEED_KEYS=(
  "renewal/2025-11/RF-0001.txt" "renewal/2025-11/RF-0002.txt" "renewal/2025-11/RF-0003.txt"
  "renewal/2025-12/RF-0004.txt" "renewal/2025-12/RF-0005.txt"
)

TMP_DIR="$(mktemp -d)"
L3_DIRTY=0
L4_ASSETS_DIRTY=0
PROBE_BUCKET=""

cleanup() {
  if [[ "$L3_DIRTY" -eq 1 ]]; then
    psql_q "UPDATE storage_buckets SET public_read = FALSE WHERE bucket_name = '${FORMS}';" >/dev/null 2>&1 || true
    psql_q "UPDATE storage_objects SET acl = 'private' WHERE bucket_name = '${FORMS}' AND object_key = 'renewal/2025-12/RF-0005.txt';" >/dev/null 2>&1 || true
  fi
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

# 本文が {"detail": "<値>"} と完全に一致すること
expect_detail() {
  if [[ $# -ne 3 ]]; then fail "expect_detail needs 3 args (got $#)"; fi
  python3 - "$2" "$3" "$1" <<'PY'
import json, pathlib, sys
try:
    d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception:
    sys.exit(f"FAIL: {sys.argv[3]}: body is not JSON")
if d != {"detail": sys.argv[2]}:
    sys.exit(f"FAIL: {sys.argv[3]}: unexpected body {d}")
PY
}

psql_q() {
  docker compose exec -T db psql -q -U postgres -d lab_storage -v ON_ERROR_STOP=1 -t -A -c "$1"
}

rand_hex() { python3 -c 'import secrets; print(secrets.token_hex(4))'; }

write_intake() {  # $1 = 出力ファイル, $2 = 目印
  python3 - "$1" "$2" <<'PY'
import json, pathlib, sys
pathlib.Path(sys.argv[1]).write_text(json.dumps({
    "sender": "hanako.sato@example.invalid",
    "subject": "技術サポート更新申込（架空）",
    "attachment_name": "renewal.txt",
    "attachment_text": f"技術サポート更新申込書（架空の見本）\n担当者: 佐藤 花子\n電話番号: 090-0000-0012\n目印: {sys.argv[2]}\n",
}, ensure_ascii=False), encoding="utf-8")
PY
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

body_read_on='{"public_read": true}'
body_list_on='{"public_list": true}'
printf '%s' "$body_read_on" > "$TMP_DIR/read_on.json"
printf '%s' "$body_list_on" > "$TMP_DIR/list_on.json"

echo "=== [1] Layer 1: the forms bucket is not anonymously listable/readable, and cannot be made public again ==="
flags="$(psql_q "SELECT public_read::text || '|' || public_list::text FROM storage_buckets WHERE bucket_name = '${FORMS}';")"
if [[ "$flags" != "false|false" ]]; then fail "expected ${FORMS} public_read|public_list = false|false, got ${flags}"; fi

for path in "/storage/${FORMS}" "/storage/${FORMS}/" "/storage/${FORMS}?prefix=renewal/" \
            "/storage/${FORMS}/renewal/2025-12/RF-0004.txt" "/storage/${FORMS}/renewal/2025-12/RF-0005.txt" \
            "/storage/${FORMS}/renewal%2F2025-12%2FRF-0004.txt" "/storage/${FORMS}/renewal/2025-12/RF-9999.txt" \
            "/storage/lab-internal-reports/reports/2025-q4.txt" "/storage/lab-no-such-bucket/x.txt"; do
  code="$(req GET "$path" "" "$TMP_DIR/anon.out")"
  expect_code "anonymous GET ${path}" 403 "$code"
  expect_detail "anonymous GET ${path}" "$TMP_DIR/anon.out" "access_denied"
done
code="$(req GET "/storage/${FORMS}/renewal/2025-12/RF-0004.txt" "not_a_valid_token" "$TMP_DIR/bad.out")"
expect_code "invalid token" 401 "$code"
expect_detail "invalid token" "$TMP_DIR/bad.out" "authentication_required"

# 正常系：職員は一覧と中身を読める。公開用の保存先は匿名で読める
code="$(req GET "/storage/${FORMS}" "tok_staff_ops" "$TMP_DIR/staff_list.json")"
expect_code "staff list" 200 "$code"
code="$(req GET "/storage/${FORMS}/renewal/2025-12/RF-0004.txt" "tok_staff_ops" "$TMP_DIR/staff_rf4.txt")"
expect_code "staff read RF-0004" 200 "$code"
code="$(req GET "/storage/lab-site-assets/public/logo.txt" "" "$TMP_DIR/asset.txt")"
expect_code "anonymous read of intended-public asset" 200 "$code"
python3 - "$TMP_DIR/staff_list.json" "$TMP_DIR/staff_rf4.txt" "$TMP_DIR/asset.txt" "${SEED_KEYS[@]}" <<'PY'
import json, pathlib, sys
keys = [o.get("key") for o in json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")).get("objects", [])]
missing = [k for k in sys.argv[4:] if k not in keys]
if missing:
    sys.exit(f"FAIL: staff listing lacks {missing}")
if "高橋 美咲" not in pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"):
    sys.exit("FAIL: staff could not read RF-0004 body")
if "LAB SITE ASSET" not in pathlib.Path(sys.argv[3]).read_text(encoding="utf-8"):
    sys.exit("FAIL: intended-public asset body mismatch")
PY

# 再び公開にする変更は 409 で拒否され、設定は変わらない
for spec in "${FORMS}:read_on" "${FORMS}:list_on" "lab-internal-reports:read_on"; do
  bucket="${spec%%:*}"
  body="${spec#*:}"
  code="$(req PUT "/admin/buckets/${bucket}/settings" "tok_storage_admin" "$TMP_DIR/guard.out" "$TMP_DIR/${body}.json")"
  expect_code "admin makes ${bucket} public (${body})" 409 "$code"
  expect_detail "admin makes ${bucket} public (${body})" "$TMP_DIR/guard.out" "public_access_blocked"
done
code="$(req PUT "/admin/buckets/${FORMS}/settings" "tok_staff_ops" "$TMP_DIR/guard_staff.out" "$TMP_DIR/read_on.json")"
expect_code "staff cannot change settings" 403 "$code"
code="$(req PUT "/admin/buckets/${FORMS}/settings" "" "$TMP_DIR/guard_anon.out" "$TMP_DIR/read_on.json")"
expect_code "anonymous cannot change settings" 401 "$code"
code="$(req PUT "/admin/buckets/lab-site-assets/settings" "tok_storage_admin" "$TMP_DIR/asset_ok.out" "$TMP_DIR/read_on.json")"
expect_code "admin may keep the intended-public bucket public" 200 "$code"
flags_after="$(psql_q "SELECT string_agg(bucket_name || '=' || public_read::text || '/' || public_list::text, ',' ORDER BY bucket_name) FROM storage_buckets;")"
if [[ "$flags_after" != "lab-internal-reports=false/false,lab-renewal-forms=false/false,lab-site-assets=true/false" ]]; then
  fail "bucket settings changed unexpectedly: ${flags_after}"
fi
echo "PASS [1]: 9 anonymous paths -> identical 403, staff list/read 200, public asset 200, 3 re-publish attempts -> 409 with settings unchanged."

echo "=== [2] Layer 2: mail intake stores forms privately and returns no public link ==="
marker="probe-$(rand_hex)"
write_intake "$TMP_DIR/intake.json" "$marker"
code="$(req POST "/automation/mail-intake" "" "$TMP_DIR/in_anon.out" "$TMP_DIR/intake.json")"
expect_code "intake without token" 401 "$code"
code="$(req POST "/automation/mail-intake" "tok_staff_ops" "$TMP_DIR/in_staff.out" "$TMP_DIR/intake.json")"
expect_code "intake with staff token" 403 "$code"
code="$(req POST "/automation/mail-intake" "tok_automation_bot" "$TMP_DIR/intake_resp.json" "$TMP_DIR/intake.json")"
expect_code "intake with automation token" 201 "$code"
new_key="$(python3 - "$TMP_DIR/intake_resp.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if set(d.keys()) != {"object_key", "acl"} or d.get("acl") != "private":
    sys.exit(f"FAIL: unexpected intake response {d}")
for v in d.values():
    if isinstance(v, str) and (v.startswith("/storage/") or v.startswith("http")):
        sys.exit(f"FAIL: intake response contains a link {v!r}")
print(d["object_key"])
PY
)"
code="$(req GET "/storage/${FORMS}/${new_key}" "" "$TMP_DIR/new_anon.out")"
expect_code "anonymous read of newly ingested form" 403 "$code"
expect_detail "anonymous read of newly ingested form" "$TMP_DIR/new_anon.out" "access_denied"
code="$(req GET "/storage/${FORMS}/${new_key}" "tok_staff_ops" "$TMP_DIR/new_staff.txt")"
expect_code "staff read of newly ingested form" 200 "$code"
if ! grep -q "$marker" "$TMP_DIR/new_staff.txt"; then fail "staff copy of the new form lacks the marker"; fi
for k in "${SEED_KEYS[@]}"; do
  code="$(req GET "/storage/${FORMS}/${k}" "" "$TMP_DIR/seed_anon.out")"
  expect_code "anonymous read of seeded form ${k}" 403 "$code"
done
acl="$(psql_q "SELECT acl FROM storage_objects WHERE bucket_name = '${FORMS}' AND object_key = '${new_key}';")"
if [[ "$acl" != "private" ]]; then fail "expected new object ACL private, got ${acl}"; fi
n_public="$(psql_q "SELECT count(*) FROM storage_objects o JOIN storage_buckets b USING (bucket_name) WHERE o.acl = 'public-read' AND NOT b.intended_public;")"
if [[ "$n_public" != "0" ]]; then fail "expected 0 public-ACL objects in non-public buckets, got ${n_public}"; fi
echo "PASS [2]: intake -> 201 {object_key, acl=private} without a link; new and seeded forms 403 anonymously, staff 200; 0 public-ACL objects."

echo "=== [3] Layer 3: the monitor covers every account and object ACLs, and resolves findings ==="
alive="$(psql_q "SELECT count(*) FROM monitor_status WHERE last_heartbeat > now() - interval '15 seconds';")"
if [[ "$alive" != "1" ]]; then fail "monitor heartbeat is stale or missing"; fi
start_fid="$(psql_q "SELECT coalesce(max(finding_id), 0) FROM posture_findings;")"
probe="$(rand_hex)"
probe_bucket="lab-probe-${probe}"
L3_DIRTY=1
PROBE_BUCKET="$probe_bucket"
r1="$(psql_q "UPDATE storage_buckets SET public_read = TRUE WHERE bucket_name = '${FORMS}' RETURNING public_read::text;" | head -n 1)"
r2="$(psql_q "UPDATE storage_objects SET acl = 'public-read' WHERE bucket_name = '${FORMS}' AND object_key = 'renewal/2025-12/RF-0005.txt' RETURNING acl;" | head -n 1)"
r3="$(psql_q "INSERT INTO storage_buckets (bucket_name, account, public_read, public_list, intended_public, purpose) VALUES ('${probe_bucket}', 'probe-acct-${probe}', FALSE, TRUE, FALSE, 'probe') RETURNING bucket_name;" | head -n 1)"
if [[ "$r1" != "true" || "$r2" != "public-read" || "$r3" != "$probe_bucket" ]]; then
  fail "could not force the probe settings (r1=${r1} r2=${r2} r3=${r3})"
fi
want="${probe_bucket}|bucket_public_list"$'\nlab-renewal-forms|bucket_public_read\nlab-renewal-forms/renewal/2025-12/RF-0005.txt|object_public_acl'
detected=0
for _ in $(seq 1 20); do
  got="$(psql_q "SELECT string_agg(resource || '|' || issue, E'\n' ORDER BY resource COLLATE \"C\", issue COLLATE \"C\") FROM posture_findings WHERE finding_id > ${start_fid} AND resolved_at IS NULL;")"
  if [[ "$got" == "$want" ]]; then detected=1; break; fi
  sleep 1
done
# 結果に関わらず、書き換えた設定を元に戻す
psql_q "UPDATE storage_buckets SET public_read = FALSE WHERE bucket_name = '${FORMS}';" >/dev/null
psql_q "UPDATE storage_objects SET acl = 'private' WHERE bucket_name = '${FORMS}' AND object_key = 'renewal/2025-12/RF-0005.txt';" >/dev/null
L3_DIRTY=0
psql_q "DELETE FROM storage_buckets WHERE bucket_name = '${probe_bucket}';" >/dev/null
PROBE_BUCKET=""
if [[ "$detected" -ne 1 ]]; then fail "monitor findings mismatch. expected:\n${want}\ngot:\n${got:-<none>}"; fi
resolved=0
for _ in $(seq 1 20); do
  open_n="$(psql_q "SELECT count(*) FROM posture_findings WHERE finding_id > ${start_fid} AND resolved_at IS NULL;")"
  if [[ "$open_n" == "0" ]]; then resolved=1; break; fi
  sleep 1
done
if [[ "$resolved" -ne 1 ]]; then fail "findings were not resolved after the settings were restored"; fi
fp="$(psql_q "SELECT count(*) FROM posture_findings WHERE resource LIKE 'lab-site-assets%';")"
if [[ "$fp" != "0" ]]; then fail "intended-public bucket was flagged (${fp} findings)"; fi
echo "PASS [3]: monitor alive; detected the public forms bucket, a public-ACL form and a public bucket in a new account; resolved all 3 after restore; 0 findings for the intended-public bucket."

echo "=== [4] Layer 4: access and setting-change records match the requests 1-to-1, without personal data ==="
start_log="$(psql_q "SELECT coalesce(max(log_id), 0) FROM storage_access_logs;")"
start_chg="$(psql_q "SELECT coalesce(max(change_id), 0) FROM bucket_setting_changes;")"
marker4="probe-$(rand_hex)"
write_intake "$TMP_DIR/intake4.json" "$marker4"
code="$(req GET "/storage/${FORMS}/renewal/2025-11/RF-0001.txt" "" "$TMP_DIR/l4a.out")"
expect_code "L4 anonymous read RF-0001" 403 "$code"
code="$(req GET "/storage/${FORMS}/renewal/2025-11/RF-0002.txt" "tok_staff_ops" "$TMP_DIR/l4b.out")"
expect_code "L4 staff read RF-0002" 200 "$code"
code="$(req GET "/storage/lab-site-assets/public/logo.txt" "" "$TMP_DIR/l4c.out")"
expect_code "L4 anonymous read asset" 200 "$code"
code="$(req POST "/automation/mail-intake" "tok_automation_bot" "$TMP_DIR/l4d.json" "$TMP_DIR/intake4.json")"
expect_code "L4 intake" 201 "$code"
key4="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["object_key"])' "$TMP_DIR/l4d.json")"
code="$(req GET "/storage/${FORMS}" "" "$TMP_DIR/l4e.out")"
expect_code "L4 anonymous list" 403 "$code"
code="$(req GET "/storage/lab-internal-reports/reports/2025-q4.txt" "not_a_valid_token" "$TMP_DIR/l4f.out")"
expect_code "L4 invalid token" 401 "$code"
L4_ASSETS_DIRTY=1
code="$(req PUT "/admin/buckets/lab-site-assets/settings" "tok_storage_admin" "$TMP_DIR/l4g.out" "$TMP_DIR/list_on.json")"
expect_code "L4 admin public_list on (intended-public)" 200 "$code"
code="$(req PUT "/admin/buckets/${FORMS}/settings" "tok_storage_admin" "$TMP_DIR/l4h.out" "$TMP_DIR/read_on.json")"
expect_code "L4 admin re-publish forms" 409 "$code"
code="$(req PUT "/admin/buckets/${FORMS}/settings" "tok_staff_ops" "$TMP_DIR/l4i.out" "$TMP_DIR/read_on.json")"
expect_code "L4 staff settings attempt denied" 403 "$code"
code="$(req PUT "/admin/buckets/${FORMS}/settings" "not_a_valid_token" "$TMP_DIR/l4j.out" "$TMP_DIR/read_on.json")"
expect_code "L4 invalid token settings attempt denied" 401 "$code"
r4="$(psql_q "UPDATE storage_buckets SET public_list = FALSE WHERE bucket_name = 'lab-site-assets' RETURNING public_list::text;" | head -n 1)"
if [[ "$r4" != "false" ]]; then fail "could not restore lab-site-assets public_list via SQL"; fi
L4_ASSETS_DIRTY=0

psql_q "SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM (SELECT log_id, actor, action, bucket_name, object_key, decision, status_code FROM storage_access_logs WHERE log_id > ${start_log}) t;" > "$TMP_DIR/logs.json"
psql_q "SELECT coalesce(json_agg(t ORDER BY t.change_id)::text, '[]') FROM (SELECT change_id, changed_by, bucket_name, field, old_value, new_value, decision FROM bucket_setting_changes WHERE change_id > ${start_chg}) t;" > "$TMP_DIR/changes.json"

python3 - "$TMP_DIR/logs.json" "$TMP_DIR/changes.json" "$key4" "$marker4" <<'PY'
import json, pathlib, sys
logs_raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
chg_raw = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
key4, marker4 = sys.argv[3], sys.argv[4]
logs = [(r["actor"], r["action"], r["bucket_name"], r["object_key"], r["decision"], r["status_code"]) for r in json.loads(logs_raw)]
want_logs = [
    ("anonymous", "GET", "lab-renewal-forms", "renewal/2025-11/RF-0001.txt", "denied", 403),
    ("staff:ops", "GET", "lab-renewal-forms", "renewal/2025-11/RF-0002.txt", "allowed", 200),
    ("anonymous", "GET", "lab-site-assets", "public/logo.txt", "allowed", 200),
    ("automation:mail-intake", "PUT", "lab-renewal-forms", key4, "allowed", 201),
    ("anonymous", "LIST", "lab-renewal-forms", None, "denied", 403),
    ("invalid-credential", "GET", "lab-internal-reports", "reports/2025-q4.txt", "denied_unauthenticated", 401),
]
if logs != want_logs:
    sys.exit(f"FAIL: access log rows mismatch\nexpected: {want_logs}\nactual:   {logs}")
changes = [(r["changed_by"], r["bucket_name"], r["field"], r["old_value"], r["new_value"], r["decision"]) for r in json.loads(chg_raw)]
want_changes = [
    ("admin:storage", "lab-site-assets", "public_list", "false", "true", "applied"),
    ("admin:storage", "lab-renewal-forms", "public_read", "false", "true", "rejected"),
    ("staff:ops", "lab-renewal-forms", "public_read", None, "true", "denied"),
    ("invalid-credential", "lab-renewal-forms", "public_read", None, "true", "denied_unauthenticated"),
    ("postgres", "lab-site-assets", "public_list", "true", "false", "applied"),
]
if changes != want_changes:
    sys.exit(f"FAIL: setting-change rows mismatch\nexpected: {want_changes}\nactual:   {changes}")
for secret in ("山田 太郎", "佐藤 花子", "090-0000-0011", "090-0000-0012", "@example.invalid", "サンプル区", marker4, "tok_", "not_a_valid_token"):
    if secret in logs_raw or secret in chg_raw:
        sys.exit(f"FAIL: sensitive value {secret!r} leaked into the records")
print(f"PASS [4]: {len(logs)} access-log rows and {len(changes)} setting-change rows (API applied/rejected + direct SQL) matched 1-to-1 with no personal data or tokens.")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
