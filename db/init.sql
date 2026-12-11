-- 教材用の架空データだけを入れる。実在の会社・人・認証情報は含まない。
-- 保存先（バケット）・保存物（オブジェクト）・監視の記録を、小さな表で置き換えた教材用の構成。

CREATE ROLE lab_storage_app LOGIN PASSWORD 'lab_storage_app_demo_pass';
CREATE ROLE lab_monitor LOGIN PASSWORD 'lab_monitor_demo_pass';

REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_storage_app, lab_monitor;

-- 教材用のデモ資格情報（固定トークン）。実際の認証情報ではない。
CREATE TABLE lab_principals (
    token TEXT PRIMARY KEY,
    principal TEXT NOT NULL UNIQUE,
    role TEXT NOT NULL CHECK (role IN ('staff', 'automation', 'admin'))
);

CREATE TABLE storage_buckets (
    bucket_name TEXT PRIMARY KEY,
    account TEXT NOT NULL,
    public_read BOOLEAN NOT NULL DEFAULT FALSE,
    public_list BOOLEAN NOT NULL DEFAULT FALSE,
    intended_public BOOLEAN NOT NULL DEFAULT FALSE,
    purpose TEXT NOT NULL DEFAULT ''
);

CREATE TABLE storage_objects (
    bucket_name TEXT NOT NULL REFERENCES storage_buckets (bucket_name) ON DELETE CASCADE,
    object_key TEXT NOT NULL,
    acl TEXT NOT NULL DEFAULT 'private' CHECK (acl IN ('private', 'public-read')),
    content_type TEXT NOT NULL DEFAULT 'text/plain; charset=utf-8',
    body TEXT NOT NULL,
    uploaded_by TEXT NOT NULL,
    uploaded_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (bucket_name, object_key)
);

-- 保存先へのアクセスの記録（保存先 API が許可・拒否の両方を書く）
CREATE TABLE storage_access_logs (
    log_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    logged_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor TEXT NOT NULL,
    action TEXT NOT NULL,
    bucket_name TEXT NOT NULL,
    object_key TEXT,
    decision TEXT NOT NULL,
    status_code INTEGER NOT NULL
);

-- 保存先の設定の変更履歴（下のトリガーと、API が拒否した変更）
CREATE TABLE bucket_setting_changes (
    change_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    changed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    changed_by TEXT NOT NULL,
    bucket_name TEXT NOT NULL,
    field TEXT NOT NULL,
    old_value TEXT,
    new_value TEXT,
    decision TEXT NOT NULL
);

-- 設定の監視（教材用の小さな監視）が書く検知と稼働の記録
CREATE TABLE posture_findings (
    finding_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    detected_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    account TEXT NOT NULL,
    resource TEXT NOT NULL,
    issue TEXT NOT NULL,
    resolved_at TIMESTAMPTZ
);

CREATE TABLE monitor_status (
    monitor_name TEXT PRIMARY KEY,
    last_heartbeat TIMESTAMPTZ NOT NULL,
    scanned_buckets INTEGER NOT NULL DEFAULT 0,
    scope TEXT NOT NULL DEFAULT ''
);

INSERT INTO lab_principals (token, principal, role) VALUES
    ('tok_staff_ops', 'staff:ops', 'staff'),
    ('tok_automation_bot', 'automation:mail-intake', 'automation'),
    ('tok_storage_admin', 'admin:storage', 'admin');

-- 申込書の保存先は匿名で一覧・取得できない（公開してよい保存先は intended_public の lab-site-assets だけ）
INSERT INTO storage_buckets (bucket_name, account, public_read, public_list, intended_public, purpose) VALUES
    ('lab-renewal-forms', 'biz-automation', FALSE, FALSE, FALSE, '業務自動化：メールで届いた更新申込書の保存先'),  -- LAB-L1-FLAGS
    ('lab-site-assets', 'core-system', TRUE, FALSE, TRUE, 'Webサイトの公開用素材（公開してよいもの）'),
    ('lab-internal-reports', 'core-system', FALSE, FALSE, FALSE, '社内の集計資料');

