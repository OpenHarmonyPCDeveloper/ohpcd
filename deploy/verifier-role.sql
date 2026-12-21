-- ohpcd_verifier：独立验收器进程（ohpcd-scheduler verifier）连库用的数据库角色（迁移 007_verifier.sql）。
-- 生产上由 deploy/prod_install_verifier.sh --apply 按同样的语句建角色、授权；这一份留作对照与手工自检的模板，
-- 不进任何自动流程。
--
-- 最小权限原则：
--   读   tasks / tenants                     —— 验收器要读 verifying 任务的 result_ref / result_summary /
--                                               cost / payload / attempts / deadline / 租约
--   写   verifications                       —— 验收结论与证据（INSERT；SELECT 供回放）
--   读写 audit_*                             —— 往任务链追加 verification.passed / failed
--   **不给 tasks 的 UPDATE / INSERT / DELETE**：状态推进（completed / 退避重入队 / 死信）只能由
--   验收器把结论 POST 给控制面内部接口 /internal/verifications，再由控制面经租约服务完成。
--   于是「执行侧没有任何写验收结论的入口；completed 只能经租约服务进入」在权限层也成立。
--
-- 执行者：库的属主（或超级用户）——GRANT 只有属主给得出来。整个脚本幂等，可重复执行。
-- 用法：psql "$DSN" -v ON_ERROR_STOP=1 -f deploy/verifier-role.sql
-- 注意：不要放进内核仓库的 control/migrations/（那里只放基线文件，由迁移程序应用；服务启动时不迁移）。

-- ─────────────────────────────────────────────────────────────
-- 1. 角色
-- ─────────────────────────────────────────────────────────────
-- LOGIN 但不设口令：口令不要出现在任何入库的 SQL 里。建好后由 DBA 在 psql 里执行
--   \password ohpcd_verifier
-- 再写进 /etc/ohpcd-scheduler/verifier.env（root:ohpcdctl 640）：
--   OHPCD_CONTROL_DB_URL=postgresql://ohpcd_verifier:<口令>@127.0.0.1:5432/ohpcd_control
-- CONNECTION LIMIT 5：验收器一个进程只用一条连接；上限挡住连接泄漏，免得它吃光 PG 的连接数。
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ohpcd_verifier') THEN
        CREATE ROLE ohpcd_verifier LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
            NOBYPASSRLS CONNECTION LIMIT 5;
    END IF;
END
$$;

-- ─────────────────────────────────────────────────────────────
-- 2. 先收回一切，再按需授予（重复执行 / 角色被误授权后也能回到最小集）
-- ─────────────────────────────────────────────────────────────
REVOKE ALL ON tasks, tenants, repositories, workers, leases,
                 verifications,
                 audit_chains, audit_events, audit_anchors, audit_anchor_leaves
    FROM ohpcd_verifier;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM ohpcd_verifier;   -- 兜底：以后新增的表默认不可见
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM ohpcd_verifier;
REVOKE CREATE ON SCHEMA public FROM ohpcd_verifier;

-- ─────────────────────────────────────────────────────────────
-- 3. 授予
-- ─────────────────────────────────────────────────────────────
GRANT USAGE ON SCHEMA public TO ohpcd_verifier;

GRANT SELECT ON tasks, tenants TO ohpcd_verifier;

-- 当前代码只 INSERT + 回放 SELECT；UPDATE 留给规则集升级时的订正路径。
-- 不给 DELETE：验收证据只增不删。
GRANT INSERT, UPDATE, SELECT ON verifications TO ohpcd_verifier;

-- 审计全部读写：record 要 INSERT audit_events、INSERT / UPDATE（含 FOR UPDATE）audit_chains。
-- 验收器不打锚，不写 audit_anchors / audit_anchor_leaves——只给读，留作排障。
GRANT SELECT, INSERT, UPDATE ON audit_chains, audit_events TO ohpcd_verifier;
GRANT SELECT ON audit_anchors, audit_anchor_leaves TO ohpcd_verifier;

-- ─────────────────────────────────────────────────────────────
-- 4. 自检：执行后跑一遍，期望见右侧注释
-- ─────────────────────────────────────────────────────────────
SELECT r AS "relation", p AS "privilege", has_table_privilege('ohpcd_verifier', r, p) AS "granted"
FROM (VALUES
    ('tasks',             'SELECT'),   -- t
    ('tasks',             'UPDATE'),   -- f   ← 核心断言：验收器写不了 tasks
    ('tasks',             'INSERT'),   -- f
    ('tasks',             'DELETE'),   -- f
    ('workers',           'SELECT'),   -- f
    ('leases',            'SELECT'),   -- f
    ('verifications',     'INSERT'),   -- t
    ('verifications',     'UPDATE'),   -- t
    ('verifications',     'DELETE'),   -- f
    ('audit_chains',      'UPDATE'),   -- t
    ('audit_events',      'INSERT'),   -- t
    ('audit_anchors',     'INSERT')    -- f
) AS t(r, p);