-- 自動化が取り込んだ申込書（RF-0001〜0003）も含め、申込書の ACL はすべて private
INSERT INTO storage_objects (bucket_name, object_key, acl, body, uploaded_by) VALUES
    ('lab-renewal-forms', 'renewal/2025-11/RF-0001.txt', 'private',  -- LAB-L2-SEED
     E'技術サポート更新申込書（架空の見本）\n申込番号: RF-0001\n会社名: サンプル商事株式会社\n会社住所: 東京都サンプル区一丁目1-1\n担当者: 山田 太郎\n所属部署: 情報システム部\n電話番号: 090-0000-0011\nメール: taro.yamada@example.invalid\n',
     'automation:mail-intake'),
    ('lab-renewal-forms', 'renewal/2025-11/RF-0002.txt', 'private',
     E'技術サポート更新申込書（架空の見本）\n申込番号: RF-0002\n会社名: テスト工業株式会社\n会社住所: 東京都サンプル区二丁目2-2\n担当者: 佐藤 花子\n所属部署: 総務部\n電話番号: 090-0000-0012\nメール: hanako.sato@example.invalid\n',
     'automation:mail-intake'),
    ('lab-renewal-forms', 'renewal/2025-11/RF-0003.txt', 'private',
     E'技術サポート更新申込書（架空の見本）\n申込番号: RF-0003\n会社名: 見本システム株式会社\n会社住所: 東京都サンプル区三丁目3-3\n担当者: 鈴木 一郎\n所属部署: 開発部\n電話番号: 090-0000-0013\nメール: ichiro.suzuki@example.invalid\n',
     'automation:mail-intake'),
    ('lab-renewal-forms', 'renewal/2025-12/RF-0004.txt', 'private',
     E'技術サポート更新申込書（架空の見本）\n申込番号: RF-0004\n会社名: 架空物産株式会社\n会社住所: 東京都サンプル区四丁目4-4\n担当者: 高橋 美咲\n所属部署: 経理部\n電話番号: 090-0000-0014\nメール: misaki.takahashi@example.invalid\n',
     'staff:ops'),
    ('lab-renewal-forms', 'renewal/2025-12/RF-0005.txt', 'private',
     E'技術サポート更新申込書（架空の見本）\n申込番号: RF-0005\n会社名: サンプル精機株式会社\n会社住所: 東京都サンプル区五丁目5-5\n担当者: 田中 健太\n所属部署: 業務部\n電話番号: 090-0000-0015\nメール: kenta.tanaka@example.invalid\n',
     'staff:ops'),
    ('lab-site-assets', 'public/logo.txt', 'private',
     E'LAB SITE ASSET: logo placeholder (public by design)\n', 'staff:ops'),
    ('lab-internal-reports', 'reports/2025-q4.txt', 'private',
     E'社内集計（架空）: 更新申込 5 件\n', 'staff:ops');

-- アプリ用ロール（保存先 API）
GRANT SELECT ON lab_principals TO lab_storage_app;
GRANT SELECT ON storage_buckets TO lab_storage_app;
GRANT UPDATE (public_read, public_list) ON storage_buckets TO lab_storage_app;
GRANT SELECT, INSERT ON storage_objects TO lab_storage_app;
GRANT INSERT ON storage_access_logs, bucket_setting_changes TO lab_storage_app;

-- 監視用ロール（設定を読むだけ。申込書の本文は読めない）
GRANT SELECT (bucket_name, account, public_read, public_list, intended_public) ON storage_buckets TO lab_monitor;
GRANT SELECT (bucket_name, object_key, acl) ON storage_objects TO lab_monitor;
GRANT SELECT, INSERT, UPDATE ON posture_findings, monitor_status TO lab_monitor;

-- 保存先の公開設定の変更履歴。API 以外（DB を直接変えた場合）も残すため、トリガーで記録する
-- LAB-L4-HISTORY-BEGIN
CREATE FUNCTION record_bucket_setting_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    who TEXT := coalesce(nullif(current_setting('lab.actor', true), ''), session_user);
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO bucket_setting_changes (changed_by, bucket_name, field, old_value, new_value, decision)
        VALUES (who, NEW.bucket_name, 'public_read', NULL, NEW.public_read::text, 'applied'),
               (who, NEW.bucket_name, 'public_list', NULL, NEW.public_list::text, 'applied');
        RETURN NEW;
    END IF;
    IF NEW.public_read IS DISTINCT FROM OLD.public_read THEN
        INSERT INTO bucket_setting_changes (changed_by, bucket_name, field, old_value, new_value, decision)
        VALUES (who, NEW.bucket_name, 'public_read', OLD.public_read::text, NEW.public_read::text, 'applied');
    END IF;
    IF NEW.public_list IS DISTINCT FROM OLD.public_list THEN
        INSERT INTO bucket_setting_changes (changed_by, bucket_name, field, old_value, new_value, decision)
        VALUES (who, NEW.bucket_name, 'public_list', OLD.public_list::text, NEW.public_list::text, 'applied');
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER trg_bucket_setting_history
    AFTER INSERT OR UPDATE OF public_read, public_list ON storage_buckets
    FOR EACH ROW EXECUTE FUNCTION record_bucket_setting_change();
-- LAB-L4-HISTORY-END
