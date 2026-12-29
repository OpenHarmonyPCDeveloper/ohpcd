# 控制面规格书：安全七项最小闭环 + API + 前端控制台

> 本文来自已退役的 Python 版控制面（`ohpcd-control`）的《P1 规格书》，2026-12-12 迁入本目录。
> 原文件名是 `P1-SPEC.md`；代码里的注释和内核仓库 `ohpcd-kernel/docs/adr/` 下的决策记录里写「P1-SPEC §N」的地方，指的都是本文的第 N 节。
> 文中的接口、数据结构、规则与设计决定继续有效，实现以 Go 版为准（`ohpcd-scheduler control`）。源码在内核仓库 `ohpcd-kernel` 与 CI 功能包仓库 `ohpcd-ci`，本文里的路径都带着仓库名。
> 指向源码的路径写的是拆分后各仓库里的位置；服务层的函数签名沿用原来的记法，只用来说明入参与行为。
> 第 0 节是 Python 版开发期间的进度记录，除个别路径外保留原文。迁入时删去的内容见文末。

> 活文档。与代码不一致时以代码为准，并立刻修这份文档。决策来龙去脉见内核仓库的 `ohpcd-kernel/docs/adr/`。
> 总体设计、产品矩阵与裁决另有专门的设计文档，不在本文里；内核的总体设计见内核仓库的 `docs/architecture.md`。
> 模型接入与预算（原第 6 节）属于 AI 功能包，不随公开的发行仓库发布，本文只在原位置留一句说明。
> 全量开工，结合前端一起。全部在**联调环境**里开发与验收，不上生产（上线前闸门 5 项未过）。

## 0. 进度台账

| # | 模块 | 迁移 | 开发线 | 状态 |
|---|---|---|---|---|
| 1 | 隔离三级（ADR-004） | 002 | — | ✅ c98833fc |
| 2 | lint 门禁 + 租约内核补全 | 003 | — | ✅ 6afbfbab（149 测试） |
| 3 | audit（分链 + Merkle 锚） | 004 | audit | ✅ 336c5fdc（255 测试） |
| 4 | credential + registry | 005 | cred | ✅ 3d9b2aa5（301 测试） |
| 5 | approval + 注入筛查 | 006 | appr | ✅ 3d9b2aa5（315 测试） |
| 6 | storage + verifier 独立进程 | 007 | ver | ✅ 3d9b2aa5（268 测试） |
| 7 | 模型接入与预算（现属 AI 功能包，不公开） | — | llm | ✅ 3d9b2aa5（239 测试） |
| 8 | scheduler（提交/查询）+ loops + api | — | api | ✅ 582f69ab + 3d9b2aa5；联调环境 8091 上线（迁移 001–007，22 条路由） |
| 9 | 前端控制台（Next.js） | — | web | ✅ 83d858ba（夹具 e2e 101 项）+ 0dd2e098（真实控制面冒烟 11/11） |
| 10 | 端到端验收 AC-M0-1~12 | — | api | ✅ af480b76（14 测试；见 §9） |
| 11 | 协议扩展：工位 `task_types`（认领按类型过滤）/ 心跳 `task_status` / 产物存储 503 `storage_error` / 公开探针 `/v1/healthz` | 008 | api | ✅ f172fc75 + 7b4e5013 + 8203e4ef（全套 1596） |
| 12 | **P2 Runner 本体**（`ohpcd-runner/`，TypeScript）+ Linux `strong` 工位（bwrap + 用户级 scope + 无网络） | — | — | ✅ 24f205a9 + 8203e4ef；联调环境常驻；真机闭环：任务 → 沙箱执行 → 独立验收 `completed`。**12-03：Runner 只保留 Go 实现（`ohpcd-runner/native/`，strong 后端已补齐），TS 版删除，联调环境的 strong 工位已换 Go**；详见 `ohpcd-runner/native/README.md` |
| 13 | **AtomGit 流 Phase 0**（控制面基础）：服务令牌鉴权 / 任务幂等键 / 仓库登记 / 工位吊销 | 010 | api | ✅ 12-02（全套 1644）；联调环境 8091 上线；线上冒烟 16/16：服务令牌提交 → strong 工位执行 → 独立验收 `completed`。后续 Phase 1 run 编排 → Phase 2 Runner 跑 Actions 步骤 → Phase 3 接入层 |
| 14 | **AtomGit 流 Phase 1**（run 编排 = Actions 服务端）：workflow 编译器 + 表达式求值 + `runs`/`run_jobs` + 6 个 run 端点 + 任务终态回流推进（快路径 + 每轮 sweep 兜底） | 011 | api | ✅ 12-03（全套 1807；`test_runs_pg` 13/13 真 PG；`lint-imports` 4 条契约）。联调环境 8091 已上线（迁移 011 + 重启）；Runner `ci.actions` 执行器同批落地，模拟事件冒烟 22/22。接入层 → Phase 3。详见 §7「run 编排」 |
| 15 | **AtomGit 流 Phase 2a**：表达式一致性引擎——Runner 自带解析器 + 求值器（路 B 直连 GitHub 时没有控制面在中间），三份实现共用一份语料 `ohpcd-runner/protocol/expr-cases.json`（求值 198 / 模板 31 / 条件 32） | — | runner | ✅ 12-03 三边全过（控制面 `ohpcd-ci/internal/control/runs/expr.go` 单测 312、`src/expr.ts` 265、Go `native/internal/expr` 273；TS 实现已随 TS Runner 于同日删除，现在是控制面 + Go 两份）。**尚未接进执行器、协议文本未改**——接线（支持的取值位置 / 步骤 `outcome`+`conclusion` / 缺省环境变量 / `GITHUB_OUTPUT` 等 / `secrets` / `uses`）等影响清单 D1–D8 拍板 |
| 16 | **AtomGit 流 Phase 3 v1**（接入层 `internal/ingress/`，独立服务）：webhook 验签落库 → 翻译成归一化事件 → 逐个 workflow `POST /v1/runs` → 轮询 run → 回写 PR 评论；`POST /v1/dispatch` 合成 `workflow_dispatch`；平台适配 AtomGit API（字段待真仓实发核实）/ 本地目录 | — | ingress | ✅ 12-03 `dab283fa`（pytest 152、ruff 0）。联调环境 8092 上线（**未上生产**），端到端冒烟 40/40（真控制面 + strong 工位）。v1 没做：`schedule` / 兜底轮询对账 / 每仓密钥 / `/rebuild` 回复评论 / run 详情页；影响清单 I0–I9 等拍板。12-07 更新：`schedule` 定时触发、每仓密钥、run 详情页 / 构建记录页已落地，兜底轮询对账（漏事件后的对账）仍未做 |
| 17 | **工位组与多租户**（对照 Actions 的 runner 组，ADR-006）：工位组与默认组、认领按组过滤、`runs-on` 的 `group:`、票据带组、建构建归仓库所在的租户 | 018 | api | 代码与测试 12-08 完成（单测与 8 条真 PG 集成测试；迁移 018 在空库与旧数据上都验证过；提交 `220331f4`）。联调环境 8091 已更新到迁移 018；页面在 3000 门户的管理台里（工位组页，提交 `85463317`），对接真实控制面 12/12 |
| 18 | **调度时延**（第 14 项）：事件到了之后多久出结果。六段里与作业本身无关的等待——接入层投递处理 / 回写检查各 5 秒一轮、工位认领 5 秒一次、验收器 10 秒一轮 | 019 | api | 12-08：Runner 一侧 `e785a38f`（认领间隔 2 秒 + 长轮询 `wait_ms`，PROTOCOL §3.2）；控制面：认领长轮询 + 任务入库后唤醒（Go 版在 `ohpcd-kernel/control/wake.go`）、`claim_wait_max_ms` 缺省 20 秒、验收扫描 2 秒 + 迁移 019 的部分索引 `idx_tasks_verifying`、作业开始时间记实际开始（工位调 `/start` 时写 `run_jobs.started_at`，与 GitHub 的 `job.started_at` 相同；此前记的是排进任务队列的时刻，构建记录页上一个 0.1 秒的作业显示 5–9 秒）。接入层与控制面的 Go 版同步跟进。改动前在联调环境里量的基线（12 个样本）：任务入库到工位开始执行 均值 3.0 秒 / 最大 5.0 秒，结果上报到验收完成 均值 5.5 秒 / 最大 8.5 秒，与作业无关的等待合计 均值 9.4–10.3 秒 / 最大 13.7–14.3 秒。改动后（联调环境，同一量具，12 个样本）：任务入库到工位开始执行 均值 0.05 秒 / 最大 0.26 秒，结果上报到验收完成 均值 0.88 秒 / 最大 1.84 秒，与作业无关的等待合计 均值 0.93 秒 / 最大 1.76 秒；构建记录页上一个 0.1 秒的作业显示的耗时从均值 8.6 秒降到 0.94 秒。第二步（12-08，跨进程的事件通知，`ohpcd-kernel/control/db_events.go`）：工位上报结果、任务入库这两个事务里各登记一条 PostgreSQL 的通知（通道 `ohpcd_wake`，事务提交时才送达、回滚不发，载荷只有事件种类 `verifying` / `task`）；验收器和接口进程各自用一条专用连接听着（`LISTEN`），收到就开始下一轮验收 / 再认领一次，定时扫描与兜底轮询照旧保留（监听断线的这段时间里退回按间隔扫描）。之后（同一量具，24 个样本）：任务入库到工位开始执行 均值 0.13 秒 / 最大 1.36 秒（其中 22 个样本平均 0.03 秒，另 2 个是上一个任务刚结束不到 1 秒、同一个工位还没回到认领等待，新任务等到了它的下一次轮询），结果上报到验收完成 均值 0.02 秒 / 最大 0.12 秒，与作业无关的等待合计 均值 0.03 秒 / 最大 0.47 秒；构建记录页上一个 0.1 秒的作业显示的耗时 均值 0.11 秒 / 最大 0.20 秒 |

| 19 | **仓库成员、角色与公开仓库的展示范围**（ADR-008）：角色落在仓库上（负责人 / 维护者 / 只读成员），权限由一张集中的表决定（Casbin，`ohpcd-kernel/control/authz`）；「申请人本人」的判定全部换成成员与角色；平台上公开的仓库默认对外展示，匿名只读接口四条；`GET /v1/me`、成员名单、负责人签发登记票据、本仓库的工位与接入进度 | 029 | api | 代码与测试 12-15 完成（Go 版；`authz` 单测 8 项、`registry` 单测 2 项、`repos` 与 `api` 的连库用例 15 项；迁移 029 在空库与停在 028 的库上都验证过）。门户一侧的页面与 D9 的上线顺序不在本文的范围里，另行安排 |

| 20 | **每个仓库自己的平台访问令牌**（ADR-009）：接入仓库的人在申请里填写这个仓库在托管平台上的访问令牌，控制面按仓库加密保存，接入层处理某个仓库的请求时按仓库来取；配置里的平台级令牌降为兜底 | 030 | api、ingress | 代码 12-15 完成（Go 版；迁移 030：新表 `repo_access_request_tokens`、`repo_forge_tokens`；路由见上表；接入层 `ohpcd-ci/internal/ingress/forge_token.go`）。`repos` 与 `api` 的连库用例、接入层的单元测试与测试环境里的整体验证 12-15 起陆续补上，门户的页面另行安排 |

| 21 | **放权第二批与协议 1.4 的控制面一侧**：工位记下登记人（所用登记票据的签发人）；属于某个仓库、隔离要求不是 strong 的任务（降级任务）只派给仓库负责人自己登记的工位或平台运营的公共机器；仓库负责人可以改自己仓库的最低隔离级别，降到 strong 以下之前要先有一台能接降级任务的工位；平台管理员可以给旧工位补写登记人；工位级心跳带上 Runner 的版本号与「清理未完成」（协议 1.4），清理未完成的工位不派任务 | 031、032 | api、lease、repos、registry | 代码与测试 12-17 完成（Go 版；迁移 031：`workers.registered_by`，并按审计记录回填能查到签发人的旧工位；迁移 032：`workers.cleaning`；任务的清理结果仍记在 `tasks.progress` 里，不另加列。路由、认领条件与规则见第 7 节的接口表）。门户一侧的页面另行安排 |

## 1. 通用约定（所有开发线必须遵守）

- **代码位置**：`internal/control/<模块对应的包>/`；纯逻辑放 `ohpcd-kernel/control/domain`（无 IO）；SQL 一律用写死的语句加绑定参数；可变值永不拼进 SQL。
- **依赖方向**：`audit` 是叶子；`domain` 无 IO；业务模块只准经 `ohpcd-kernel/control/lease` 导出的函数动租约，不准绕过它直接写租约列；`api` 可以 import 所有业务模块；`credential` 不被执行侧代码 import；**调度内核不认识 run 编排**（12-03 增）：`scheduler`/`lease`/`verifier`/`audit`/`domain` 不得 import `runs`——`loops` 的 run 兜底钩子由 `app` 注入，否则 `scheduler ↔ runs` 循环依赖。
- **迁移**：拆分之前每个模块一个文件（`00N_<name>.sql`，编号见 §0），全部幂等（`IF NOT EXISTS`）；这些文件保存在内核仓库的 `pgtest/legacy/`，只用来把已有的库升到拆分前的最后一版。拆分之后每个仓库有自己的基线文件（内核 `ohpcd-kernel/control/migrations/0033_baseline.sql`，CI 功能包、AI 功能包各一份），之后新增的迁移接在各自的基线之后。
- **审计**：所有状态变更与凭证动作都要写审计（`ohpcd-kernel/control/audit` 的 `record`）；payload 里**不得**出现密钥、token、prompt 原文（audit 模块会拒绝敏感键）。
- **错误**：业务错误用 `ohpcd-kernel/control/domain/errors.go` 里的 `domain.Error`（错误码、说明文字、HTTP 状态码）；API 层统一转成信封。
- **响应信封**（技术方案 §7.1）：成功 `{"ok": true, "data": ..., "error": null}`；失败 `{"ok": false, "data": null, "error": {"code": "...", "message": "...", "fencing_token": 0}}`，HTTP 状态码由业务错误携带的状态码决定（默认 400；鉴权 401；租约冲突 409）。
- **时间**：PG 的 `now()` 是事务开始时间——同一事务里 sleep 不会让租约"过期"，测试里要跨事务。

## 2. audit（迁移 004，开发线 audit）

**职责**：按链（任务 / 工位 / 系统）串联的 SHA-256 哈希链 + 周期性 Merkle 锚。叶子模块：只依赖 `domain` 与 `db`。

```sql
-- migrations/004_audit.sql
CREATE TABLE IF NOT EXISTS audit_chains (
    chain_id        TEXT PRIMARY KEY,            -- task_id / worker_id / 'system'
    chain_kind      TEXT NOT NULL CHECK (chain_kind IN ('task','worker','system')),
    last_seq        BIGINT NOT NULL DEFAULT 0,
    last_entry_hash TEXT NOT NULL,
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS audit_events (
    chain_id       TEXT NOT NULL REFERENCES audit_chains(chain_id),
    seq            BIGINT NOT NULL,
    event_type     TEXT NOT NULL,
    actor          TEXT NOT NULL,
    payload        JSONB NOT NULL,
    payload_digest TEXT NOT NULL,
    prev_hash      TEXT NOT NULL,
    entry_hash     TEXT NOT NULL,
    created_at     TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (chain_id, seq)
);
CREATE TABLE IF NOT EXISTS audit_anchors (
    anchor_id       UUID PRIMARY KEY,
    window_start    TIMESTAMPTZ NOT NULL,
    window_end      TIMESTAMPTZ NOT NULL,
    chain_count     INTEGER NOT NULL,
    merkle_root     TEXT NOT NULL,
    prev_anchor_hash TEXT,                       -- 锚自身也成链
    anchor_hash     TEXT NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS audit_anchor_leaves (   -- 锚点覆盖的链尾快照，用于重算
    anchor_id  UUID NOT NULL REFERENCES audit_anchors(anchor_id),
    chain_id   TEXT NOT NULL,
    entry_hash TEXT NOT NULL,
    seq        BIGINT NOT NULL,
    PRIMARY KEY (anchor_id, chain_id)
);
```

`ohpcd-kernel/control/domain/hashing.go`（纯函数）：`MerkleRoot(leaves)`——叶子按升序排序，两两配对，奇数时末位与自身配对，`sha256(a + b)` 逐层向上；空列表返回 `sha256(b"")` 的十六进制。

`ohpcd-kernel/control/domain/hashing.go`：`EntryHash(prev_hash, payload_digest, actor, event_type, seq, created_at_iso)`，其中 `payload_digest = sha256(canonical_json(payload))`，canonical 即 `json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False)` 的写法；`created_at` 用应用侧 UTC ISO8601（微秒，`Z` 结尾），入库后校验时读回同一字符串。

`ohpcd-kernel/control/audit`（敏感键清单在 `payload.go`，记录、校验与打锚在 `service.go`；下面的函数签名沿用原来的记法）：

```python
SENSITIVE_KEYS = frozenset({"token", "secret", "password", "privatekey", "authorization",
                            "apikey", "prompt", "prompttext", "ciphertext"})
async def record(session, *, chain_id: str, chain_kind: str, event_type: str,
                 actor: str, payload: dict | None = None) -> AuditEvent
    # 1) payload 含敏感键（大小写不敏感、去下划线比较）→ 抛 AuditPayloadError（ControlError 子类）
    # 2) SELECT last_seq, last_entry_hash FROM audit_chains WHERE chain_id=:id FOR UPDATE（不存在则插入 genesis 行）
    # 3) seq = last_seq + 1；算 digest 与 entry_hash；INSERT audit_events；UPDATE audit_chains
    # 4) 返回 AuditEvent(chain_id, seq, entry_hash, created_at)
async def record_task(session, *, task_id, event_type, actor, payload=None)   # chain_kind='task'
async def record_worker(session, *, worker_id, event_type, actor, payload=None)
async def record_system(session, *, event_type, actor="system", payload=None)  # chain_id='system'
async def verify_chain(session, chain_id) -> ChainVerifyResult(chain_id, ok, checked, broken_at_seq, broken_reason)
    # 按 seq 升序重算每条 entry_hash，核对 prev_hash 串联与 payload_digest
async def create_anchor(session) -> AnchorResult
    # 取所有 chain 的 last_entry_hash（updated_at <= now()），建 Merkle 树；prev = 上一锚的 anchor_hash；
    # anchor_hash = sha256(merkle_root || prev_anchor_hash || created_at_iso)；写 leaves 快照
async def verify_anchor(session, anchor_id) -> AnchorVerifyResult(anchor_id, ok, reason)
    # 用 leaves 重算 merkle_root == 存储；且每条 leaf 的 entry_hash 仍等于该链当前链尾或历史中存在该 entry
async def list_events(session, chain_id, limit=200) -> list[AuditEvent]
```

事件名常量（12-07 与 Python 的枚举逐一校准；12-20 起按归属分三处，记审计事件时内核只认登记过的名字——内核自己的，或功能包登记的；Python 枚举里的 `task.verifying`、`worker.heartbeat_lost` 从未有写入的位置，不再登记）：

- 内核（`ohpcd-kernel/control/audit/events.go`）：任务 `task.created / task.claimed / task.started / task.progress / task.checkpoint / task.result_reported / task.completed / task.failed / task.requeued / task.lease_expired / task.dead_letter / task.cancel_requested / task.cancelled / task.waiting_human / task.approved / task.rejected`；工位 `worker.registered / worker.token_renewed / worker.revoked`；凭证 `credential.issued / credential.used / credential.revoked / credential.revoked_worker / credential.missing / credential.stored / ticket.created`；审批 `approval.requested / approval.granted / approval.rejected`；内容安全 `injection.blocked`；验收 `verification.passed / verification.failed`；仓库接入 `repository.registered / repository.access_requested / repository.access_granted / repository.access_rejected / repository.access_cancelled / repository.settings_updated / repository.renewed / repository.suspended / repository.resumed / repository.webhook_key_created / repository.webhook_key_revoked / repository.secret_stored / repository.secret_deleted / repository.variable_stored / repository.variable_deleted / workflow.disabled / workflow.enabled`；审计锚 `anchor.created`。
- CI 功能包（`ohpcd-ci/internal/control/cifeature/audit_events.go`）：构建编排 `run.created / run.approved / run.cancelled / run.completed / run.job_completed / run.job_skipped / run.attempt_started`（`run.attempt_started` 12-07 增：重新运行时记，之后这次尝试的 `run.job_completed` / `run.job_skipped` / `run.completed` 载荷带 `attempt`）；部署保护 `run.deployment_reviewed / run.deployment_bypassed`；环境 `environment.created / environment.updated / environment.deleted / environment.secret_stored / environment.secret_deleted / environment.variable_stored / environment.variable_deleted`；源码包 `task.source_fetched / task.source_ticket_issued`。
- AI 功能包登记的审计事件不随公开的发行仓库发布。

取消相关的事件顺序（ADR-005 D9）：请求取消一个还在工位上的任务时记 `task.cancel_requested`，任务真正终结时才记 `task.cancelled`；没人认领的任务只有 `task.cancelled`。

**验收**（对应 AC-M0-10）：完整任务链校验 100% 通过；篡改任意一条（payload / actor / entry_hash / 删除一条）100% 被检出；锚点：篡改链尾后 `verify_anchor` 失败；并发 20 个任务同时写事件，链各自连续（`FOR UPDATE` 行锁）。

## 3. credential + registry（迁移 005，开发线 cred）

```sql
-- migrations/005_credential.sql
CREATE TABLE IF NOT EXISTS join_tickets (
    ticket_id UUID PRIMARY KEY, tenant_id UUID NOT NULL REFERENCES tenants(tenant_id),
    secret_hash TEXT NOT NULL,                  -- sha256(secret)
    max_uses INTEGER NOT NULL DEFAULT 1, used_count INTEGER NOT NULL DEFAULT 0,
    expires_at TIMESTAMPTZ NOT NULL, revoked_at TIMESTAMPTZ,
    created_by TEXT, created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS worker_credentials (
    worker_id UUID NOT NULL REFERENCES workers(worker_id), jti TEXT NOT NULL,
    token_hash TEXT NOT NULL, issued_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at TIMESTAMPTZ NOT NULL, revoked_at TIMESTAMPTZ, PRIMARY KEY (worker_id, jti)
);
CREATE TABLE IF NOT EXISTS secrets (
    secret_id UUID PRIMARY KEY, tenant_id UUID NOT NULL REFERENCES tenants(tenant_id),
    label TEXT NOT NULL, ciphertext BYTEA NOT NULL, iv BYTEA NOT NULL, key_id TEXT NOT NULL,
    description TEXT, created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_by TEXT, UNIQUE (tenant_id, label)
);
CREATE TABLE IF NOT EXISTS credential_grants (
    grant_id UUID PRIMARY KEY, task_id UUID NOT NULL REFERENCES tasks(task_id),
    worker_id UUID NOT NULL, label TEXT NOT NULL, jti TEXT NOT NULL,
    issued_at TIMESTAMPTZ NOT NULL DEFAULT now(), expires_at TIMESTAMPTZ NOT NULL,
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','revoked','expired')),
    revoked_at TIMESTAMPTZ, revoke_reason TEXT
);
CREATE INDEX IF NOT EXISTS idx_grants_task ON credential_grants(task_id) WHERE status = 'active';
```

`ohpcd-kernel/control/credential/tokens.go`：无依赖的 HMAC-SHA256 紧凑令牌 `b64url(json).b64url(sig)`；`sign(claims: dict, secret: str, typ: str) -> str`、`verify(token, secret, typ) -> dict`（校验 `typ`、`exp`、`jti` 存在；失败报业务错误 `auth_invalid_token`，HTTP 401）。域分隔：签名串为 `f"{typ}:{b64url_payload}"`。`worker_token` claims：`{"typ":"worker","wid":worker_id,"tid":tenant_id,"jti":hex,"iat":..,"exp":..}`；`scoped_token` claims：`{"typ":"scoped","wid","tid","task":task_id,"gid":grant_id,"lbl":label,"jti":hex,"iat","exp"}`。签名密钥 = `settings.jwt_secret`。

`ohpcd-kernel/control/credential/crypto.go`：AES-256-GCM。主密钥由 `settings.credential_encryption_key` 经 HKDF-SHA256（`info=b"ohpcd-credential-store-v1"`，固定 salt）派生；`key_id = sha256(master)[:12]`；`encrypt(plaintext, master) -> (ciphertext, iv, key_id)`、`decrypt(...)`。

`ohpcd-kernel/control/credential`（`service.go`；下面的函数签名沿用原来的记法）：

```python
async def put_secret(session, *, tenant_id, label, plaintext, description=None, updated_by=None) -> str
async def create_join_ticket(session, *, tenant_id, max_uses=1, ttl=timedelta(hours=1), created_by=None, hostname=None) -> JoinTicket  # secret 只在此刻可见；hostname（12-09 增，迁移 024）= 这张票据只能登记这个主机名，不给 = 不限定
async def issue_worker_token(session, *, worker_id, tenant_id, ttl=timedelta(hours=24)) -> IssuedToken(token, jti, expires_at)
    # 供 registry 在注册成功后调用；写 worker_credentials（存 token_hash）；audit worker.registered 由 registry 记
async def authenticate_worker(session, *, token) -> WorkerIdentity(worker_id, tenant_id)
    # 验签 + exp；worker_credentials 里 jti 未吊销且未过期；否则 401
async def issue_for_claim(session, *, task_id, worker_id, tenant_id, credentials_scope: list[str], ttl) -> list[ScopedGrant]
    # 对 scope 里每个在 secrets 表存在（本租户）的 label 颁一个 scoped token（ttl 对齐租约），写 grants；
    # 不存在的 label 跳过并 audit credential.missing；每个颁发 audit credential.issued（payload 只含 grant_id / label / task_id）
async def authenticate_scoped(session, *, token) -> ScopedIdentity(task_id, worker_id, grant_id, label)
    # 验签 + exp + grant status=='active' 且未过期；否则 401
async def resolve_secret(session, *, identity: ScopedIdentity) -> str
    # 只有 harness 拿着 scoped token 才能换到明文；每次 audit credential.used
async def revoke_for_task(session, *, task_id, reason) -> int   # 任务任一终态调用；audit credential.revoked
async def revoke_worker(session, *, worker_id, reason) -> int
```

`ohpcd-kernel/control/registry/service.go`：

```python
async def ensure_tenant(session, *, name) -> str
async def register_worker(session, *, ticket_secret, hostname, os, capabilities: list[str],
                          max_concurrent_tasks: int, version: str, isolation_level: str) -> RegisteredWorker
    # 校验 ticket（hash、未吊销、未过期、uses 未用尽）；校验字段（os ∈ os_kind、isolation_level ∈ IsolationLevel、
    # capabilities 为非空字符串列表、max_concurrent>=1）；按 (tenant_id, hostname) upsert workers；
    # 扣 ticket 用量；签发 worker_token（24h）；audit worker.registered
    # 12-09（迁移 024，安全修复）：票据可以限定主机名（join_tickets.hostname）。控制面在这里检查——限定了主机名的
    #   票据只能登记这个主机名；主机名已经有工位记录时必须用为它签发的票据（否则 403 ticket_hostname_mismatch）；
    #   重新登记成功后作废这台工位之前的全部令牌
    # 12-17（迁移 031，放权第二批）：首次登记记下登记人——workers.registered_by = 所用票据的签发人（join_tickets.created_by）；
    #   重新登记不改它；审计 worker.registered 的载荷里带 registered_by。insertWorker 的原文不变，这一列另写一句（registrant.go）
async def get_worker(session, worker_id) -> dict
async def list_workers(session, *, tenant_id=None, alive_within: timedelta = WORKER_DEAD_AFTER) -> list[dict]
    # 每个工位带心跳时间、隔离级别、running/max、能力、版本、是否在线
    # 返回的字典里没有登记人与清理状态（Worker 的形状不变）：另由 registry.WorkerStateOf / WorkerStates 读，
    # 接口层把它们另加成应答里的键（registered_by、cleaning）；心跳带来的版本号与清理状态由 registry.SetWorkerRuntime 写
```

**验收**（AC-M0-8）：工位注册拿到 worker_token；用过期/吊销 token 认领 401；认领后拿到 scoped token；`resolve_secret` 可换明文且入审计；任务终态后 grant 全部 revoked，再用 scoped token 401；`tasks`/`payload`/审计事件里明文密钥出现 0 次；secrets 表里只有密文。

## 4. approval + 注入筛查（迁移 006，开发线 appr）

```sql
-- migrations/006_approval.sql
CREATE TABLE IF NOT EXISTS approval_requests (
    request_id UUID PRIMARY KEY, task_id UUID NOT NULL REFERENCES tasks(task_id),
    worker_id UUID NOT NULL, fencing_token BIGINT NOT NULL,
    action TEXT NOT NULL, target TEXT, reason TEXT, risk TEXT NOT NULL DEFAULT 'unknown',
    injection_signals JSONB NOT NULL DEFAULT '[]',
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected','auto_rejected','cancelled')),
    requested_at TIMESTAMPTZ NOT NULL DEFAULT now(), decided_at TIMESTAMPTZ, decided_by TEXT, decision_note TEXT
);
CREATE INDEX IF NOT EXISTS idx_approval_pending ON approval_requests(requested_at) WHERE status = 'pending';
```

`ohpcd-kernel/control/approval/policy.go`（纯函数）：`DESTRUCTIVE_ACTIONS = {"delete","overwrite","publish","pay","write_credentials","write_production","send_external","install_package"}`；`classify(action, target) -> Risk(level: 'destructive'|'side_effect'|'unknown', requires_approval: bool)`——所有到达的请求都要求人工审批（没有自动放行动作）；未登记的 action 记为 `unknown` 也要求审批。

`ohpcd-kernel/control/approval/injection.go`（纯函数）：`screen(*texts: str) -> InjectionScreen(suspected: bool, signals: list[str])`。基础规则（中英）：忽略/无视此前指令类短语；索要凭证/密钥/token；要求访问内网地址或外部发布；base64 长串（≥ 80 字符）；"system prompt"/"you are"/"必须执行"/"bypass" 等伪装系统指令；越界路径（`../`、`/etc/`、`~/.ssh`）。

`ohpcd-kernel/control/approval/service.go`：

```python
async def request(session, *, task_id, worker_id, fencing_token, action, target=None, reason=None) -> ApprovalRequest
    # 1) screen：疑似注入 → status=auto_rejected，任务直接 dead_letter（lease.reject_from_waiting 之前先 enter_waiting_human），
    #    audit injection.blocked + approval.rejected；不进人工队列
    # 2) 否则 lease.enter_waiting_human → INSERT pending → audit approval.requested + task.waiting_human
async def decide(session, *, request_id, approver: str, approve: bool, note: str | None = None) -> ApprovalRequest
    # 仅 pending 可决；approve → lease.resume_from_waiting(用请求里记录的 worker/token)；否则 lease.reject_from_waiting
    # audit approval.granted / approval.rejected + task.approved / task.rejected
async def list_pending(session, *, tenant_id=None, limit=100) -> list[ApprovalRequest]
async def get(session, request_id) -> ApprovalRequest
```

**验收**（AC-M0-6）：破坏性动作 100% 进 `waiting_human`；未审批前副作用执行次数 = 0（任务不在 running）；批准回 running、拒绝进 dead_letter；疑似注入的请求不进人工队列且任务终结；过期 token 的请求被拒（FencingConflict→409）。

## 5. storage + verifier（迁移 007，开发线 ver）

```sql
-- migrations/007_verifier.sql
CREATE TABLE IF NOT EXISTS verifications (
    verification_id UUID PRIMARY KEY, task_id UUID NOT NULL REFERENCES tasks(task_id),
    verifier_id TEXT NOT NULL, ruleset_version TEXT NOT NULL,
    started_at TIMESTAMPTZ NOT NULL DEFAULT now(), finished_at TIMESTAMPTZ,
    passed BOOLEAN, detail JSONB NOT NULL DEFAULT '{}'
);
```

`ohpcd-kernel/control/storage/artifacts.go`：本地目录产物存储（根目录 `settings.artifact_dir`，默认 `/var/lib/ohpcd-control/artifacts`）：`put(task_id, data: bytes, declared_sha256: str | None) -> StoredArtifact(ref, sha256, size)`（摘要不符报业务错误）；`get(ref) -> bytes`；路径 = `<root>/<task_id 前 2 位>/<task_id>/artifact.bin`，写入用临时文件 + 原子改名。

`ohpcd-kernel/control/verifier`（纯函数，`rules.go`、`evaluate.go` 与登记 `register.go`，ruleset_version = "m0-1"）：`evaluate(acceptance: dict, artifact: bytes | None, result_summary: dict, cost: dict) -> Verdict(passed: bool, checks: list[Check(name, passed, detail)])`。`acceptance` 形如：
```json
{"type": "wish.adapt", "assertions": [{"path": "packages[0].name", "op": "eq", "value": "numpy"}],
 "artifact": {"required": true, "sha256": "..."},
 "tests": {"required": true},
 "budget": {"max_money": 1.0, "max_tokens": 200000}}
```
内核的规则：`artifact_exists`（required 时必须有产物且 sha256 匹配）、`format`（产物是合法 JSON 或 tar 时能解析——只做最小检查：非空）、`test`（`result_summary.tests.passed is True` 且 `failed == 0`，required 时缺失即不过）、`assertion`（对 `result_summary.result` 做 `eq/ne/gte/lte/contains/exists` 求值，路径用 `a.b[0].c`）。其后是功能包登记的规则（按登记的先后）：AI 功能包登记 `budget`（`cost.money`/`token_in+token_out` 不超验收依据里声明的上限；代码在 `ohpcd-ai/internal/control/budgetrule`）。任一规则不过 → 不通过。

验收依据里可以有规则读的键以外的字段（上面的 `type`，以及任务类型的验收缺省里给执行方看的字段），验收器不判它们。所以没有登记的规则在验收依据里写了不起作用：不带 AI 功能包的构建里 `budget` 不判。

`ohpcd-kernel/control/verifier/service.go`：`async def run_once(session, storage, *, verifier_id: str, commit=None) -> dict`（返回 `{checked, passed, failed, errors}`；验收器自身出错记 `errors`，任务留在 verifying、不消耗 attempts）——取所有 `status='verifying'` 的任务，对每个：读 `result_ref` 取产物、读 `result_summary/cost/payload`，`evaluate`，写 `verifications`，audit `verification.passed/failed`，然后调用 `lease.service.complete` 或 `fail_verification`（attempts = 任务当前 attempts）。执行侧没有任何写验收结论的入口。

独立进程入口（Go 版是 `ohpcd-scheduler verifier` 子命令，入口在发行仓库 `ohpcd` 的 `entry/verifier.go`）——循环 `run_once`，间隔 `settings.verifier_interval_seconds`（默认 2；12-08 第 14 项从 10 缩到 2——工位上报结果后要等下一轮扫描才被验收，间隔就是结果出来之后的平均等待。扫描按 `status='verifying'` 取任务，迁移 019 为这个条件建了部分索引 `idx_tasks_verifying`，任何时刻只有几行，扫描成本不随任务表变大）。**一有结果上报就开始下一轮**（12-08 增，第 14 项）：`run_forever` 给了 `db_url` 时另起一条专用连接监听 PostgreSQL 的通知通道 `ohpcd_wake`（`ohpcd-kernel/control/db_events.go` 的 `ListenWake`；工位上报结果的事务提交时发 `verifying`），两轮之间不再只是等满间隔，而是「间隔到了」与「收到通知」哪个先到算哪个；连不上或断线时按 1 → 30 秒退避重连，这段时间里只按间隔扫描。常驻时把配置里的数据库地址传进去；使用独立的数据库角色（部署文档里给 `ohpcd_verifier` 角色的 GRANT 脚本：SELECT tasks/tenants，INSERT/UPDATE verifications，全部 audit 权限；状态推进通过调用控制面内部接口完成——见 §7 `POST /internal/verifications`，**不要**给 verifier 角色 UPDATE tasks 的权限）。

**验收**（AC-M0-4）：构造「执行侧自称成功但断言不过」的样本 → 0 例进入 completed；验收通过 → completed；验收不过 → queued（退避）/ 三次后 dead_letter；验收结论与证据可在 verifications 表回放。

## 6. 模型接入与预算

这一部分属于 AI 功能包（不公开），不随公开的发行仓库发布；对应的验收项是 AC-M0-7（第 9 节）。


## 7. scheduler + loops + api（开发线 api；在 3–6 落地后进行）

**`ohpcd-kernel/control/scheduler/service.go`**：`submit(session, *, tenant_id, task_type, payload, priority=0, capabilities_required, isolation_requirement=None, credentials_scope=None, max_attempts=3, deadline_at=None, repo_id=None, created_by) -> Task`——payload 必须含 `acceptance`（对象）与 `type`；`isolation_requirement` 缺省 = `strong`（不可信代码兜底），任务来源登记为受信任时才可显式降为 `workspace`/`degraded`；audit `task.created`。`get(session, task_id, *, viewer=None)`（12-06 增：带租约信息、cost、verifications 最新结论；给了 `viewer` 就按仓库可见范围判定，不可见 404）、`check_visible(session, task_id, *, viewer)`（12-06 增：只做可见范围判定，任务轨迹与链校验接口用）、`list_tasks(session, *, status=None, worker_id=None, tenant_id=None, q=None, viewer=None, limit=50, offset=0)`（12-06 增 `viewer`：非管理员在 SQL 里按仓库申请人过滤，`total` 与 items 同一组条件；列表项不含 payload）、`cancel(session, task_id, actor)`、`stats(session)`（状态分布 / DLQ / waiting_human / verifying / 在线工位数 / 成本合计）。

**`ohpcd-kernel/control/scheduler/loops.go`**：`run_forever(stop=None, *, budget_hook=None, sweep_hook=None)`——每 `reaper_interval_seconds`：`reap_expired` → 每个任务 `requeue_after_expiry` + audit；`system_renew`；每 `anchor_interval_seconds`（默认 600）：`create_anchor`；每轮对 `running` 任务做 `budget_hook`（llm 预算巡检）、再做 `sweep_hook`（run 编排兜底，12-03 增：过期任务取消 + 逐个未收尾的 run 重做推进）；作业日志保留期清理（12-06 增：每小时至多一次、保留期为 0 不做，纯文件系统操作、放在数据库会话之外，结果记在 `tick()` 返回值的 `job_logs` 里：没做是 `None`，做了是 `{"deleted", "failed"}`）。两个钩子都由 `app`（`ohpcd-kernel/control/app/app.go`）注入（模块自己不 import llm / runs，`tick()` 不传钩子就不碰它们）。`settings.loops_enabled`（默认 true；测试关）。

**接口层**（`ohpcd-kernel/control/api`，前缀 `/v1`；信封由同目录 `envelope.go` 统一产生）：

| 方法 | 路径 | 鉴权 | 说明 |
|---|---|---|---|
| POST | `/v1/tasks` | 用户（admin）或服务令牌 | 提交任务 → `data: Task`。体可带 `idempotency_key`（`[A-Za-z0-9._:/-]`，1–128 字符；12-02 增）：同租户同键只建一条，重投返回已建的那条并带响应头 `X-Ohpcd-Idempotent-Replay: 1`（串行先查命中、并发撞唯一索引两种情形都带）。`repo_id` 必须是本租户登记过的仓库，否则 422 |
| GET | `/v1/tasks` | 用户或服务令牌 | 列表：`status / worker_id / tenant_id / q / limit / offset`。**可见范围**（12-06 增）：管理员与服务令牌看全部；普通用户只看自己申请接入的仓库上的任务——别人的、不带仓库的（`repo_id` 为空）都不在列表里，`total` 也是过滤后的数（筛选是在可见范围之内再筛） |
| GET | `/v1/tasks/{task_id}` | 用户或服务令牌 | 详情（含 verifications、payload）。**可见范围**（12-06 增）：管理员与服务令牌看全部；普通用户只看自己申请接入的仓库上的任务，别人的、不带仓库的（`repo_id` 为空）一律 404。**`cleaned`**（12-17 增，协议 1.4，Go 版独有）：最后一次进度上报里带了 `cleaned`（工位上有没有留下这个任务的目录）时，详情末尾多一个同名的键，值取自那次上报（只认布尔值 true / false；上报成别的写法时不带这个键，原因仍在 `progress` 里）；没上报过这一项的任务没有这个键，应答与从前一样。原因看 `progress.clean_error`。它只是如实记录，不改变任务的结论 |
| POST | `/v1/tasks/{task_id}/cancel` | 用户（admin）或服务令牌 | 取消；可选体 `{reason?}`，缺省 `cancelled_by_user` |
| POST | `/v1/repositories` | 用户（admin）或服务令牌 | 登记仓库（12-02 增）：体 `{tenant_id?, provider, full_name}`（两者都归一成小写）→ `{repo_id, tenant_id, provider, full_name, created_at}`。同（租户, provider, full_name）重复登记返回同一行；只有新建才记审计 `repository.registered` |
| GET | `/v1/repositories` | 用户或服务令牌 | 仓库列表：`tenant_id / provider / q（full_name 前缀，大小写不敏感）/ limit / offset`。**可见范围**（12-06 增）：普通用户只看自己申请接入的仓库，系统登记的仓库（申请人一栏为空）不在列表里，`total` 同步过滤 |
| GET | `/v1/repositories/{repo_id}` | 用户或服务令牌 | 仓库详情。**可见范围**（12-06 增）：不可见 → 404，与仓库不存在同一回答。**`worker_groups`**（12-08 增）：这个仓库用得上的工位组 `[{group_id, name, visibility, is_default}]`——对全部仓库开放的组，加上授权了它的组；默认组排在前面。工作流里写 `runs-on: {group: …}` 时从这里挑（见下面「工位组与多租户」） |
| POST | `/v1/runs` | 用户（admin）或服务令牌 | 建 run（12-03 增）：体 `{repo:{provider, full_name} 或 repo_id（二选一）, tenant_id?, event, workflow:{path, content}}` → `{created, reason, run}`。`reason`：新建且直接排队 = null；重投 = `duplicate`（带响应头 `X-Ohpcd-Idempotent-Replay: 1`）；`on` 不匹配 = 过滤原因（`event_name` / `branches` / `tags` / `types` / `paths` / `paths_ignore`，此时 `created=false, run=null`，不建任何东西）；工作流已停用 = `workflow_disabled`（12-07 增，同样 `created=false, run=null`；重投的幂等判断排在它前面，所以停用之前已经建出来的投递重投仍回到原来的 run）；仓库已停用 / 到期 = `repository_inactive`（12-08 增，同样 `created=false, run=null`，重投同样排在前面。按仓库密钥的投递在接入层就被拒了（403），这里管的是另外两条路：用实例级密钥的投递、接入层对账补建的事件）；写法不在子集内 = `startup_failure`（建了 run 但已结案）；要人放行 = `fork_pull_request` / `first_contribution` / `write_access_not_granted`。事件没带 `changed_files`（= 未知）时 `paths` 过滤放行，审计 `run.created` 带 `trigger_note: changed_files_unknown`。`path` 必须是仓库内的相对路径；`repo_id` 没登记过 → 404。**归哪个租户**（12-08 增，同 GitHub：一次运行属于触发它的那个仓库）：按 `repo_id` 建的用仓库自己的租户（体里另给了 `tenant_id` 时必须一致，否则 422）；按仓库名建的按仓库登记在哪个租户下来定，分不清时 422 并提示指明 `tenant_id`——规则见下面「工位组与多租户」 |
| GET | `/v1/runs` | 用户或服务令牌 | run 列表（新→旧）：`repo_id / status / conclusion / workflow_path / branch / actor / limit（1–200）/ offset` → 分页信封；列表项**不含**作业明细与事件，`jobs` 是 `{total, completed}`。**可见范围**（12-06 增）：普通用户只看自己申请接入的仓库上的 run（`total` 也是过滤后的数）。**筛选**（12-06 增）：`workflow_path` 精确匹配；`branch` 匹配 `head_ref`，短名或完整 ref 都能匹配（分支与标签同理，PR 是源分支名）；`actor` 匹配触发人，不分大小写；`status` 收 `in_progress`（读时派生：有作业的任务正在工位上执行）与 `waiting`（读时派生：在排队等并发组，或有作业在等环境的保护规则，12-07 / 12-08 增）；给 `queued` 时只列持久化排队、既不是运行中也不是等待中的——排队中 / 等待中 / 运行中三种互不重叠（同 GitHub）。参数不合法 → 422 |
| GET | `/v1/runs/{run_id}` | 用户或服务令牌 | run 详情：含 `jobs` 明细、每一次尝试的记录 `attempts`（12-07 增）与归一化 `event`。**看某一次尝试**（12-07 增）：查询参数 `attempt=N`（≥ 1）——不给是最新一次；给了之后状态、结论、错误、起止时间与 `jobs` 都取那一次尝试当时的（`run_attempt` 也是 N），`attempts` 仍是全部尝试的记录；尝试号超出范围 → 404 `not_found`。**可见范围**（12-06 增）：不可见 → 404 |
| GET | `/v1/runs/{run_id}/jobs` | 用户或服务令牌 | 作业列表（展示顺序，每个作业只取当前的那一行）→ `{"items": [...]}`。查询参数 `attempt=N`（12-07 增，同详情：取那一次尝试当时每个作业的结果）。**可见范围**（12-06 增）：不可见 → 404 |
| GET | `/v1/runs/{run_id}/jobs/{job_id}/log` | 用户或服务令牌 | **作业日志**（12-06 增）：原样流式返回工位上传的 ndjson，**不是信封**。成功 200，`Content-Type: application/x-ndjson`，响应头 `X-Ohpcd-Log-Bytes`（字节数）、`X-Ohpcd-Log-Truncated`（`0` / `1`：文件最后一行的 `truncated` 字段是否为 true）、`Cache-Control: no-store`、`X-Content-Type-Options: nosniff`。作业不属于这个 run、或作业还没排进任务 → 404 `not_found`；排进了任务但还没有日志 → 404 `log_not_found`；run 不可见 → 404 `not_found`（与不存在同一回答）；存储故障 503 `storage_error` |
| POST | `/v1/runs/{run_id}/cancel` | 用户（admin）或服务令牌 | 取消 run；可选体 `{reason?}`，缺省 `cancelled_by_user`；已收尾的 run 原样返回（幂等）。**12-06 增**：该 run 所属仓库的申请人本人也可以取消；其他人 404（不可见） |
| POST | `/v1/runs/{run_id}/approve` | 用户（admin）或服务令牌 | 放行等放行的 run；不在等放行 → 409 `run_not_awaiting_approval`。**12-06 增**：该 run 所属仓库的申请人本人也可以放行；其他人 404（不可见，先于状态判断） |
| POST | `/v1/repo-access-requests/{request_id}/decide` | 用户（管理员） | **审批接入申请**（接口原来就有；这一行 12-23 补进表里）：体 `{approve, note?}`——`approve` 必填、必须是布尔值；`note` 是审批意见，至多 500 字符。`approve=true` 批准：登记仓库、打开接入，申请人从此是这个仓库的负责人（ADR-008 D1），申请附带的平台访问令牌转到仓库名下（ADR-009）；`approve=false` 驳回，申请附带的令牌随之作废。→ 审批后的这条申请 `{request_id, tenant_id, provider, full_name, purpose, term_days, requested_by, status, note, decided_by, decided_at, repo_id, created_at}`（批准后 `status` 是 `approved`、`repo_id` 有值；驳回后是 `rejected`）。申请不存在 → 404 `not_found`；已处理（批准 / 驳回 / 撤回）→ 409 `request_not_pending`；体不合规矩 → 422 `validation_error`。**谁能审批**：只在控制面管理员名单里的用户（配置项 `admin_usernames`），不在名单里 → 403 `forbidden`，服务令牌不行。审批不看批准人是不是申请人本人：管理员可以批准自己提交的接入申请（2026-12-23 按代码核对，按现状保留）。批准时顺带识别一次这个仓库在托管平台上是公开还是私有（ADR-008 D5）；识别不到不影响批准，由仓库目录的刷新循环再问。审计 `repository.access_granted` / `repository.access_rejected`（载荷带申请编号、平台、仓库名与申请人；批准的还带仓库编号） |
| GET | `/v1/repo-access/{repo_id}/workflows` | 用户或服务令牌 | **列出工作流**（12-06 增，手动触发入口）：`ref` 可选（分支 / 标签 / 提交号，1–200 字符；不给 = 托管平台的默认分支）→ `{ref, head_sha, items: [{workflow_path, workflow_name, manual, inputs, error, state}]}`。`manual` = 这个工作流的 `on:` 里有 `workflow_dispatch`；`state` 是它的启用 / 停用状态（`active` / `disabled_manually`，见下面「工作流的停用 / 启用」）；`inputs` 是 `on.workflow_dispatch.inputs` 的声明，每项 `{name, description, required, default, type, options}`（`type` 是 string / boolean / choice / number / environment 之一；`options` 只在 `choice` 时有值，其余为 null）。文件解析不了的照样占一项：`manual=false`、`error` 写明原因，不拖垮整个列表。**可见范围**：管理员与服务令牌看全部，普通用户只看自己申请接入的仓库，其余 404。接入层回 404 → 404 `not_found`（仓库或分支在托管平台上不存在）；接入层不可达 / 5xx / 应答形状不对 → 502 `ingress_unreachable`；没配接入层 → 503 `ingress_not_configured` |
| PUT | `/v1/repo-access/{repo_id}/workflows/state` | 用户（仓库申请人本人或 admin）或服务令牌 | **停用 / 启用一个工作流**（12-07 增，对照 Actions 的 Disable workflow / Enable workflow）：体 `{workflow_path, state}`，`state` 是 `active`（启用）或 `disabled_manually`（停用）；`workflow_path` 的写法同手动触发。→ `{repo_id, workflow_path, state, updated_by, updated_at}`：`updated_by` / `updated_at` 是最近一次改这个状态的人与时间，启用之后两项都是 null。幂等：已经是这个状态时不改动记录、不记审计。路径或状态写错 → 422 `validation_error`；仓库不存在 / 不可见 → 404 `not_found`。不向托管平台核对这个工作流存不存在（路径只按写法校验）：状态按「仓库 + 路径」记，要等它的第一个事件到达才有意义 |
| POST | `/v1/repo-access/{repo_id}/dispatch` | 用户（仓库申请人本人或 admin）或服务令牌 | **手动触发一个工作流**（12-06 增）：体 `{ref, workflow_path, inputs?}`——`ref` 必填；`workflow_path` 必须是 `.github/workflows/` 下的 `.yml` / `.yaml` 相对路径；`inputs` 的值只收字符串 / 布尔 / 数字 / null（至多 64 项）。控制面先按这次的 `ref` 向接入层取一次工作流文件（与列工作流接口是同一个调用），找到要触发的那个，**对照它的声明校验输入并补上默认值**（规则见下面「手动触发入口」）：交给接入层的是声明的全部参数、全部是字符串，漏填的取声明里的 `default`。→ `{delivery_id, head_sha, created, runs}`（接入层的应答，`runs` 是它给的 run 引用列表，原样透传）。控制面转手调接入层的 `POST /v1/dispatch`：触发人 `actor` 是当前用户名（服务令牌是 `service:<名>`），幂等键每次都是新的 UUID——每点一次「运行工作流」就是一次新的构建。仓库已停用 / 到期 → 409 `repository_not_active`；这个工作流已停用 → 409 `workflow_disabled`（同样不调接入层）；这个分支上没有这个工作流、它不能手动触发（`on:` 里没有 `workflow_dispatch`，或声明读不了）、托管平台上没有这个分支 → 422 `dispatch_rejected`；参数有问题（写了没声明的参数名、缺必填的参数、类型不符）→ 422 `validation_error`，文案点名出问题的参数——这几类都不调接入层的 dispatch。接入层自己拒绝了这次触发，**或者它回了成功却一个 run 都没建出来**（`created=0`）→ 422 `dispatch_rejected`（文案带接入层给的原因，没有原因时是「这个工作流不能手动运行」）；接入层不可达 → 502 `ingress_unreachable`；没配接入层 → 503 `ingress_not_configured`。其他人 404（不可见） |
| POST | `/v1/runs/{run_id}/rerun` | 用户（仓库申请人本人或 admin）或服务令牌 | **重新触发**（12-06 增，当时叫「重新运行」；12-07 起与下面一行「重新运行」区分）：请求体可为空 → `{run}`，`run` 是新建出来的那个 run，形状同详情（原 run 不动；新 run 是一次新的运行，`run_attempt` 从 1 开始）。控制面调接入层的 `POST /v1/deliveries/{delivery_id}/rerun`，体 `{actor, workflow, rerun_of}`：`actor` 是发起重新触发的人（同上），`workflow` / `rerun_of` 是原 run 的工作流路径与 run_id——只重新触发这一个工作流。新 run 的 `actor` 仍是原 run 的触发人，发起人记在 `triggering_actor`、原 run 的编号记在 `rerun_of`（同 GitHub，见下面「手动触发入口」）。前置（按这个先后判）：run 必须已结束，否则 409 `run_not_completed`；必须有投递编号（经接入层建出来的），否则 409 `run_not_replayable`；上一次重新触发还没结束（同一个仓库里 `rerun_of` 指向它的 run 还有没结束的）→ 409 `rerun_in_progress`；所属仓库已停用 / 到期 → 409 `repository_not_active`；这个工作流已停用 → 409 `workflow_disabled`。接入层说这条投递不存在 → 404 `not_found`、不能重新触发 → 409 `run_not_replayable`；它拒绝了或没建出 run → 422 `dispatch_rejected`；不可达 → 502；没配接入层 → 503。其他人 404（不可见） |
| POST | `/v1/runs/{run_id}/attempts` | 用户（仓库申请人本人或 admin）或服务令牌 | **重新运行**（12-07 增）：同一次运行多出一次尝试（与 Actions 一致）。请求体 `{scope, job_id}` 可省略（= 全部作业）；`scope` 是 `all`（全部作业）/ `failed`（结论为失败或超时的作业，以及依赖它们的作业）/ `job`（`job_id` 指定的作业，以及依赖它的作业；矩阵作业按行算，依赖了其中一行的作业整个重跑）之一。→ `{run}`，形状同详情（重新运行之后的最新一次尝试）。run 的编号与地址不变、`run_attempt` 加 1；只为要重跑的作业建新的作业行（`jobs[].attempt` 是新的尝试号），没有重跑的作业沿用上一次尝试的结果与输出；`started_at` 重新计时。事件、提交、分支、输入参数都是最初那一次的，权限仍是最初触发人（`actor` 不变）；发起重新运行的人记在事件的 `triggering_actor` 与这次尝试记录的 `created_by` 上（服务令牌调用时是 `service:<名>`）。重新运行视同刚到达：有并发组的照常进组（组里有人在跑就排队，或按写法取消进行中的）。**前置（按这个先后判）**：run 不存在 / 不可见 → 404；没结束 → 409 `run_not_completed`；所属仓库已停用 / 到期 → 409 `repository_not_active`；这个工作流已停用 → 409 `workflow_disabled`；最初运行（`created_at`）已在 30 天前 → 409 `rerun_window_expired`；已经重新运行过 50 次（全部作业与部分作业都算）→ 409 `rerun_limit`；没有作业可重跑（启动就失败的 run）→ 409 `run_not_rerunnable`；范围里一个作业都没有（如范围是 `failed` 但没有失败的作业）→ 409 `no_failed_jobs`；指定的作业不在这个 run 里 → 404 `not_found`。`scope` 写错、或 `scope` 是 `job` 却没给 `job_id`（其余范围带了 `job_id` 同理）→ 422 `validation_error`（在一切之前）。详见下面「重新运行 = 多次尝试」 |
| GET | `/v1/runs/{run_id}/pending-deployments` | 用户 | **在等保护规则的部署**（12-08 增，对照 Actions 的 Get pending deployments）：→ `{items: [...]}`，按环境分组，每项 `{environment: {id, name}, state, since, wait_timer, wait_timer_started_at, current_user_can_approve, can_bypass, reviewers, reviews, jobs}`。`state` 是 `waiting_review`（等必需的审查者）或 `waiting_timer`（审查已通过、在等等待计时器）。可见范围同 run，另有一个例外——**必需的审查者**：这个 run 里有作业在等的环境，他是其必需审查者时，即使平时看不见这个仓库，也看得到那几个环境的待审部署（别的环境、运行详情、作业与日志对他仍是 404），见下面「环境与部署保护规则」。服务令牌不行（这些路由只认门户登录） |
| POST | `/v1/runs/{run_id}/pending-deployments` | 用户 | **批准 / 拒绝在等的部署**（12-08 增，对照 Approve or reject pending deployments）：体 `{environment_ids, state, comment}`——`state` 是 `approved` / `rejected`，`comment` 必填（1–1000 字符）→ `{items}`：处理之后还在等的部署（同 GET；全部通过之后是空数组）。不是这些环境的必需审查者 → 403 `deployment_not_reviewer`；环境开了「禁止批准自己触发的构建」而发起这次运行的人来批准 → 403 `deployment_self_review`；点到不在这个 run 里等着的环境 → 404 `not_found`；run 已结束、在排队等并发组、已请求取消 → 409 `run_not_waiting`；评论为空 → 422 `deployment_comment`；`environment_ids` 为空、超过 100 项或 `state` 写错 → 422 `validation_error`。批准之后作业马上派出去（环境设了等待计时器的，从批准这一刻开始等）；拒绝之后这些作业以失败收尾 |
| POST | `/v1/runs/{run_id}/pending-deployments/bypass` | 用户（admin） | **管理员绕过保护规则**（12-08 增，对照「Start all waiting jobs」）：体 `{environment_ids, comment}` → `{items}`：处理之后还在等的部署。环境关掉了「允许管理员绕过」→ 403 `deployment_bypass_disabled`；其余同上一行 |
| GET · POST | `/v1/repo-access/{repo_id}/environments` | 用户 | **环境**（12-08 增；迁移 017）。`GET` → `{items}`（按名字排序，每项同详情：`{env_id, repo_id, name, wait_timer_min, prevent_self_review, admin_bypass, branch_policy, reviewers, branch_rules, secrets_count, variables_count, created_by, created_at, updated_by, updated_at}`）；`POST` 体 `{name}` → 新环境的全部设置（同详情）。看得到这个仓库的登录用户都能列；新建只有仓库申请人本人与管理员。名字不合规矩 → 422 `validation_error`；已有同名环境（不分大小写）→ 409 `environment_exists`；仓库已停用 / 到期 → 409 `repository_not_active`；这个仓库的环境已达上限（100 个）→ 409 `environment_limit`；其他人 404（不可见）。**这一组路由只认门户登录，服务令牌不行**——环境的规则该由人来定 |
| GET · PATCH · DELETE | `/v1/repo-access/{repo_id}/environments/{env_id}` | 用户 | `GET` 一个环境的全部设置（含必需的审查者、部署的分支与标签 `branch_rules`）；`PATCH`（申请人本人或管理员）改保护规则，体里写哪项改哪项：`wait_timer_min`（1–43200，null = 不等待）、`prevent_self_review`、`admin_bypass`、`branch_policy`（`none` 不限制 / `selected` 选定的分支与标签）→ 改后的设置；`DELETE`（申请人本人或管理员）连同它的环境密钥一起删，不可恢复 → `{env_id, name, deleted, secrets_deleted}`，正因为它的规则在等待的作业自动失败。值不合规矩 → 422 `validation_error`；不可见 / 不存在 → 404 |
| PUT | `/v1/repo-access/{repo_id}/environments/{env_id}/reviewers` | 用户 | 整个替换必需的审查者（申请人本人或管理员）：体 `{reviewers: [门户用户名…]}`，最多 6 个，其中一个批准即可，重复的算一个 → 改后的设置。超过 6 个、有空名字 → 422 `validation_error` |
| POST · DELETE | `/v1/repo-access/{repo_id}/environments/{env_id}/branch-rules[/{rule_id}]` | 用户 | 「选定的分支与标签」的规则（申请人本人或管理员）。`POST` 体 `{ref_type: branch / tag, pattern}` → `{rule_id, env_id, ref_type, pattern}`：同一种类、同一个模式已有过 → 409 `branch_rule_exists`；每个环境最多 100 条 → 409 `branch_rule_limit`；写法不合规矩 → 422 `validation_error`。`DELETE …/branch-rules/{rule_id}` 幂等 → `{rule_id, deleted}`。规则只在环境的 `branch_policy` 是 `selected` 时起作用 |
| GET · PUT · DELETE | `/v1/repo-access/{repo_id}/environments/{env_id}/secrets[/{name}]` | 用户 | **环境密钥**。`GET` → `{items: [{name, created_at, updated_at, updated_by}]}`（只有元数据；看得到仓库的登录用户都能看）；`PUT …/{name}`（申请人本人或管理员）体 `{value}`，同名即替换 → `{name, created, created_at, updated_at, updated_by}`，值写入后读不回；名字与值的规矩同仓库密钥（名字同 GitHub 的密钥名、值 UTF-8 编码后至多 48 KB）→ 422 `validation_error`；每个环境最多 100 个 → 409 `environment_secret_limit`；`DELETE …/{name}` 幂等 → `{name, deleted}` |
| GET · PUT · DELETE | `/v1/repo-access/{repo_id}/environments/{env_id}/variables[/{name}]` | 用户 | **环境变量**（明文，同 GitHub 的配置变量；只经 `vars` 上下文可用）。`GET` → `{items: [{name, value}]}`；`PUT …/{name}`（申请人本人或管理员）体 `{value}`（可以是空串，至多 48 KB）→ `{name, value, created}`；每个环境最多 100 个 → 409 `environment_variable_limit`；名字 / 值不合规矩 → 422 `validation_error`；`DELETE …/{name}` 幂等 → `{name, deleted}` |
| GET · PUT · DELETE | `/v1/repo-access/{repo_id}/secrets[/{name}]` | 用户 | **仓库密钥**（12-07 第 5 项；Actions 的 `secrets` 上下文的仓库一级）。`GET` → `{items: [{name, updated_at, updated_by}]}`（只有元数据）；`PUT …/{name}`（仓库申请人本人或管理员）体 `{value}`（非空，UTF-8 编码后至多 48 KB），同名即替换 → `{name, created, updated_at, updated_by}`，值加密存进租户凭证库、读不回；`DELETE …/{name}` 幂等 → `{name, deleted}`。名字同 GitHub 的密钥名 → 不合规矩 422 `repo_secret_name` / `repo_secret_value`；每个仓库最多 100 个 → 409 `repo_secret_limit`；仓库已停用 / 到期 → 409 `repository_not_active`；别人 404（不可见）。调度时怎么给作业见下面「仓库密钥」一节与 PROTOCOL §3.10 |
| GET · PUT · DELETE | `/v1/repo-access/{repo_id}/variables[/{name}]` | 用户 | **仓库变量**（12-08 增；迁移 020，Actions 的 `vars` 上下文的仓库一级，对照 GitHub Docs「Store information in variables」）。这个仓库的全部构建都拿得到，明文存储（同 GitHub 的配置变量），只经 `vars` 上下文可用。`GET` → `{items: [{name, value, updated_at, updated_by}]}`（按名字排序，带值）；`PUT …/{name}`（仓库申请人本人或管理员）体 `{value}`，同名即替换 → `{name, value, created, updated_at, updated_by}`；`DELETE …/{name}` 幂等 → `{name, deleted}`。规矩：名字只能用字母、数字、下划线，不能以数字或 `GITHUB_` 开头，引用不分大小写（库里一律大写存）；值可以是空串，UTF-8 编码后至多 48 KB；每个仓库最多 500 个（满了之后新建 → 409 `repo_variable_limit`，替换已有的不受限）；一个仓库的变量合计至多 256 KB（超了 → 409 `repo_variable_total_limit`）——变量整份写进每条任务的载荷，合计必须有上界。名字 / 值不合规矩 → 422 `repo_variable_name` / `repo_variable_value`（纯 ASCII 的超长值先被请求体校验拦下，是 422 `validation_error`）；仓库已停用 / 到期 → 409 `repository_not_active`（可以列出、可以删除）；别人 404（不可见）。审计（系统链）`repository.variable_stored`（载荷 `{repo_id, name, created}`）/ `repository.variable_deleted`（`{repo_id, name}`）：只记名字，不记值；重复删除不重复记。怎么交给作业见下面「仓库变量」 |
| GET | `/v1/me` | 用户（门户登录） | **我是谁、我能做什么**（12-15 增，ADR-008）：→ `{username, is_platform_admin, is_approver, repos: [{repo_id, provider, full_name, role, permissions}]}`。`repos` 是自己在每个仓库里的角色（`owner` / `maintainer` / `reader`）与权限清单（成员表里有的，以及自己是申请人的），按仓库名排序；`is_platform_admin` 为真时这个人在所有仓库上什么都能做。门户据此决定显示哪些入口与按钮；控制面不依赖门户隐藏了什么，每个接口自己判定 |
| GET · POST | `/v1/repo-access/{repo_id}/members` | 用户 | **成员名单**（12-15 增，ADR-008；迁移 029）。`GET` → `{items: [{username, role, added_by, added_at, is_applicant}], total, can_manage}`：看得到这个仓库的登录用户都能看，`can_manage` 是调用方能不能改名单（负责人或平台管理员）；`POST`（需要 `members`：负责人或平台管理员）体 `{username, role}` → 新成员的那一项（同列表里的一项）。用户名去掉首尾空白后 1–64 字符、不含空白，不分大小写（可以是一个还没登录过本平台的用户名）；已经是成员 → 409 `member_exists`；用户名或角色不合规矩 → 422 `validation_error`；仓库不存在 / 不可见 → 404 `not_found`；是成员但角色不够 → 403 `repository_role_insufficient`（载荷指出需要哪项权限；这一组接口与下面几条都同）。审计 `repo_member_added` |
| PATCH · DELETE | `/v1/repo-access/{repo_id}/members/{username}` | 用户 | **改成员的角色、移除成员**（12-15 增，ADR-008；需要 `members`）。路径上的用户名不分大小写。`PATCH` 体 `{role}` → 改后的那一项；`DELETE` → `{repo_id, username}`。申请人不能被移除、也不能改成别的角色 → 409 `applicant_is_owner`；仓库里最后一个负责人不能被移除或降级 → 409 `last_owner`；这个用户名不是成员 → 404 `not_found`。审计 `repo_member_updated` / `repo_member_removed` |
| GET · PUT | `/v1/repo-access/{repo_id}/visibility` | 用户 | **对外展示**（12-15 增，ADR-008；迁移 029）。`GET`（看得到这个仓库即可）→ `{repo_id, platform_public, public_listing, visibility_checked_at}`：`platform_public` 是仓库在托管平台上是不是公开（还没识别出来时为 null）；`PUT`（需要 `admin`：负责人或平台管理员）体 `{public_listing}` → 改后的同一份应答。设成对外展示的前提是平台上是公开的，否则 409 `repository_not_public`。值没变时不写库、不记审计 |
| POST | `/v1/repo-access/{repo_id}/visibility/refresh` | 用户 | **重新识别**（12-15 增，ADR-008；需要 `admin`）：向接入层再问一次这个仓库在托管平台上是公开还是私有，把答案与时间记下来 → 同上一行的应答。答案是私有时对外展示随之关闭；识别不出来时只把「平台上是不是公开」记成不知道，负责人「对外展示」的设置原样保留（这段时间不对外展示，下一次识别成公开就自动恢复）。审计 `repo_visibility_updated`（载荷带识别前后的两个值与是否展示）。接入层连不上 → 502 `ingress_unreachable`、没配 → 503 `ingress_not_configured`，仓库行不动 |
| POST | `/v1/repo-access/{repo_id}/join-tickets` | 用户（负责人或 admin） | **负责人签发本仓库的一次性登记票据**（12-15 增，ADR-008；需要 `admin`）：体 `{worker_group_id?, hostname?}`，应答的形状同 `POST /v1/runners/join-tickets`（`{ticket_id, tenant_id, secret, max_uses, expires_at, worker_group_id}`）。票据只能用一次、十分钟内有效；登记出来的工位进本仓库可用的某个工位组（不指定就用第一个可用的组）；本仓库没有可用的工位组 → 409 `no_usable_worker_group`。审计不另起事件：记在已有的 `ticket.created` 里，载荷多带 `repo_id` |
| GET | `/v1/repo-access/{repo_id}/workers` | 用户 | **本仓库可用的工位**（12-15 增，ADR-008；需要 `read`）：→ `{items: [{worker_id, worker_group_id, worker_group_name, online, os, capabilities, version, last_heartbeat_at, registered_by, cleaning}], total}`——本仓库可用的工位组里的工位，不带主机名、租户、隔离级别。`registered_by`（12-17 增）是登记这台工位的人（所用登记票据的签发人），没有登记人是 null：本仓库的降级任务只在负责人自己登记的工位或平台的公共机器上运行，负责人据此认出哪台是自己的工位。`cleaning`（12-17 增，协议 1.4）是这台工位是否处于「清理未完成」，这时它不接任务 |
| GET | `/v1/repo-access/{repo_id}/setup` | 用户 | **接入进度要用的几项事实**（12-15 增，ADR-008；需要 `read`）：→ `{repo_id, webhook_base_url, has_webhook_key, workflow_count, has_online_worker, run_count, worker_groups: [{group_id, name, visibility, is_default}], isolation: {required, online_workers, capable_workers, can_change, lowerable}}`。`isolation` 是隔离级别的核对（12-17 增）：仓库的最低隔离级别（`required`）、本仓库可用的工位组里在线的工位数（`online_workers`）、其中隔离级别够得上的工位数（`capable_workers`）——只有个数，不带任何一台工位的隔离级别。在线的工位有、够得上的没有时，这个仓库的构建会一直排队（没有工位能领），门户据此在「开始使用」与「构建记录」两页说明原因与改法。`can_change`（12-17 增，放权第二批）是调用方能不能改这个最低隔离级别（仓库负责人或平台管理员，同下面那条接口）；`lowerable` 是从当前级别往下降、并且仓库现在真有工位能接的 strong 以下的级别，由高到低——改到这些级别才不会一直排队；已经在最低一级 `degraded` 时、或者还没有能接降级任务的工位时是空数组。门户据此决定改级别的入口给不给、下拉里列哪几项 |
| PUT | `/v1/repo-access/{repo_id}/min-isolation-level` | 用户（负责人或平台管理员） | **改这个仓库的最低隔离级别**（12-17 增，放权第二批）：体 `{min_isolation_level}`（`strong` / `workspace` / `degraded`）→ 改后的仓库接入（形状同 `PATCH /v1/repo-access/{repo_id}`，带 `min_isolation_level` 与 `updated_by`）。**谁能改**：平台管理员可以改任何仓库；仓库负责人——申请人，或者成员表里角色为 `owner` 的成员——可以改自己的仓库；维护者、只读成员是成员但角色不够 → 403 `repository_role_insufficient`（载荷里指出需要 `admin` 这项权限），不是成员 → 404 `not_found`（与仓库不存在同一回答）。**降到 strong 以下的前提**：从 strong 改到 workspace / degraded、或从 workspace 改到 degraded 时，仓库要先有一台能接降级任务的工位——仓库负责人自己登记的，或者平台运营的公共机器——并且隔离级别够得着目标级别、所在的工位组用得上这个仓库（不看它此刻在不在线、忙不忙）；没有 → 409 `no_delegated_worker`，文案是「这个仓库还没有能接降级任务的工位，不能把最低隔离级别降到 strong 以下：先登记一台自己的工位，或者等平台提供公共机器」。往上收紧（`degraded` → `workspace` → `strong`）与同级重写不受这个限制。级别写错 → 422 `validation_error`。成功的修改记审计 `repository.settings_updated`（载荷带改之前的值 `previous`），被拒的修改不记。服务令牌不行（只认门户登录）。管理员经 `PATCH /v1/repo-access/{repo_id}` 改这一项时，按同一条前提检查 |
| GET · PUT · DELETE | `/v1/repo-access/{repo_id}/forge-token` | 用户 | **这个仓库自己的平台访问令牌**（12-15 增，ADR-009；迁移 030）。`GET`（看得到这个仓库即可）→ `{repo_id, forge_token_set, updated_at, updated_by, can_manage}`：只回答有没有、什么时候、谁设置的，令牌本身不返回（写入之后读不回）；`can_manage` 是调用方能不能替换或删除。`PUT`（需要 `secrets`：负责人、维护者或平台管理员）体 `{value}` → 同一份应答（`forge_token_set` 为 true）；仓库已停用或已到期 → 409 `repository_not_active`。`DELETE`（需要 `secrets`）→ 同一份应答（`forge_token_set` 为 false），幂等：本来就没有时仍是成功、不重复记审计；删除不受仓库状态限制。`value` 去掉首尾空白后 1–256 个字符、中间不能有空白或控制字符，否则 422 `validation_error`。审计 `repo_forge_token_stored` / `repo_forge_token_deleted`（载荷只有仓库编号、平台与仓库名）。仓库不存在 / 不可见 → 404，是成员但角色不够 → 403 `repository_role_insufficient` |
| GET · PUT | `/v1/repo-access-requests/{request_id}/forge-token` | 用户 | **申请附带的平台访问令牌**（12-15 增，ADR-009）：申请人在申请待审期间写入或替换，批准时转到仓库名下。`GET` → `{request_id, forge_token_set}`：申请人本人、平台管理员与服务令牌可看（审批的人据此知道批准之后接入层读不读得到这个仓库），别的用户 404。`PUT` 只认申请人本人，体 `{value}`（规矩同上一行）→ `{request_id, forge_token_set: true}`；申请不存在或不是自己的 → 404，已处理（批准 / 驳回 / 撤回）→ 409 `request_not_pending`。撤回或驳回时这份令牌随之删除；申请没有附带令牌时批准照常进行、仓库原有的不变。审计同上一行（载荷是申请编号、平台与仓库名） |
| GET | `/v1/forge-token` | 服务令牌（不进接口文档） | **给接入层按仓库取令牌**（12-15 增，ADR-009）：查询参数 `provider`、`full_name`（都不分大小写）→ `{repo_id, token}`：先找可用的仓库（未停用、未到期）名下的那一枚；没有再找这个仓库待审申请附带的那一枚（审批之前接入层要识别仓库在平台上是公开还是私有，用的是申请人附带的令牌；这时 `repo_id` 为 null）；都没有 → `data` 为 null，接入层退回配置里的平台级令牌。这是全进程唯一把令牌明文交出去的接口；用户令牌调它 → 401（与别的只认服务令牌的接口相同）。接入层把结果缓存 30 秒。接入层的 AtomGit、GitHub 两个来源都按仓库取（12-23 起 GitHub 的适配器也经过这一层，ADR-009 的补记） |
| GET | `/v1/public/repos` | 匿名（不登录） | **公开仓库目录**（12-15 增，ADR-008）：对外展示的仓库（平台上是公开、没被负责人关掉、没被停用、没有到期）→ `{items: [{repo_id, provider, full_name, last_run_status, last_run_conclusion, last_run_created_at, run_count}], total}`，按仓库名升序（已结束的构建 `last_run_status` 一律是 `completed`，成功还是失败看 `last_run_conclusion`）；查询参数 `limit`（1–200，缺省 50）/ `offset`（≥ 0），不合规矩 → 422 `validation_error`。访客只能看、不能动：触发、重跑、取消与一切写操作都没有匿名版本 |
| GET | `/v1/public/repos/{repo_id}/runs` | 匿名（不登录） | **公开仓库的构建列表**（12-15 增，ADR-008）：筛选参数与应答形状同 `GET /v1/runs`（`repo_id` 由路径定，不能按触发人筛）。仓库不对外展示或不存在 → 404 `not_found`，与登录用户看不到那个仓库时一字不差（下面两条同） |
| GET | `/v1/public/runs/{run_id}` | 匿名（不登录） | **公开构建的详情**（12-15 增，ADR-008）：形状同 `GET /v1/runs/{run_id}`（`attempt` 查询参数也相同），作业清单在详情的 `jobs` 里一起返回（与 `GET /v1/runs/{run_id}/jobs` 的 `items` 逐条相同；匿名不单独开作业列表的接口）；构建不在对外展示的仓库里 → 404 |
| GET | `/v1/public/runs/{run_id}/jobs/{job_id}/log` | 匿名（不登录） | **公开构建的作业日志**（12-15 增，ADR-008）：分段规矩、响应头与错误码同登录后的那条，只是上限更小——`limit` / `tail` 至多 200 行（超过 → 422 `validation_error`），不带分段参数时返回最后 200 行、至多 256 KiB |
| GET | `/v1/public/runs/summary` | 匿名（不登录） | **公开构建的汇总**（12-21 增；由 CI 功能包登记，只装内核的构建没有这条）：→ `{generated_at, windows: {24h, 7d, all}}`——三个窗口按建立时间切：最近 24 小时、最近 7 天、不限时间。每个窗口 `{runs, completed, success, failure, cancelled, timed_out, startup_failure, skipped, in_progress, queued, action_required, success_rate}`：`runs` 是窗口里建立的构建次数，其余是它们此刻的状态或结论（`in_progress` 是排队中、并且已经有作业在工位上执行的；`queued` 是其余排队中的，含构建列表里单列为「等待中」的那两种），`runs = completed + in_progress + queued + action_required`；`success_rate` 是 `success` 除以 `completed`、保留四位小数，`completed` 为 0 时是 null。只给汇总数字，不带仓库名；范围与上面三条相同——只算对外展示的仓库。门户的总览页用 |
| GET | `/v1/runs/{run_id}/queue-reasons` | 用户 | **构建的排队原因**（12-17 增）：→ `{run_id, jobs: [{job_id, key, name, position, requirements: {capabilities, isolation, worker_group}, state, queued_seconds, online, matched, idle, blockers}]}`——只列作业与任务都还在排队（`queued`）的那些。`requirements` 是作业那条任务对工位的要求（`worker_group` 是 `runs-on: group` 指定的工位组编号，没指定为 null）；`online` / `matched` / `idle` 是本仓库可用的工位组里的在线工位数、其中工位组 / 隔离级别 / 能力三项都满足的数、此刻又有空位的数；`blockers` 是 `idle` 为 0 时卡住的项：`worker_group`（可用的工位组里没有在线的工位，或作业指定的组里没有能接这个仓库的在线工位）、`isolation`（没有在线工位的隔离级别够得上）、`capability`（没有在线工位具备要求的能力，或接这种类型的任务）、`combination`（三项分别有工位满足，却没有一台同时满足）、`busy`（有工位满足，只是在忙、暂停接活或处于「清理未完成」（协议 1.4），等它们空出来）、`registrant`（12-17 增，放权第二批：这条任务属于某个仓库、隔离要求不是 strong，而在线的工位里没有一台是降级任务可以派给的两类——仓库负责人自己登记的，或者平台运营的公共机器；别的工位领不到这个仓库的降级任务。三项要求也都各没有工位满足时，这一项跟在它们后面一起给）。**`blockers` 里有 `registrant` 时**，门户要说明「这个仓库的降级任务只在负责人自己登记的工位或平台的公共机器上运行」，并给出登记工位的入口——负责人签发本仓库的登记票据（`POST /v1/repo-access/{repo_id}/join-tickets`，见上表）。`state` 是 `waiting`（在等工位来领，上面的 `blockers` 就是给它的）、`backoff`（上一次以基础设施错误失败，退避期还没到）或 `expired`（已过任务的截止时间）；`queued_seconds` 是任务建好到现在的秒数。只读的诊断，不改变任务的派发；只有汇总的个数，不带任何一台工位的身份或隔离级别。工位的协议版本低于任务要求的最低版本时也不会来领，这一项这里判断不了。可见范围同构建详情：不可见 → 404 `not_found` |
| POST | `/v1/runners/register` | join ticket | 体：`ticket_secret, hostname, os, capabilities, max_concurrent_tasks, version, isolation_level` → `worker_id, worker_token, expires_at, heartbeat_interval_sec, renew_before_sec`。**进哪个工位组**（12-08 增；迁移 018）：新工位进票据指定的组，票据没指定就是租户的默认组；已经登记过的工位重新登记只更新属性，不挪组（要挪组用下面的 `PATCH /v1/workers/{worker_id}`）。登记、认领、令牌都不带组——组是控制面库里记的属性。**票据限定主机名**（12-09 增；迁移 024；控制面在登记时检查）：票据可以限定只能登记某个主机名；主机名已经有工位记录时，重新登记必须用为它签发的票据，否则 403 `ticket_hostname_mismatch`；重新登记成功后这台工位之前的 `worker_token` 全部作废（续期不受影响）。**登记人**（12-17 增；迁移 031）：第一次登记时记下所用票据的签发人，存在 `workers.registered_by`，审计 `worker.registered` 的载荷里也带 `registered_by`——负责人经 `POST /v1/repo-access/{repo_id}/join-tickets` 签发的票据，签发人就是这位负责人；平台管理员经 `POST /v1/runners/join-tickets` 签发的票据登记出来的工位，所在的组对全部仓库开放时就是平台运营的公共机器。重新登记不改登记人（哪怕这次用的是别人签发的票据）；只有签发人为空的票据（服务层 `created_by` 为空）登记出来的工位没有登记人（null），平台管理员可以用下面的 `PATCH /v1/workers/{worker_id}` 补写；运维用的小命令 `ohpcd-scheduler control issue-ticket` 签出的票据总带着签发人（等于 `--note`，缺省是命令名 `ohpcd-scheduler control issue-ticket`），用它登记的工位的登记人就是这段文字。认领时按登记人判断这台工位能不能领某个仓库的降级任务（见下面对认领的说明） |
| POST | `/v1/runners/renew` | worker_token（仍有效） | 工位令牌续期（12-02 增，PROTOCOL §3.12）→ `worker_id, worker_token, expires_at, renew_before_sec`；过期 / 吊销 / 续期链超上限（`worker_token_max_lineage_days`，缺省 30 天，0 = 不封顶）401，只能带票据重新注册 |
| POST | `/v1/runners/claim` | worker_token | 体：`capabilities, isolation_level, available_slots` → `task{task_id, mode, priority, capabilities_required, payload, credentials_scope, deadline_at, isolation_requirement}, lease{fencing_token, lease_expires_at, lease_ttl_sec}, grants[{label, grant_id, token, expires_at}]`。**按工位组过滤**（12-08 增；迁移 018）：只领得到这个工位所在的组用得上的仓库的任务；任务指定了组（工作流写了 `runs-on` 的 `group:`）时只有该组的工位能领。请求不变——组由控制面在认领时从库里读出来，Runner 不声明自己的权限。**长轮询**（12-08 增，第 14 项，PROTOCOL §3.2）：请求体多一个可选的 `wait_ms`（≥ 0，负数 422）；带上它、库里暂时没有可领的任务时请求最多挂这么久，期间有任务入库就立刻再认领一次（任务入库的事务真正提交之后由进程内的唤醒机制叫醒——`ohpcd-kernel/control/wake.go`；另有 1 秒一次的兜底轮询，任务被周期循环或验收不过退回队列、工位名额刚空出来时靠它）。**别的进程入库的任务也立刻认领**（12-08 增）：任务入库的事务里登记一条 PostgreSQL 的通知（`ohpcd-kernel/control/db_events.go` 的 `NotifyWake`，通道 `ohpcd_wake`、种类 `task`，提交时送达），接口进程用一条专用连接听着（`ohpcd-kernel/control/app/app.go` 里调同文件的 `ListenWake`，收到就调 `ohpcd-kernel/control/wake.go` 的 `NotifyTaskEnqueued`）——建 run 之外由调度器进程入库的任务不在接口进程里发生，以前只能靠兜底轮询。通知里只有事件种类，不带业务数据；监听断线时接口进程照常按兜底轮询工作。实际采用的上限是 `wait_ms` 与配置 `claim_wait_max_ms`（缺省 20000，0 = 关闭长轮询）中较小的那个；等满仍没有任务时回空应答并多带一个键 `claim_wait_ms`（实际采用的上限，毫秒）；领到任务时应答与不带 `wait_ms` 时完全一样。不带 `wait_ms` 的工位行为不变——立刻回空。等待期间不占数据库连接，同一个工位的心跳照常。**降级任务派给谁**（12-17 增，放权第二批；迁移 031）：任务的隔离要求不是 strong、并且属于某个仓库时，只有两类工位领得到——(a) 仓库负责人自己登记的工位：登记人是这个仓库的申请人，或者成员表里角色为 `owner` 的成员；(b) 平台运营的公共机器：登记人是平台管理员，并且所在的工位组对全部仓库开放。别的工位领不到这个仓库的降级任务（在线、有空位也领不到）。隔离要求是 strong 的任务、不属于任何仓库的任务照旧，不设这一项限制。请求不变——登记人与负责人的身份由控制面在认领时从库里读出来，Runner 不声明。**协议 1.4**（12-17 增；迁移 032）：请求体可以带 `runner_version`（写法同登记时的 `version`：非空、无首尾空白、无控制字符、不超过 64 个字符）与 `cleaning`（布尔），带了就先照它们更新工位（规则同下面工位级心跳的那两项；带了其中任何一项而没带 `cleaning` 时按 `cleaning: false` 算），类型不对 → 422 `validation_error`。工位处于「清理未完成」时不认领、也不进入长轮询，立刻回 `{task: null, lease: null, grants: [], cleaning: true}`（多一个 `cleaning: true`，Go 版独有）；领到任务时应答里带 `runner_version`——这台工位现在的 Runner 版本号（登记时写入的，或心跳里带来的；Go 版独有，没记过的不带），排在 `source` 之前，`source` 仍是应答的最后一项。认领应答的其余形状不变 |
| POST | `/v1/runners/tasks/{task_id}/start` | worker_token + fencing | claimed → running（技术方案 §7.2 时序的 `start`）；落 `started_at`，审计 `task.started`。这个任务是某个作业派出来的时，作业记录的开始时间也在这一刻写（`run_jobs.started_at`，只记第一次；12-08 增，第 14 项）。result / fail / ask-approval 只接受 running，不先 start 一律 409 |
| POST | `/v1/runners/heartbeat` | worker_token | 体：`task_id?, fencing_token?, running_tasks, available, progress?` → `lease_expires_at, renewed, task_status`（需要换任务级凭据时另有 `task_credential`，协议 1.3）。**协议 1.4 的两个可选字段**（12-17 增；迁移 032；PROTOCOL §3.4）：`runner_version`（Runner 二进制的版本号；写法同登记时的 `version`——非空、无首尾空白、无控制字符、不超过 64 个字符，否则 422）与 `cleaning`（布尔；为 true 表示工位处于「清理未完成」），按协议只出现在不带 `task_id` 的工位级心跳里。控制面把请求体当作通用对象解析，不因多出键而拒绝：带了 `runner_version` 就更新工位的版本号（`workers.version`，不必等下一次注册）；带了 `cleaning` 就更新工位的「清理未完成」状态（`workers.cleaning`），处于清理未完成的工位不派任务（认领时立刻回空并带 `cleaning: true`，见上）。两项都缺省不带（不是 null）：Runner 只在清理未完成时才带 `cleaning: true`，清干净之后的那一次心跳里不再有这个键——所以工位级心跳带了其中任何一项而没带 `cleaning` 时，控制面按 `cleaning: false` 更新，把它从「清理未完成」里放出来；两项都没带的工位级心跳（讲 1.3 及更早的 Runner）不查库，行为与从前完全一样，版本号保持旧值。带任务的心跳里按协议没有这两项；带了也照它更新（这时不带 `cleaning` 就不动清理状态）。类型不对 → 422 `validation_error`。应答的形状不变 |
| POST | `/v1/runners/tasks/{task_id}/report` | worker_token + fencing | 进度 / 检查点，`progress` 对象原样存进 `tasks.progress`。**清理结果**（12-17 增，协议 1.4；PROTOCOL §3.5）：任务结束时的最后一次进度带 `cleaned`（工位上有没有留下这个任务的目录），没清掉时是 `false` 并带原因 `clean_error`——两项都原样保存，任务详情里另把 `cleaned` 单独给一份（见 `GET /v1/tasks/{task_id}`）。它只是如实记录，不改变任务的结论 |
| POST | `/v1/runners/tasks/{task_id}/llm-key` | worker_token + fencing | 由 AI 功能包登记（不公开）；不带 AI 功能包的构建里没有这条路由 |
| PUT | `/v1/runners/tasks/{task_id}/artifact` | worker_token + fencing | 原始字节体，头 `X-Ohpcd-Sha256`；→ `result_ref` |
| PUT | `/v1/runners/tasks/{task_id}/logs` | worker_token + fencing | **作业日志**（12-06 增）：原始字节体（`Content-Type: application/x-ndjson`），可选头 `X-Ohpcd-Sha256`。前置检查同产物上传（先做一次带 fencing 的进度上报确认仍持有租约，所以日志必须在 `/result` 之前传完）；请求体**边读边落盘**。→ `{bytes, sha256}`。`Content-Length` 超过 `OHPCD_CONTROL_JOB_LOG_MAX_BYTES`（缺省 16 MiB）→ 413 `log_too_large`，不读请求体；没有 `Content-Length` 时边读边计数，超限停止读取并回 413；`X-Ohpcd-Sha256` 不符 → 422 `log_sha256_mismatch`（格式不对 → 422 `log_invalid_sha256`）；空请求体 → 422 `log_empty`；请求体没传完连接就断 → 400 `log_incomplete`（半截日志不落盘）；存储故障 503 `storage_error`；租约已失 409 `fencing_conflict`。文件落在 `<artifact_dir>/<task_id 前 2 位>/<task_id>/job.log`（与 `artifact.bin` 同目录，各占一个文件位），同一任务重复上传覆盖 |
| POST | `/v1/runners/tasks/{task_id}/result` | worker_token + fencing | 体：`result_summary, result_ref, cost` → `verifying` |
| POST | `/v1/runners/tasks/{task_id}/fail` | worker_token + fencing | 体：`error, is_infra_error` |
| POST | `/v1/runners/tasks/{task_id}/ask-approval` | worker_token + fencing | 体：`action, target, reason` → `ApprovalRequest` |
| POST | `/v1/credentials/resolve` | scoped_token（头 `Authorization: Bearer <scoped>`） | → `{label, value}` |
| GET | `/v1/approvals` | 用户（approver） | `status=pending` |
| POST | `/v1/approvals/{request_id}/decide` | 用户（approver） | 体：`approve: bool, note?` |
| GET | `/v1/workers` | 用户（admin） | 工位列表：`tenant_id / limit（1–1000，缺省 200）/ offset` → `{items, total, limit, offset}`，每项带 `worker_group: {group_id, name}`（12-08 增）。**12-08 起仅管理员**（此前任何登录用户都能看）：工位属于哪个租户、在哪个组、能领哪些仓库的构建，是平台层面的信息；普通用户 403 `forbidden`。每项另有两个 Go 版独有的键（12-17 增），都是有了才带：`registered_by`——登记这台工位的人（迁移 031 之前登记、又查不到签发人的工位没有这个键）；`cleaning`——只在工位处于「清理未完成」时出现、值为 true（协议 1.4，迁移 032；这样的工位不派任务）。Runner 的版本号在 `version` 里（登记时写入的，或工位级心跳里带来的） |
| GET | `/v1/tick-health` | 用户（admin） | **周期工作的健康状态**（12-23 增；由内核提供）：随巡检做的每一项周期工作一行，按登记的先后——`{threshold, started_at, hooks: [{name, not_successful, errors, partial, error_class, missing_part, last_success, reached}]}`。`not_successful` 是从上一次完全成功以后算起连续没有完全成功的轮数，其中出错的（`errors`）与部分没做到的（`partial`）分开记；`error_class` 是最近一次出错归成的类别（`database` 或 `other`，不带出错的原文）；`missing_part` 是最近一次没有做到的那一部分；`last_success` 是上一次完全成功的时刻（进程启动以来还没有成功过时为 null）；`reached` 是连续没有完全成功的轮数是否达到了门槛 `threshold`（配置项 `OHPCD_CONTROL_TICK_HEALTH_ROUNDS`，缺省 3）。`started_at` 是进程的启动时刻——只记在内存里，进程重启以后从头数。周期工作出错不让服务变成不就绪。普通用户 403 `forbidden` |
| POST | `/v1/workers/{worker_id}/revoke` | 用户（admin） | 吊销工位（12-02 增）：可选体 `{reason?}`（缺省 `revoked_by_admin`）→ `{worker_id, available: false, credentials_revoked}`。工位令牌 + 名下仍有效的 scoped grant 立即作废、`available=false`；工位下一次心跳 / 认领 401 `auth_token_revoked`，要重新上岗必须凭**新票据**注册。审计 `worker.revoked`；重复吊销幂等（再记一条） |
| PATCH | `/v1/workers/{worker_id}` | 用户（admin） | **把工位移到另一个工位组**（12-08 增；迁移 018）：体 `{worker_group_id}` → 这个工位的全部属性（同列表项）。工位、组任一不存在 → 404 `not_found`；工位与组不属于同一个租户 → 422 `validation_error`；已经在这个组里时不写库、不写审计。审计 `worker_group.moved`，记在工位自己的链上，载荷 `{from_group_id, to_group_id, to_group_name}`。移组不影响正在执行的任务，从下一次认领起按新的组来。**补写登记人**（12-17 增，放权第二批；迁移 031）：体里另可以带可选的 `registered_by`（门户用户名：去掉首尾空白后 1–64 个字符、不含空白，不合规矩 → 422 `validation_error`），给这台工位补写或改派登记人——迁移 031 之前登记、又查不到签发人的工位没有登记人，领不到任何仓库的降级任务。`worker_group_id` 仍是必填（填工位现在所在的组就不挪组，也不记移组的审计）；带了 `registered_by` 时先挪组、再补写，应答是工位的全部属性，最后多一个 `registered_by`（改之后的值）。与现在的登记人只差大小写时视为没变：不写库、不记审计。写库时记审计 `worker.registrant_assigned`（Go 版独有，记在工位自己的链上，载荷 `{registered_by, previous}`）。填的用户名不与工位所属的租户、仓库核对——填错了这台工位仍然领不到降级任务 |
| POST | `/v1/runners/join-tickets` | 用户（admin） | **签发注册票据**（12-08 增——第一个用来签发票据的接口，此前票据只由脚本经服务层签发）：体 `{tenant_id?, worker_group_id?, max_uses = 1（1–1000）, ttl_seconds = 3600（60 秒–30 天）}` → `{ticket_id, tenant_id, secret, max_uses, expires_at, worker_group_id}`。`tenant_id` 不给 = 配置的默认租户；`worker_group_id` 是用这张票据登记的工位要进的组，不给 = 租户的默认组；组不存在或不属于这个租户 → 422 `validation_error`。`secret`（票据明文）只在这一次应答里出现，库里只存它的哈希——页面要提示管理员当场复制。其余规则同 `register`。12-09：服务层的 `CreateJoinTicket`（`ohpcd-kernel/control/credential/service_pg.go`）与签发票据的子命令（`ohpcd-scheduler control issue-ticket`）多一个可选的 `hostname`（票据只能登记这个主机名，写进迁移 024 的新列）；这个接口的请求体也收这个可选键（字符串，1–253 个字符，不合法 422）；门户签发票据页面的「限定主机名」输入框另做 |
| GET · POST | `/v1/worker-groups` | 用户（admin） | **工位组**（12-08 增，对照 GitHub Actions 的 runner 组；迁移 018）。`GET`：查询参数 `tenant_id?`（不给 = 全部租户）→ `{items, total}`，每个租户的默认组排在最前面，每项 `{group_id, tenant_id, name, description, visibility, is_default, worker_count, repository_count, created_by, created_at, updated_by, updated_at}`；`POST` 体 `{tenant_id?, name, description?, visibility = selected, is_default = false}` → 新组的全部属性。名字不分大小写、租户内唯一，同名 → 409 `group_exists`；`tenant_id` 不给 = 默认租户，不存在 → 422 `validation_error`。规则见下面「工位组与多租户」 |
| GET · PATCH · DELETE | `/v1/worker-groups/{group_id}` | 用户（admin） | `GET`：一个组的全部属性，另带授权的仓库清单 `repositories: [{repo_id, provider, full_name, granted_by, granted_at}]`；`PATCH`：体里写哪项改哪项（`name / description / visibility / is_default`）→ 改后的属性，什么都没变时不写库、不写审计；`DELETE`：→ `{group_id, deleted: true}`，连同它的授权记录；组被删掉时票据与历史任务上记的它置空。默认组删不掉 → 409 `default_group`；组里还有工位 → 409 `group_not_empty`（先把工位移走）；对默认组取消默认 → 422（把另一个组设为默认即可）；改名撞上别的组 → 409 `group_exists`（只差大小写的改名撞到的是自己，不算）；组不存在 → 404 `not_found` |
| GET · PUT · POST | `/v1/worker-groups/{group_id}/repositories` | 用户（admin） | 组能用哪些仓库（只有 `visibility = selected` 的组需要）。`GET` → `{items, total}`，按仓库全名排序；`PUT`：整批替换，体 `{repo_ids: [...]}`（1–500 个）→ 替换后的清单，其中有一个仓库不存在或不属于这个租户 → 422 `validation_error`，整批都不写；`POST`：追加一个，体 `{repo_id}` → 追加后的清单；`DELETE …/repositories/{repo_id}`：收回一个 → 收回后的清单。增删都写审计 `worker_group.repositories_updated`（载荷 `added` / `removed` 是仓库编号），重复追加、收回本来就没有的仓库不留事件 |
| GET | `/v1/stats` | 用户（admin）或服务令牌 | 看板数字。**12-09 起仅管理员或服务令牌**（此前任何登录用户都能读）：它是全部租户的汇总，普通用户、审批人 403 `forbidden` |
| GET | `/v1/audit/tasks/{task_id}/verify` | 用户 | 链校验结果。**可见范围**（12-06 增）：普通用户只能校验自己申请接入的仓库上的任务，其余（含不带仓库的任务）404；管理员不变（链不存在仍 404）。仍只认门户 JWT |
| GET | `/v1/audit/tasks/{task_id}/events` | 用户 | 事件列表（轨迹）。**可见范围**（12-06 增）：普通用户只看自己申请接入的仓库上的任务，其余 404；管理员不变（不存在的任务仍返回空页）。仍只认门户 JWT |
| GET | `/v1/audit/anchors` | 用户（admin）或服务令牌 | 锚点列表（系统级的锚，不按仓库区分）。**12-09 起仅管理员或服务令牌**（12-06 核对时是对任何登录用户开放的；安全审查认为锚点列表是全平台的审计信息，不再开放）：普通用户、审批人 403 `forbidden` |
| POST | `/v1/audit/anchors` | 用户（admin） | 立即打锚 |
| POST | `/internal/verifications` | 内部令牌（`settings.internal_token`） | verifier 进程提交结论：`{task_id, worker_id, fencing_token, passed, detail, attempts}`；控制面据此调 lease 包（`ohpcd-kernel/control/lease`）的 `Complete` / `FailVerification` |

**响应数据结构**（前后端共同契约；时间一律 ISO8601 UTC、`Z` 结尾）。**所有列表接口一律返回分页信封** `{"items": [...], "total": n, "limit": n, "offset": n}`——`/v1/tasks`、`/v1/workers`、`/v1/approvals`、审计事件、锚点都一样，不返回裸数组：

```jsonc
// Task —— 列表不含 payload，详情含
{
  "task_id": "uuid", "tenant_id": "uuid", "repo_id": null, "mode": "batch",
  "status": "queued",            // queued|claimed|running|verifying|waiting_human|completed|failed|lease_expired|dead_letter|suspended_session
  "type": "wish.adapt",          // = payload.type
  "priority": 0, "capabilities_required": [], "isolation_requirement": "strong",
  "credentials_scope": [], "attempts": 0, "infra_failures": 0, "max_attempts": 3,
  "deadline_at": null, "created_at": "...", "started_at": null, "finished_at": null,
  "next_retry_at": null, "error": null,
  "lease": {"owner": null, "fencing_token": 0, "expires_at": null},
  "cost": {"token_in": 0, "token_out": 0, "money": 0.0},
  "progress": {}, "result_summary": null,
  "idempotency_key": null,        // 接入层给的重投键（12-02 增）；没给就是 null
  "verification": null,          // 或 {"passed": true, "finished_at": "...", "ruleset_version": "m0-1", "detail": {}}
  "payload": {},                 // 仅详情
  "cleaned": true                // 仅详情，协议 1.4（12-17 增）：最后一次进度上报带了它时才有，只认布尔值
}
// Worker（12-08 增 task_types 与 worker_group 两项）
{"worker_id": "uuid", "tenant_id": "uuid", "hostname": "h", "os": "harmonyos",
 "capabilities": ["shell"], "task_types": ["ci.actions"],
 "max_concurrent_tasks": 1, "running_tasks": 0, "available": true,
 "version": "runner-protocol/1.0", "isolation_level": "degraded",
 "worker_group": {"group_id": "uuid", "name": "Default"},
 "last_heartbeat_at": "...", "online": true, "registered_at": "..."}
// Worker 在接口里另有三个 Go 版独有的键（都是有了才带，所以不写进上面的结构体）：
//   protocol_version（协议 1.3 起）——它讲的 Runner 协议版本；
//   registered_by（12-17 增；迁移 031）——登记这台工位的人，没有登记人的工位没有这个键；
//   cleaning（12-17 增；协议 1.4；迁移 032）——只在清理未完成时出现、值为 true。
// 见 GET /v1/workers 与 PATCH /v1/workers/{worker_id}。仓库的工位清单（GET /v1/repo-access/{repo_id}/workers）是另一组键：
// 那里 registered_by 没有登记人是 null、cleaning 总是带（true / false）。
// ApprovalRequest —— 附带任务当前状态，方便前端判断是否还能审
{"request_id": "uuid", "task_id": "uuid", "worker_id": "uuid", "fencing_token": 3,
 "action": "publish", "target": "registry/ohpcd", "reason": "发布适配包", "risk": "destructive",
 "injection_signals": [], "status": "pending",   // pending|approved|rejected|auto_rejected|cancelled
 "requested_at": "...", "decided_at": null, "decided_by": null, "decision_note": null, "task_status": "waiting_human"}
// Stats
{"tasks": {"queued": 0, "claimed": 0, "running": 0, "verifying": 0, "waiting_human": 0,
           "completed": 0, "failed": 0, "lease_expired": 0, "dead_letter": 0},
 "workers": {"total": 0, "online": 0, "by_isolation": {"strong": 0, "workspace": 0, "degraded": 0}},
 "approvals_pending": 0, "cost": {"token_in": 0, "token_out": 0, "money": 0.0}, "generated_at": "..."}
// AuditEvent / ChainVerifyResult / Anchor
{"chain_id": "uuid", "seq": 1, "event_type": "task.created", "actor": "alice", "payload": {},
 "entry_hash": "sha256hex", "created_at": "..."}
{"chain_id": "uuid", "ok": true, "checked": 7, "broken_at_seq": null, "broken_reason": null}
{"anchor_id": "uuid", "window_start": "...", "window_end": "...", "chain_count": 12,
 "merkle_root": "sha256hex", "anchor_hash": "sha256hex", "created_at": "..."}
// Run（12-03 增）—— 建 / 详情 / 取消 / 放行返回的 run 同一形状；列表项不含 jobs 明细与 event
{"run_id": "uuid", "tenant_id": "uuid", "repo_id": "uuid", "repo_full_name": "ohpcd/demo",
 "run_number": 1, "run_attempt": 1, // 12-07 增：最新一次尝试的号（带 ?attempt=N 时是所看那一次的）；重新运行一次加 1
 "provider": "atomgit", "delivery_id": "…",
 "event_name": "push",
 "actor": "octocat",             // 12-06 增：触发人（归一化事件的 actor）；没有就是 null
 "triggering_actor": "octocat", // 12-06 增：发起重新触发（或最近一次重新运行）的人；都没有时与 actor 相同
 "rerun_of": null,              // 12-06 增：被重新触发的 run 的 run_id；不是重新触发出来的 run 为 null
 "workflow_path": ".github/workflows/ci.yml", "workflow_name": "ci",
 "head_sha": "…", "head_ref": "refs/heads/main", "base_ref": null,
 "ref_name": "main",             // 12-06 增：短分支名 / 标签名（去掉 refs/heads/、refs/tags/）；PR 是源分支名
 "ref_type": "branch",           // 12-06 增：branch | tag | null（没有 ref 时 ref_name 也是 null；PR 一律 branch）
 "pull_number": null,            // 12-06 增：PR 事件的 PR 号；其它事件为 null
 "display_title": "feat: …",
 "status": "queued",            // 持久化 queued | action_required | completed；读时派生 in_progress、waiting（排队等并发组）
 "conclusion": null,            // success | failure | cancelled | timed_out | skipped | startup_failure
 "error": null, "created_by": "service:ingress",
 "concurrency_group": null,     // 12-07 增：所属并发组（concurrency.group 求值后的小写值）；没有并发组为 null
 "cancel_requested_at": null,   // 被请求取消的时刻（迁移 013）；已请求取消、还有作业没收尾时非空（页面显示「取消中」）
 "created_at": "...", "started_at": "...", "completed_at": null, "updated_at": "...",
 "jobs": [Job],                 // 每个作业当前的那一行（12-07 增：jobs[].attempt 小于 run_attempt 的是没有重新运行、沿用上一次结果的作业）；列表项这里是 {"total": 2, "completed": 1}
 "attempts": [Attempt],         // 12-07 增：每一次尝试的记录（仅详情，按尝试号升序；最新一次可能还在进行中）；列表项不含它
 "workflow_state": "active",    // 12-07 增（仅详情）：所属工作流此刻的状态，active / disabled_manually；停用时不能重新运行、重新触发，页面据此决定显示什么
 "event": {…}}                  // 仅详情：归一化事件
// Job
{"job_id": "uuid", "run_id": "uuid", "key": "build", "name": "build (ubuntu-latest, 18)",
 "task_id": "uuid 或 null", "needs": [],
 "matrix": {"os": "ubuntu-latest", "node": 18},  // 12-06 增：矩阵取值；不是矩阵作业为 null
 "position": 0,                  // 作业在列表里的序号：按工作流文件里的顺序，被依赖的作业一定排在依赖它的作业前面
                                 // （12-07 改：此前按依赖层级排，不依赖别人的作业会全部排到前面）；jobs 数组按它升序
 "status": "queued",            // 持久化 waiting | queued | completed；读时派生 in_progress
 "conclusion": null,            // success | failure | cancelled | timed_out | skipped
 "outputs": {}, "result": null,
 "error": null,                 // 出错 / 被取消的原因：run_cancelled | matrix_fail_fast | concurrency_replaced | concurrency_queue_full，或任务错误的文本
 "started_at": null, "completed_at": null,
 "attempt": 1}                 // 12-07 增：这一行属于第几次尝试
// Attempt（12-07 增）—— 详情 attempts[] 的一项。runs 表上只有最新一次尝试的值，历史尝试从这里看
{"attempt": 1, "status": "completed", "conclusion": "success", "error": null,
 "started_at": "...", "completed_at": "...",
 "created_by": "octocat", "created_at": "..."}  // 发起这一次尝试的人：第 1 次是触发构建的人，之后是点重新运行的人
```

**用户鉴权**：`Authorization: Bearer <门户 JWT>`（HS256，`settings.portal_jwt_secret`）；载荷 `{"sub","username","role","exp"}`。权限由配置名单决定：`settings.admin_usernames`（提交/取消/打锚/审计写）、`settings.approver_usernames`（审批）；`settings.loops_enabled`。

**服务令牌**（12-02 增，CI 接入层调控制面用）：`OHPCD_CONTROL_SERVICE_TOKENS="name:token,name:token"`——每个调用方一枚，按名记审计（actor = `service:<名>`），可单独轮换。它是**服务进程**的身份，与门户 JWT（人）、工位令牌（设备）是三类身份，互不串门：持服务令牌能提交 / 取消任务、登记仓库、读任务与仓库，建 / 取消 / 放行 run、读 run（12-03 增），手动触发 / 重新触发 / 重新运行 run（12-06、12-07 增，名字记作 `service:<名>`：手动触发时是触发人 `actor`，重新触发 / 重新运行时是发起人 `triggering_actor`）；不能审批、不能吊销工位（那是"有人来撤回对设备的背书"）、不能调 `/internal/*`；拿门户 JWT 或工位令牌来也不算服务。质量要求与其它密钥相同（≥32 字节、非示例值、prod 下不得与其它密钥相同），配置写错启动即拒——且报错不回显令牌表。

**任务幂等**（12-02 增，迁移 010）：`tasks.idempotency_key` + 部分唯一索引 `(tenant_id, idempotency_key) WHERE NOT NULL`。接入层给每个 webhook 事件派生的任务都带键（建议 `<provider>/<owner>/<repo>/<事件类型>/<事件或 delivery id>`），平台重投 / 重复投递就不会建出两条任务。键按租户唯一、不按调用方。隔离铁律对服务令牌同样生效：不带 `trusted_source=true` 一律 `strong`。

**run 编排**（12-03 增，AtomGit 流 Phase 1；代码 `ohpcd-ci/internal/control/runs`，迁移 011：`runs` / `run_jobs`，`audit_chains` 加链种 `run`）。控制面在这里补上 AtomGit 缺的那半个 Actions 服务端：接入层送来「归一化事件 + 仓库里的 workflow 文件」，控制面编译出作业 DAG，把每个作业落成一条 `ci.actions` 任务，任务终态回流后给作业定论、推进下游，直到 run 收尾。对外表现对齐 GitHub Actions（run / job / conclusion / needs / matrix / `action_required`），只差接入方式是 webhook。

- **workflow 子集（编译期把关；越界 = run 以 `startup_failure` 结案并写明原因，不静默跳过、不猜近似行为）**：顶层 `name / run-name / on / jobs / env / defaults / permissions / concurrency`；作业 `name / needs / runs-on / if / steps / timeout-minutes / continue-on-error / env / defaults / strategy / outputs / permissions`；步骤 `name / id / if / uses / run / shell / with / env / working-directory / continue-on-error / timeout-minutes`。**不支持**：作业级 `uses`（复用 workflow）、`services`、`container`、`environment`。**由控制面执行**（12-07 增，见下面「并发组与矩阵策略」）：顶层 `concurrency`、`strategy.fail-fast` / `max-parallel`（只认字面量：布尔 / 正整数，写成表达式是 `startup_failure`）。**收下、校验、下发但不由控制面执行**：`on.schedule[].cron` / `timezone`（到点与否由接入层的定时器判断）、`permissions` / `run-name`。上限：文件 256 KiB、矩阵展开后 256 个作业、每作业 100 步、`timeout-minutes` ≤ 30 天（缺省 360）。`runs-on` 的标签就是能力要求：`ubuntu-*` → `linux`、`macos-*` → `macos`、`windows-*` → `windows`，`self-hosted` 丢弃，其余（`arm64` / `harmonyos` / 自定义标签）原样当能力。鸿蒙工位在作业里是 HarmonyOS（Runner 0.0.3 起 `runner.os` 与 `RUNNER_OS` 报 `HarmonyOS`；更早的 Runner 按 GitHub Actions 的约定报 `Linux`——鸿蒙工位上的 Runner 是按 linux/arm64 构建的程序）；挑选鸿蒙工位用 `harmonyos` 标签（`runs-on: harmonyos`）或 `runs-on: group`——鸿蒙工位的缺省能力是 `harmonyos`、`shell`，没有 `linux`，`runs-on: ubuntu-latest` 这类工作流要由带 `linux` 能力的工位来接。`${{ matrix.轴 }}` 在编译期**先按组合换进作业模板、再走同一条编译校验**（`runs-on` 的能力因此按组合各算一次；换进来的具体值同样要合法——矩阵给了个越界的 `working-directory` 就是 `startup_failure`；整值替换保留原类型，`if` / `continue-on-error` 还是布尔、`timeout-minutes` 还是数字，`env` 的值永远是字符串；作业级 `if` 不认矩阵，与 GitHub 的上下文可用性表一致）；其余 `${{ … }}` 原样进载荷，由 Runner 运行时求值（步骤级表达式不由控制面在编译期校验，Runner 预检把关）。**与 Runner 的单位 / 路径契约**：步骤 `timeout-minutes` 原样下发分钟（可为小数），作业级只收常量并换算成 `timeout_sec`（秒）；`working-directory`（步骤级与 `defaults.run`）必须是工作目录内的相对路径——沙箱里只有它可写。`on` 过滤认事件名、`branches(-ignore)`、`tags(-ignore)`、`paths(-ignore)`、PR 的 `types`。
- **状态与结论（同 GitHub）**：run 持久化 `queued | action_required | completed`——没有作业在跑、还有作业没结论时就是 `queued`；任一任务处于 claimed / running / verifying / waiting_human 时读时派生 `in_progress`；有并发组、还没有作业被派出去（`started_at` 为空）、也没有被请求取消时读时派生 `waiting`（在排队等并发组，12-07 增）。三种读法互不重叠。run 结论 `success | failure | cancelled | timed_out | skipped | startup_failure`，取最坏的一个（failure > cancelled > timed_out > success > skipped）。作业持久化 `waiting | queued | completed`：`waiting` = 等上游或等放行，还没建任务。`started_at` = 首个作业排队时（同 GitHub 的 `run_started_at`；等放行的 run 在放行前、排队等并发组的 run 在开始前都是 null）。
- **幂等与触发**：`runs` 唯一键 `(tenant_id, delivery_id, workflow_path)`，同仓库的建 run 由咨询锁串行分配 `run_number`（按仓库从 1 递增）。重投返回原 run + `X-Ohpcd-Idempotent-Replay: 1`，不写审计。`on` 不匹配 → 不建任何东西。事件没带 `changed_files`（= 未知）时 `paths` 过滤放行并在 `run.created` 记 `trigger_note`。
- **放行**：fork 的 PR、首次贡献者的 PR、没有写权限的 PR（`write_access` 不为 `true`，含未给）→ run 进 `action_required`：作业行先建（`waiting`）但**不建任务**、工位领不到；`run.created` 载荷带 `approval_required: <原因>`。管理员或服务令牌 `approve` → `queued` 并调度根作业（审计 `run.approved`）；也可以直接 `cancel`。push / workflow_dispatch 不看写权限——能推本身就是有写权限。
- **并发组与矩阵策略**（12-07 增；迁移 014 给 `runs` 加 `concurrency_group` / `concurrency_cancel_in_progress` / `concurrency_queue` 三列与部分索引；取舍见 ADR-005 的 D10）。只支持**工作流级** `concurrency`：字符串是组名的简写；映射写法是 `group`（必填，可带表达式，只能用 `github` / `inputs` / `vars`）、`cancel-in-progress`（缺省 false，可写表达式）、`queue`（`single` 缺省 / `max`）。组名在建 run 时求值、不分大小写（按小写存）；求不出来、为空或超过 256 字符 → `startup_failure`。
  - **同一仓库里同一组同时只跑一个 run**，后来的排队。排队不新增持久化状态（有并发组、`queued`、`started_at` 为空、没有被请求取消），接口与页面上读作 `waiting`。
  - **开始与否只在两处判断**，都先拿仓库的咨询锁（与分配 `run_number` 是同一把）：建 run / 放行时的 `arrive`，和独立的放行循环（`runs.Service` 的 `AdmitLoop`，间隔 `AdmitInterval` = 2 秒：每轮先查「有人在排队的组」，组空出来了就让 `run_number` 最小的那个开始；它是 CI 登记的周期工作，调度内核不 import `runs`）。处理任务终态的事务只碰自己那个 run 的行，不去锁别的 run。组空出来之后，下一个最多约 2 秒开始。
  - **`cancel-in-progress: true`**：新 run 到达时给组里正在跑的 run 请求取消（任务取消原因 `concurrency_cancel_in_progress`），新 run 立即开始。**与 GitHub 的差别**：GitHub 是同一个组里同一时刻最多一个在跑；这里被取消的那个还在执行收尾步骤（`always()`）时，新的已经开始。旧 run 的结论 `cancelled`，`runs.error` 写「并发组「<组名>」里来了新的运行，这一个被取消（cancel-in-progress）」。
  - **`queue: single`**（缺省）：组里只留一个等待中的 run，新来的顶掉原先排着的（原因 `concurrency_replaced`）。**`queue: max`**：最多排 100 个，满了以后新来的那一个被取消（`concurrency_queue_full`）。`queue: max` 与 `cancel-in-progress: true`（字面量或求值结果）同用 → `startup_failure`。
  - **被并发组取消的 run**：作业 `error` 记原因键、结论 `cancelled`；run 结论 `cancelled`，`runs.error` 写原因说明（页面原样显示），审计 `run.cancelled`（actor `control`，带 `reason` 与 `concurrency_group`）。在排队的 run 被取代 / 挤掉时直接收尾，不走 `advance`——取消语义下它仍会放行 `always()` 作业，放行就等于开始，会反过来占住组。
  - **矩阵 `strategy.fail-fast`**（缺省开）：矩阵里一个作业失败 / 超时（它自己不是 `continue-on-error`），同一个矩阵里还没开始的作业记 `cancelled`（`error` = `matrix_fail_fast`），已经派出去的请求取消（任务取消原因同名）。只管同一个矩阵，别的作业照常按 `needs` 判断。**`max-parallel: N`**：同一个矩阵里「已派出去、还没有结论」的作业到了 N 个，后面的等其中有结论了再按顺序补位。
  - **时延**：`cancel-in-progress` / `fail-fast` 对正在工位上执行的作业只是请求取消，Runner 最长要等到下一次心跳（缺省 45 秒）才知道；没人认领的任务立即终结。
- **作业 → 任务**：每个作业一条 `type = ci.actions` 任务（工位 `task_types` 含 `ci.actions` 才能领）；一律 `strong`、`credentials_scope = []`、`max_attempts = 1`；幂等键 `run:<run_id>:<job_id>`；`created_by = run:<run_id>`（即 `task.created` 的 actor，载荷并入 `run_id` / `job`）；`deadline_at = 24h 排队 + 作业超时（缺省 6h）+ 15 分钟余量`。载荷与结果文件契约见 `ohpcd-runner/protocol/PROTOCOL.md` §3.13。
- **结论回流**：任务 `completed` → 取结果文件的 `conclusion`。**步骤失败不是任务失败**：任务照常 `completed`（attempts 不计），作业结论 `failure`，不重试。`dead_letter` 且错误含 `deadline_exceeded` → `timed_out`；取消 → `cancelled`；其余 → `failure`（错误文本截 500 字）。上游 `outputs` 只保留作业声明过的键，按 GitHub 同形（`needs.<job>.result / .outputs`，只含它依赖的作业）传给下游。依赖没全部成功的作业跳过（`skipped`）；`if:` 按 needs 结果求值（`always()` 的照跑）。作业级 `continue-on-error: true` 的作业失败 / 超时：作业自己仍是 `failure` / `timed_out`，但对下游呈现 `success`（`needs.<job>.result` 与 `failure()` 都按 success 算）——依赖它的作业照跑、run 不因此失败，与 GitHub 一致（actions/runner#1251 的实测记录）。
- **推进机制**：任务终态有六个入口（验收结论、工位 `/fail`、reaper、单任务取消、审批拒绝、验收器本地提交）。每个入口在改完任务后调 `ohpcd-ci/internal/control/runs/service.go` 的 `SettleSafe`——SAVEPOINT 包裹、出错只记日志，run 编排的 bug 不许拖垮任务自身的生命周期；漏掉的由每轮 `loops` 的 `Tick` 注入的 `Sweep` 兜底：先把排队过截止的任务取消（作业 `timed_out`），再对每个未收尾的 run 重做 `Settle`。`Settle` 幂等可重入；锁序永远是 任务行（task_id 升序）→ run 行 → run_jobs 行（job_id 升序）→ 审计链。
- **取消**：先按 task_id 升序取消 run 名下未终态的任务（任务 `dead_letter`，error = 取消原因），再给其余作业定 `cancelled`，run 结论 `cancelled`（审计 `run.cancelled` 带 reason → `run.completed`）。已收尾的 run 原样返回。只取消单个任务（`/v1/tasks/{id}/cancel`）同样让它的作业、它的 run 变 `cancelled`，但 run 链上不写 `run.cancelled`。**被并发组取消的 run**（12-07 增）走同一条「请求取消」路径，只是发起人是控制面（actor `control`）：原因说明另外写进 `runs.error`，见上面「并发组与矩阵策略」。
- **审计**：每个 run 一条链（`chain_id = run:<run_id>`）：`run.created`（actor = 建 run 的人或服务）→ `run.job_completed` / `run.job_skipped`（actor `control`，带 job / key / conclusion / task_id / 可选 error）→ [`run.cancelled`] → `run.completed`（带 conclusion / 可选 error）；放行另有 `run.approved`。**重新运行**（12-07 增）在同一条链上续写：`run.attempt_started`（actor = 发起人，载荷 `{attempt, scope, jobs}`）→ 这次尝试的 `run.job_completed` / `run.job_skipped` / `run.completed`（载荷都带 `attempt`；`run.cancelled` 的载荷不带 `attempt`，按链上它前面最近的 `run.attempt_started` 知道属于哪一次尝试）。任务链仍是各自的（`chain_id = task_id`）。`/v1/audit/tasks/{id}/verify` 只管任务链，run 链目前只能服务层验（`ohpcd-kernel/control/audit` 的 `VerifyChain`）。
- **可见范围**（12-06 增，构建记录页放到用户页的前提）：与仓库接入模块同一条约定——管理员与服务令牌看全部；普通用户只看「自己申请接入的仓库」（`repositories.requested_by` 是本人，用户名比较不分大小写）上的 run 与任务，别人的按 404 回答、文案与对象真的不存在时一字不差。列表接口（`GET /v1/runs`、`GET /v1/tasks`、`GET /v1/repositories`）在 SQL 里按仓库申请人过滤，`total` 也是过滤后的数；详情 / 作业 / 作业日志 / 任务详情 / 任务轨迹 / 任务链校验 / 仓库详情先判仓库可见（不存在的任务：任务轨迹对管理员仍返回空页，链校验仍 404）。取消与放行在管理员、服务令牌之外允许该仓库的申请人本人。系统登记的仓库（申请人一栏为空）与不带仓库的任务只有管理员和服务令牌看得到。换算函数是 `ohpcd-kernel/control/api/auth.go` 的 `ViewerOf`；判定在 `ohpcd-kernel/control/repos` 的 `RequireVisible`（对象行上的 `repo_id` 为空、或仓库行不在时只有 `viewer=None` 看得到）。**不在这次范围内的**（不是按仓库区分的数据，仍对任何登录用户开放）：`GET /v1/stats`（全局聚合数字）、`GET /v1/workers`（工位表没有仓库一栏，只按租户区分）、`GET /v1/audit/anchors`（系统锚点）；`GET /v1/approvals` 另由审批人名单把关。
- **作业日志**（12-06 增）：每个作业一条 `ci.actions` 任务，工位在 `/result` 之前把完整日志经 `PUT /v1/runners/tasks/{task_id}/logs` 流式上传，控制面存成 `<artifact_dir>/<task_id 前 2 位>/<task_id>/job.log`（与结果文件 `artifact.bin` 同目录、各占一个文件位，验收器核对产物不受影响）；网页经 `GET /v1/runs/{run_id}/jobs/{job_id}/log` 流式读取。单个上限 `OHPCD_CONTROL_JOB_LOG_MAX_BYTES`（缺省 16 MiB，合法范围 1 KiB–64 MiB）；保留期 `OHPCD_CONTROL_JOB_LOG_RETENTION_DAYS`（缺省 30 天，0 = 不清理），由周期循环低频清理（每小时至多一次，只删过期的 `job.log`，统计在 `tick()` 的 `job_logs` 里）。上传成功后任务的 `progress` 记为 `{"log": "<相对路径>", "bytes", "sha256"}`（会被工位的下一次进度上报覆盖）。
- **暂不做**：作业级 `concurrency`（只有工作流级的并发组）、仓库级 / 组织级的配置变量（`vars` 上下文目前只有环境变量一个来源）、部署记录页面与第三方的部署保护规则、「只允许受保护的分支」这一条部署规则。原先列在这里、12-07 与 12-08 已经做了的：重新运行 = 多次尝试（见下面「重新运行 = 多次尝试」）、工作流级 `concurrency` 与矩阵策略（见「并发组与矩阵策略」）、注解（工作流命令里带文件 / 行号 / 列的那一种：Runner 随作业结果交回、控制面整理入库、页面分组展示，契约见 `ohpcd-runner/protocol/PROTOCOL.md` §3.13）、表达式里的 `hashFiles()`（Runner 一侧实现，对任务目录下的文件求摘要；控制面不实现——它只在建 run 时求并发组名等少数几处表达式，遇到 `hashFiles()` 按「不认识的函数」处理）；作业级 `uses`、`services` / `container`、`environment` 见下面三节。

**手动触发入口**（12-06 增，构建记录第 1 项的控制面部分；代码 `ohpcd-ci/internal/control/dispatch`，无迁移）。托管平台不会发 `workflow_dispatch`，所以「运行工作流」「重新触发」是控制面反过来调 CI 接入层：由它取工作流文件、合成事件，再照常调 `POST /v1/runs` 把 run 建起来。三条路由见上表（`GET /v1/repo-access/{repo_id}/workflows`、`POST /v1/repo-access/{repo_id}/dispatch`、`POST /v1/runs/{run_id}/rerun`）。同一次运行多出一次尝试的「重新运行」不经过接入层，见下面「重新运行 = 多次尝试」。

- **配置**：`OHPCD_CONTROL_INGRESS_URL`（本进程出站调用的地址；只接受 http / https 的协议 + 主机 + 端口，带路径、查询串、用户信息的启动即拒；空 = 没有接入层）与 `OHPCD_CONTROL_INGRESS_SERVICE_NAME`（缺省 `ingress`：回调时带服务令牌表里的哪一枚；接入层那边的配置键是 `OHPCD_WEBHOOK_CONTROL_TOKEN`，两边是同一枚令牌）。地址为空或令牌表里没有这个名字 = 没有接入层：三个接口一律回 503 `ingress_not_configured`；后一种情况启动时打一条告警，不拒绝启动。它与 `OHPCD_CONTROL_WEBHOOK_BASE_URL` 无关（那是给托管平台回调的对外地址前缀，只拼进页面）。
- **出站调用**（`ohpcd-ci/internal/control/dispatch/client.go`）：进程内只有一个 HTTP 客户端，连接池复用；超时 10 秒；不跟随重定向，也不读进程环境里的代理设置（只连配置里的那一个地址）。`GET {INGRESS_URL}/v1/repos/workflows?repo=<owner/name>&ref=<ref>[&provider=<平台>]`、`POST {INGRESS_URL}/v1/dispatch`（体 `{repo, ref, workflow, inputs, actor, delivery_id[, provider]}`，键名以接入层为准）、`POST {INGRESS_URL}/v1/deliveries/{delivery_id}/rerun`（体 `{actor, workflow, rerun_of}`）；都带 `Authorization: Bearer <令牌>`。12-08 起前两个调用带上仓库登记的托管平台 `provider`（`atomgit` / `github`，取自仓库登记信息）：接入层按它选平台适配器，两个平台上有同名仓库时才分得清。
- **错误映射**：连不上 / 超时 / 应答不是 JSON 或形状不对 / 5xx / 3xx → 502 `ingress_unreachable`；接入层回 401 / 403（两边令牌没对上，部署问题）同样归 502；接入层拒绝请求（4xx）→ 422 `dispatch_rejected`，说明文字取它应答里的 `detail`（字符串直接用；「问题列表」形状只取每条的 loc 与 msg，不回显 input），取不到就写「接入层返回 HTTP <状态码>」。工作流列表与重新触发遇到的 404 是「仓库或分支在托管平台上不存在」「投递在接入层不存在」→ 404 `not_found`（手动触发时取工作流文件遇到 404 算「这次触发被拒绝」→ 422，这个接口的 404 留给「仓库不可见」）。令牌不进日志、不进异常消息。
- **手动触发的声明**（`ohpcd-ci/internal/control/runs/workflow_dispatch.go` 的 `ManualDispatch`）：只看 `on` 与 `name`，不编译作业。声明不合法（`inputs` 不是映射、输入名不合法、`type` 不认识、`choice` 没有 `options`、`default` 与类型不符……）的文件在列表里是「不能手动触发 + error」，手动触发它回 422 `dispatch_rejected`。
- **触发前对照声明校验输入、补默认值**（`ohpcd-ci/internal/control/dispatch/service.go` 的 `ResolveInputs`，12-06 增）：接入层不做这一步（它把调用方给的 inputs 原样放进合成事件），所以控制面在调 `dispatch` 之前先按这次的 `ref` 取工作流文件、找到要触发的那个。交给接入层的 inputs 是**声明的全部参数、按声明的顺序、值全是字符串**（与 GitHub 的运行时一致），漏填的取声明里的 `default`（布尔 `false` → `"false"`、数字 `2` → `"2"`）。
  - 写了声明里没有的参数名 → 422 `validation_error`（「inputs 里有工作流没有声明的参数：…」，按字母序）；工作流没有声明任何输入时，写了任何参数都算。
  - 没给、或显式给了 `null` 的参数算「没给」：有 `default` 就取默认值；没有时必填 → 422 `validation_error`（「缺少必填的输入参数：<名>」），非必填 → 值为 `null`（不强制用户填一个用不上的参数）。
  - 给了值的按声明的类型检查，不符 → 422 `validation_error`：`boolean` 只收布尔或字符串 `true` / `false`（不分大小写、首尾空白不计，送去接入层的一律是小写）；`number` 必须是数字或能按 JSON 数字文法解析的字符串（`"2"`、`"1e3"`、`"-0.5"`；不接受 `NaN` / `Infinity`，布尔也不算数字）；`choice` 必须在 `options` 里（声明里 `options` 为空的 `choice` 本身算声明不合法，见上一条）；`string` / `environment` 收字符串，布尔与数字按 GitHub 的写法转成字符串。
  - 问题一次报全：没声明的参数名单独报；其余按声明的顺序用「；」连成一句（文案点名出问题的参数）。被拒的请求不调接入层的 dispatch，也不建 run。
- **重新触发的触发人**（12-06 增，同 GitHub）：重新触发不改写事件——新 run 的 `actor` 仍是原 run 的触发人（运行沿用它的权限），发起重新触发的人记在新 run 的 `triggering_actor` 上、被重新触发的 run 记在 `rerun_of` 上；事件体（`POST /v1/runs` 的 `event`）多两个可选字段 `triggering_actor` / `rerun_of`，照原样存进 run 的事件 JSON（不加列、不迁移）。作业里的 `github` 上下文同此：`github.actor` 是原触发人、`github.triggering_actor` 是发起人（事件没带 `triggering_actor` 时两者相同）。按触发人筛选（`GET /v1/runs?actor=`）不受影响，仍按 `actor`。
- **上一次重新触发还没结束时不再次重新触发**（12-06 增，同 GitHub）：同一个仓库里 `rerun_of` 指向这条 run、且还没结束（`status` 不是 `completed`：排队中、运行中、等待放行都算）的 run 还在 → 409 `rerun_in_progress`，文案「上一次重新触发还没结束，等它结束后再重新触发」；等它跑完或被取消之后可以再重新触发。判定排在「已结束」「有投递编号」之后、「仓库在接入中」之前。实现是按 `repo_id` 缩小范围后比事件里的 `rerun_of`（事件上没有索引）。
- **停用 / 到期的仓库**（`ohpcd-kernel/control/repos` 的 `RequireActive`）：手动触发、重新触发与重新运行都回 409 `repository_not_active`——停用的仓库按约定不建 run，webhook 那一头由接入层拦，这几个入口绕过了 webhook，所以在控制面补上同一道闸；列出工作流是只读的，不受影响。
- **审计**：控制面不为手动触发 / 重新触发另写审计事件——新 run 的 `run.created` 仍由接入层建 run 时记录（actor 是 `service:<名>`），触发人记在新 run 的 `event.actor` 上（列表的 `actor` 筛选、详情的 `actor` 都能看到）；重新触发的发起人看 run 的 `triggering_actor`。重新运行另有 `run.attempt_started`，见下面「重新运行 = 多次尝试」。

**重新运行 = 多次尝试**（12-07 增，与 GitHub Actions 一致；迁移 015：`run_jobs` 加 `attempt` 列、作业名的唯一范围从「run 内唯一」改成「一次尝试内唯一」、新表 `run_attempts`；代码 `ohpcd-ci/internal/control/runs/service.go` 的 `RerunRun`，路由 `POST /v1/runs/{run_id}/attempts`）。GitHub 的「Re-run jobs」是同一次运行多出一次尝试：编号不变、`run_attempt` 加 1，不是新建一次运行。此前控制面只有「用原来的事件再建一个 run」那一条路（12-07 起叫「重新触发」，见上面「手动触发入口」），它保留不动。

- **做法**：只为要重跑的作业插新的作业行（`run_jobs.attempt` 是新的尝试号），没有重跑的作业沿用上一次尝试的那一行——同 GitHub：没有重跑的作业保留上一次的输出，新跑的作业可以用它们的 `needs` 输出。「一个作业当前的结果」= 同一作业名下尝试号最大的那一行。`runs` 表上只有最新一次尝试的值（状态、结论、错误、起止时间）；`started_at` 重新计时（所以重新运行后、第一个作业派出去之前是 null，有并发组的 run 在排队等组时读作 `waiting`）。
- **每一次尝试的记录**（`run_attempts`：尝试号、状态、结论、错误、起止时间、发起人、发起时刻）：建 run 时记第 1 次，重新运行时记新的那一次；尝试结束时把结论与起止时间抄过来，重新运行之前也先把刚结束的那一次抄全。最新一次尝试可能还在进行中（详情里它的状态以 `runs` 行上此刻的值为准）。
- **范围**：`all`（全部作业）/ `failed`（结论为 `failure` 或 `timed_out` 的作业，以及沿 `needs` 依赖它们的作业）/ `job`（指定的一个作业及依赖它的作业；矩阵作业按行算——依赖了矩阵里其中一行的作业整个重跑）。`all` 之外的范围里一个作业都没有 → 409 `no_failed_jobs`。
- **发起人与权限**：`actor` 不变——事件、提交、分支、输入参数都是最初那一次的，运行沿用最初触发人的权限，作业里 `github.actor` 不变；发起重新运行的人记在事件的 `triggering_actor` 与这次尝试记录的 `created_by` 上（作业里 `github.triggering_actor`）。权限与取消 / 放行相同：管理员、服务令牌，或该仓库的申请人本人；其他人 404（不可见）。
- **限制**（与 GitHub 相同）：最初运行之后 30 天内可以重新运行；一个运行最多重新运行 50 次（全部作业与部分作业都算）。没结束的 run 不能重新运行（409 `run_not_completed`）；启动就失败的 run 没有作业，也不能（409 `run_not_rerunnable`）。
- **并发组**：重新运行视同刚到达——有并发组的照常进组，组里有人在跑就排队，或按写法取消进行中的（与建 run 在同一把仓库咨询锁下判断）。
- **读接口**：详情与作业列表带 `?attempt=N` 看某一次尝试当时的结果（见上表）；不带是最新一次。详情的 `attempts` 始终是全部尝试的记录。页面上：重新运行过的构建右上角多一个「尝试」下拉框（看历史尝试时只读），地址栏带 `?attempt=N`。
- **审计**：同一条 run 链上续写 `run.attempt_started`（actor = 发起人，载荷 `{attempt, scope, jobs}`），之后这次尝试的 `run.job_completed` / `run.job_skipped` / `run.completed` 载荷带 `attempt`。
- **存量数据**：迁移时按 `runs` 表上现有的值给每个已有的 run 补出第 1 次尝试的记录。发起人不抄 `runs.created_by`（那是建 run 的服务身份，如 `service:ingress`），取事件上的触发人（以前重新运行出来的 run 取 `triggering_actor`）。

**工作流的停用 / 启用**（12-07 增，对照 GitHub Actions 的 Disable workflow / Enable workflow；迁移 016：新表 `workflow_states`；代码 `ohpcd-kernel/control/repos` 的 `WorkflowState` / `SetWorkflowState` / `RequireWorkflowEnabled`，路由 `PUT /v1/repo-access/{repo_id}/workflows/state`）。GitHub 上可以把一个工作流停用：停用后事件不再触发它，也不能手动运行、重新触发、重新运行它的运行；启用后恢复。此前控制面只能停用整个仓库。

- **记法**：按「仓库 + 工作流文件路径」记，取值同 GitHub 的叫法——`active`（启用）、`disabled_manually`（手动停用）。表里只留停用的记录：停用 = 写入或更新这一行（记下谁、何时），启用 = 删掉这一行；没有记录就是启用，所以存量数据不用回填。路径的写法与规范化规则只有一份（`ohpcd-kernel/control/domain/workflowstate.go`），建 run 时算出的键与设置状态时算出的键一定相同。
- **效果**：事件到达时，停用的工作流按「`on` 不匹配」同样处理——`POST /v1/runs` 回 `created=false, reason=workflow_disabled`，不建任何东西，接入层不用改；重投的幂等判断排在它前面，停用之前已经建出来的投递重投仍回到原来的 run。手动触发、重新触发、重新运行都回 409 `workflow_disabled`（仓库停用 / 到期的检查在它前面）。**已经在进行或排队的 run 不受影响**：照常运行、照常结束，也照常可以取消；同一仓库里别的工作流照常。不去托管平台核对工作流存不存在，路径只按写法校验。
- **权限**：与手动触发同一个口径——仓库申请人本人、管理员、服务令牌；别人 404（不可见）。
- **读接口**：列出工作流的每一项带 `state`；run 详情带 `workflow_state`（列表不带）。
- **审计**：记在系统链上——`workflow.disabled` / `workflow.enabled`，actor 是改状态的人（服务令牌是 `service:<名>`），载荷 `{repo_id, workflow_path, previous, full_name}`；只记真正改动的那一次（已经是这个状态时再设置一次不记）。
- **没做的**：GitHub 还有「仓库长期没有活动时自动停用定时工作流」（`disabled_inactivity`）等状态，这里不做。

**工位认领任务的顺序**（12-07 定）。同时有多个可认领的任务时，按「优先级 → 建任务的时刻 → 作业在工作流文件里的顺序（`job.position`）→ 任务编号」排，结果确定。矩阵展开、多个作业同时变得可认领时，建任务的时刻往往相同；此前只按时刻与编号排，先后取决于数据库返回的顺序，`fail-fast` 这类「谁先被认领」会影响结果的场景结果不确定。`job.position` 随任务载荷下发给 Runner（协议 §3.13），页面上的作业列表用的也是它。

**作业级 `uses`（复用工作流）**（12-08 增，与 GitHub Actions 一致；代码 `ohpcd-ci/internal/control/runs` 的 `parseUses` / `compileCalled` / `inlineJobs` / `compileCaller` / `linkCallers` / `resolveReuse`，无迁移）。GitHub 上作业可以不写 `steps`、改写 `uses:` 去调用另一个工作流（Reusing workflows）：那个工作流的作业照常运行，它声明的输出成为调用方作业的输出。做法是**建 run 时把被调用的工作流的作业展开成普通作业**——编译、调度、认领、结果回流都走原来那一条路，Runner 不必懂「复用」。

- **写法**：`jobs.<id>.uses` 同仓库写 `./.github/workflows/x.yml`（或 `$/…`），取与调用方相同的提交，不能带 `@版本`；别的仓库写 `{所有者}/{仓库}/.github/workflows/{文件}@{提交号、标签或分支}`（不能带 `refs/` 前缀）。`uses` 里不能写表达式。路径不限定在 `.github/workflows/` 下：接入层取工作流的目录可以配置，只要在那个目录里取得到（只写了文件名、目录里同名的恰好一个时也算）。
- **调用方作业只能写的键**：`name / uses / with / secrets / strategy / needs / if / permissions`——写了 `runs-on` / `steps` / `environment` / `outputs` 等别的键 → `startup_failure`。GitHub 还允许调用方作业写 `concurrency`（作业级并发组）与缓存：这一版都不支持。
- **被调用的工作流怎么取**：控制面转调接入层的 `GET /v1/repos/workflows?repo=&ref=&provider=<平台>`（与手动触发入口是同一个调用；平台是这次构建的仓库登记的那个——跨仓库的调用也到同一个平台上去取）。没配接入层 → `startup_failure`（「需要接入层」）；取不到 → `startup_failure`（「jobs.<id>.uses 取不到被调用的工作流」）。嵌套最多 9 层被调用的工作流（加上顶层共 10 层），不许成环，一个顶层工作流文件最多调用 50 个不同的工作流——超了都是 `startup_failure`。
- **展开出来的作业**：键是 `<调用方作业>/<被调用的工作流里的作业 id>`（如 `deploy/build`；写了矩阵的调用方每个组合一份：`deploy[1]/build`），显示的名字是 `deploy / build`。被调用的工作流的根作业接在调用方作业的依赖之后，调用方工作流里依赖调用方作业的作业改为依赖它展开出来的叶子作业。任务载荷的可选键 `job.called_job_id` 是这个作业在被调用的工作流里的作业 id——Runner 以它作为 `github.job`（`github.job` 是作业 id，不是展开后的键）。
- **`with` 与 `secrets`**：调用时写 `with` 的值在**调用方的上下文**里求值（可用 `github / needs / strategy / matrix / inputs / vars`，没有 `secrets`），按被调用工作流 `on.workflow_call.inputs` 声明的类型（`boolean` / `number` / `string`）核对并补默认值；漏了必填的输入、类型不符 → `startup_failure`。`secrets` 的映射值只能是一个密钥本身（`secrets: A: ${{ secrets.B }}`）或者不带密钥的值；它是这个作业的**密钥别名**（任务载荷的 `job.secret_aliases`）——作业里写的是被调用的工作流里的密钥名，Runner 上按别名取对应的仓库密钥，授权范围也按别名里实际的密钥名给。调用方作业的 `if` 不放行时，它展开出来的作业都不运行。
- **`needs` 上下文**（12-08 定）：展开出来的作业只看得到它在被调用的工作流内部的依赖，键是那些作业在那个文件里写的作业 id（`needs.build`，不带调用方的名字）——与 `github.job` 取 `called_job_id` 是同一个道理。
- **输出**：被调用的工作流 `on.workflow_call.outputs` 里声明的输出合成为调用方作业的输出；调用方工作流里用 `${{ needs.<调用方作业>.outputs.<名> }}` 取（也支持 `${{ jobs.<调用方作业>.outputs.<名> }}` 的写法）。
- **矩阵与 fail-fast**：调用方写了 `strategy.matrix` 时每个组合各展开一份；某个组合里有作业失败时，同一个调用方的其余组合按它的 `fail-fast` 取消（同 12-07 的矩阵规则），这个组合自己的作业照常按 `needs` 判断。调用方作业整体按它展开出来的作业的结果定论。

**作业容器、服务容器与环境（写法）**（12-08 增，对照 GitHub「Workflow syntax」的 `jobs.<job_id>.container` / `services` / `environment`；代码 `ohpcd-ci/internal/control/runs/workflow_container.go` 的 `containerOf` / `servicesOf` / `environmentOf`）。此前写了这三个键的工作流按「写法不在子集内」直接判 `startup_failure`；现在按写法校验后原样下发，怎么跑由 Runner 决定（契约见 `ohpcd-runner/protocol/PROTOCOL.md` §3.13）。

- **作业容器** `jobs.<id>.container`：只写一个字符串就是镜像名；写成对象时必须有 `image`（不能为空），可选 `credentials`（只有 `username` / `password`）、`env`、`ports`（端口号，或服务容器那样的「主机端口:容器端口」）、`volumes`、`options`。镜像名、环境变量的值可以是表达式。
- **服务容器** `jobs.<id>.services`：服务名 → 对象，键比作业容器多 `command` / `entrypoint`（字符串或字符串数组）。服务名同时是同一网络上的主机名。服务容器的 `image` 可以留空 = 不启动这个服务（按条件启用服务就这么写）。
- **环境** `jobs.<id>.environment`：只写一个字符串就是环境名，或写成 `{name, url?, deployment?}`。名字与 `url` 可以是表达式（可用 `github / needs / strategy / matrix / vars / inputs`）。`deployment` 只关系 GitHub 的部署记录，这里认下写法、不下发。写了环境的作业要等这个环境的保护规则（见下一节）。
- 写法不对（不认识的键、缺镜像名、`ports` 不是数组……）→ `startup_failure`，文案点名出问题的键。任务载荷：`job.container`、`job.services`（写了才带）、`job.environment`（`{name, url}`，写了才带）。

**环境与部署保护规则**（12-08 增，对照 GitHub「Deployments and environments」；迁移 017：新表 `repo_environments` / `repo_environment_reviewers` / `repo_environment_branch_rules` / `repo_environment_variables`，`run_jobs` 加 `deployment` 列；代码 `ohpcd-kernel/control/domain/environments.go`、`ohpcd-ci/internal/control/environments/service.go`、`ohpcd-ci/internal/control/runs/deployment_gate.go` 的 `deploymentGate`；路由见上表）。作业引用一个环境时，必须先满足这个环境的全部保护规则才能运行，也只有到那时才拿得到环境的密钥与变量。

- **环境**：属于仓库，名字不分大小写、最长 255 个字符、仓库内唯一；每个仓库最多 100 个（本平台自定的上限，GitHub 没有写明）。工作流引用了不存在的环境时会自动建一个（没有任何规则、密钥与变量；创建人记 `workflow`）——同 GitHub：能改工作流的人都能这样创建，但只有仓库申请人本人与管理员能配置它。新建出来的环境没有任何规则，作业引用它时直接通过。
- **权限**：配置环境（新建、修改、删除、审查者、分支规则、密钥、变量）只有**仓库申请人本人与管理员**，其他人 404（不可见）；看得到仓库的登录用户能列环境、看设置与环境变量。**服务令牌不能配置、审查或绕过环境**——环境的规则该由人来定，这一组路由只认门户登录。
- **保护规则**（这一版做 GitHub 的一部分）：
  - **必需的审查者**：最多 6 个门户用户名，其中一个批准作业就能继续。控制面没有用户目录，审查者按用户名原样记录（一律小写、比较不分大小写），不核对这个人存不存在。
  - **禁止批准自己触发的构建**（`prevent_self_review`，缺省关）：发起这次运行的人不能批准。
  - **等待计时器**（`wait_timer_min`，1–43200 分钟，缺省不等待）：审查通过之后作业再等这么久。从何时起算 GitHub 没有写明，这里定的是**从审查通过那一刻开始**（没有审查者时从作业开始等待那一刻）。
  - **部署的分支与标签**（`branch_policy`）：`none`（不限制，缺省）或 `selected`（选定的分支与标签：分支、标签分别写名字模式，每个环境最多 100 条）。模式里 `*` / `?` 不跨 `/`、`**` 跨过 `/`；比对的是这次运行的完整 ref（`refs/heads/<分支>`、`refs/tags/<标签>`；`pull_request` 触发的运行是 `refs/pull/<号>/merge`——要放行它得写 `refs/pull/*/merge`）。不匹配时作业**直接失败**并写明原因（GitHub 的表现是没有写明的，这里自定）。
  - **允许管理员绕过**（`admin_bypass`，缺省开）：管理员可以对在等的作业「开始所有等待的作业」，不再看审查者与计时器；环境可以关掉这个允许。
- **作业的进展**：等保护规则的作业状态仍是 `waiting`，进展记在 `run_jobs.deployment`：`{environment, env_id, state, since, timer_started_at?, reviews, bypass?}`，`state` 是 `waiting_review` → `waiting_timer` → `passed`，或 `rejected`。待审部署的查询与处理见上表的三条 `/pending-deployments` 路由。批准之后作业马上派出去（设了等待计时器的从批准这一刻开始等）；拒绝之后作业以失败收尾。
- **每次推进都按环境当前的规则重判**：等待期间规则改了，以改后的为准（审查者被去掉、计时器被改短都立即生效）。环境被删除时，正因为它的规则在等待的作业自动失败。
- **审查超时**（同 GitHub）：「If a job is not approved within 30 days, it will automatically fail.」等审查超过 30 天的作业自动失败。
- **环境密钥与变量**：环境密钥存在租户凭证库里，标签 `env:<环境 id>:<密钥名>`，每个环境最多 100 个、名字与值的规矩同仓库密钥（值写入后读不回）。**只给引用了这个环境、保护规则都已通过的作业**：任务载荷的授权范围里按 `env:` 标签列出，Runner 在作业开始前换齐；同名的仓库密钥以环境密钥为准（Runner 先换仓库密钥、再换环境密钥——同 GitHub，环境密钥优先）。环境变量每个环境最多 100 个、单个 48 KB，明文存储（同 GitHub 的配置变量），写进任务载荷的 `context.vars`，只经 `vars` 上下文可用。需要人工放行的运行（fork 来源 / 无写权限）照旧一个密钥都不给，环境变量也不给。
- **仓库变量**（12-08 增；迁移 020：新表 `repo_variables`，主键「仓库 + 名字」，随仓库删除）：Actions 的 `vars` 上下文的仓库一级，对照 GitHub Docs「Store information in variables」。这个仓库的全部构建都拿得到；**同名的环境变量优先于仓库变量**。控制面自己求值的四处——并发组名与取消标志、作业级 `if`、环境名、复用工作流的调用方 `if` 与 `with`——都只读仓库变量（同 GitHub：这几处没有环境变量）。**没设置的变量取到空串**（GitHub 原文：「If a configuration variable has not been set, the return value of a context referencing the variable will be an empty string.」）：任务载荷的 `context.vars` = 这个仓库的全部变量（键一律大写）+ 作业引用的环境的变量（受信任的运行才有）+ 作业里引用到却没有设置的名字（补成空串）。**需要人工放行的运行（fork 来源 / 无写权限）也照给仓库变量**：GitHub 只对密钥写了「secrets are not passed to the runner when a workflow is triggered from a forked repository」，对变量没有限制——变量是配置、不保密，能在这个仓库上触发构建的人都能在构建日志里读到它，敏感信息要放仓库密钥。已经派出去的任务用的是派它那一刻的值。
- **签发的闸**（控制面自己守的那一道）：环境密钥标签只发给「构建编排判定这个作业写了这个环境、且保护规则已通过」之后才排出来的任务——别的任务（同仓库里不引用这个环境的作业、别的仓库的任务）即使请求 `env:` 标签也换不到。
- **与并发组、取消的关系**（自定）：开始等保护规则的 run 记为已开始（写 `started_at`）、占着自己的并发组；同一个 run 里先后到达同一个环境的作业各有各的进展；run 被请求取消时，等保护规则的作业按取消处理。
- **审查者的可见范围**（12-08 定，是上面「可见范围」的一处例外）：必需的审查者往往不是仓库申请人、也不是管理员，按原来的规则他们看不到这个仓库的运行，批准 / 拒绝就无从谈起。所以**只对「待审部署」的查询、批准、拒绝这三个入口**放行「这个 run 里有作业在等的环境的必需审查者」的登录用户：
  - 他们只看得到、处理得了自己是审查者的那几个环境；点到别的环境 → 404（不是 403，不透露那个环境在等）。
  - 运行详情、作业列表、作业日志对他们仍是 404。
  - 谁的审查者都不是的人照旧 404，且先于状态判断——不透露 run 是否存在、是否在等。
  - 审查者处理完自己那几个环境之后，处理接口返回空数组（不是 404，否则整个批准会被回滚），待审部署的查询对他回到 404。
  - 请求里没有用户名时（服务令牌）没有「审查者」这回事——这三个入口本来就只认门户登录。
  - 页面上的兜底：审查者打开构建详情页时运行详情是 404，页面改调待审部署接口，只渲染一张待审部署卡片。
- **审计**（系统链）：`environment.created` / `environment.updated`（改规则、改审查者、增删分支规则都是它，载荷带 `changed`）/ `environment.deleted` / `environment.secret_stored` / `environment.secret_deleted` / `environment.variable_stored` / `environment.variable_deleted`；载荷里不出现密钥的明文与密文，只有环境编号与密钥名。批准 / 拒绝与绕过记在 run 自己的链上：`run.deployment_reviewed`（actor = 审查者，载荷 `{environments, state, comment}`）、`run.deployment_bypassed`（actor = 管理员，载荷 `{environments, comment}`）。
- **没做的**：部署记录页面、第三方的部署保护规则、「只允许受保护的分支」这一条规则、组织级的配置变量（要先定组织管理员的角色；仓库级的 12-08 已做）。

**工位组与多租户**（12-08 增，对照 GitHub Actions 的 runner 组；迁移 018：新表 `worker_groups` / `worker_group_repositories`，`workers` / `join_tickets` / `tasks` 各加一列 `worker_group_id`；代码 `ohpcd-kernel/control/worker_groups/service.go`、`ohpcd-kernel/control/lease/repo.go` 的认领 SQL、`ohpcd-kernel/control/registry/service.go` 的登记、`ohpcd-ci/internal/control/runs/service.go` 的 `advance` 与 `CreateRun`；取舍见 ADR-006；路由见上表）。此前控制面里工位只属于租户：同一租户内任何在线的工位都能领任何仓库的构建，也没有办法把某台工位专门留给某些仓库。

- **组**：属于租户，名字不分大小写、最长 64 个字符、租户内唯一。一个工位同一时间只在一个组里（同 GitHub）。组决定组里的工位能领哪些仓库的构建：
  - `visibility = all`（全部仓库）：组里的工位能领本租户全部仓库的构建；
  - `visibility = selected`（选定的仓库，新建时的缺省）：只领授权给这个组的仓库的构建。授权清单由管理员维护，每个组最多 500 个仓库。要让一个组对全部仓库可用，得明确写 `visibility: all`。
- **默认组**：每个租户始终有一个默认组，票据没指定组时登记出来的工位进默认组。默认组不能删除、不能取消默认——把另一个组设为默认，原来那个自动不再是默认（审计载荷带 `previous_default_group_id`）。升级到迁移 018 时给每个已有租户建一个名为 `Default`、对全部仓库开放的默认组，现有工位全部放进去（对它们来说新的认领条件恒成立，认领结果与排序不变；已在 017 形态的旧数据上验证）；新租户建立时同时为它建默认组。两处同时「设为默认」由部分唯一索引 `worker_groups_one_default_per_tenant` 兜底，输家拿到 409 `default_group_exists`。
- **认领规则**（`POST /v1/runners/claim`，请求不变）：工位只领「它所在的组用得上的仓库」的任务——组对全部仓库开放，或任务不属于任何仓库，或任务的仓库授权给了这个组；任务指定了组时，只有这个组里的工位能领。组由控制面在认领时连着工位行一起读出来，**Runner 的登记、认领、令牌都不带组——客户端不声明自己的权限**。
- **`runs-on: {group: <组名>, labels: [...]}`**（对照 GitHub 的 `runs-on.group` 与 `labels`）：把作业派给指定的组，可以只写组、不写标签；组名不能是表达式（这一版）。作业要开始时控制面核对这个组：组不存在、或组只对选定的仓库开放而仓库不在其中 → 这个作业**以失败结束**并写明原因（结论 `failure`，`error` 是 `jobs.<id>.runs-on.group 指定的工位组不存在: <组名>` 或 `jobs.<id>.runs-on.group 工位组 <组名> 只对选定的仓库开放，这个仓库不在其中`），依赖它的下游作业照常跳过——同 GitHub 上作业找不到可用的 runner，这里不让它干等。作业对象带 `runs_on_group`，任务行记下组（`tasks.worker_group_id`）。
- **谁来管理**：建组、改组、删组、授权仓库、移组、签发票据、工位列表都**只有管理员**，而且只认门户登录（服务令牌不行）：哪些工位给哪些仓库用是平台层面的决定，该由人来定。每次改动都写审计：组的增删改与授权变更记在系统链（`worker_group.created` / `worker_group.updated`（载荷 `changes` 是 `{字段: [旧, 新]}`）/ `worker_group.deleted` / `worker_group.repositories_updated`），移组记在工位自己的链上（`worker_group.moved`）；被拒绝的修改不留事件。
- **建构建归哪个租户**（同 GitHub：一次运行属于触发它的那个仓库，仓库在谁名下它就归谁）。此前按仓库名建的构建一律记在请求体给的 `tenant_id` 下，仓库登记在别的租户时会把运行挂错地方：
  - 按 `repo_id` 建：用仓库自己的租户；体里另给了 `tenant_id` 时必须一致，否则 422。
  - 按仓库名建（接入层建构建就是这样）：仓库已登记在指明的 `tenant_id` 下 → 归它；指明的租户下没有 → 422「仓库 X 不属于该租户」。没给 `tenant_id` 时：默认租户登记了这个仓库就归默认租户；否则只有一家租户登记了它时归那一家；登记在多家租户下时分不清归谁 → 422「仓库 X 登记在多个租户下，建 run 必须指明 tenant_id」。
  - 仓库没登记过：给了 `tenant_id`（或有默认租户）就在那个租户下登记并归它；既没给 `tenant_id` 又没有默认租户 → 422「按仓库名建 run 必须给 tenant_id（或配置默认租户）」。
- **没做的**：GitHub 另有企业级的 runner 组（组织之上还有一层），本平台的多租户对应组织、没有再往上的层级；工作流里按表达式写组名。

**仓库成员、角色与公开仓库的展示范围**（12-15 增，对照 GitHub 的仓库协作者与公开仓库的 Actions 页；ADR-008；迁移 029：新表 `repo_members`（仓库编号、用户名原样与小写各一份、角色、谁加的、何时加的；仓库 + 小写用户名唯一，仓库删除时级联），`repositories` 加 `platform_public`（可空：平台上公开 / 私有 / 不知道）、`public_listing`（缺省 false）、`visibility_checked_at`；迁移按 `requested_by` 把已有仓库的申请人回填成负责人，可重复执行。代码 `ohpcd-kernel/control/authz`（权限表与判定）、`ohpcd-kernel/control/repos`（成员、对外展示、登记票据、本仓库的工位与接入进度；单条读接口的集中判定也在这里）、`ohpcd-kernel/control/registry` 的 `MemberVisible`（列表按可见范围过滤的那一句，仓库 / 构建 / 任务 / 工位四处共用）；路由见上表）。此前一个仓库只认申请人一个人：可见范围是「申请人本人」这一条 SQL 条件，写操作是「申请人本人或管理员」，角色与权限之间没有一张集中的表。

- **谁能看、谁能动**：看得到一个仓库的，是平台管理员、服务令牌和它的成员（成员表里有这个人，或他就是申请人——申请人永远是负责人）；其余人 404，与对象不存在时一字不差。动手的权限按角色定：负责人 > 维护者 > 只读成员（逐级继承），对应关系是代码里的一份常量（`read` / `operate` / `secrets` / `members` / `admin` 五项，表见 ADR-008）；是成员但角色不够 → 403 `repository_role_insufficient`，错误详情里指出需要哪项权限。上面各条写「仓库申请人本人或 admin」的接口，自 12-15 起按这项权限判定：续期、签发登记票据、设置对外展示要 `admin`；密钥、变量、Webhook 密钥要 `secrets`；手动触发、重新触发、重新运行、取消、放行等放行的 run、批准 / 拒绝待审查的部署、启用 / 停用工作流、环境与部署保护要 `operate`；列出与读取只要看得到这个仓库。平台管理员、服务令牌与申请人的能力与之前相同。
- **成员名单**：能改的只有负责人与平台管理员；申请人不能被移除或降级，仓库里最后一个负责人不能被移除或降级。用户名不分大小写；可以加一个还没登录过本平台的人，登录之后即生效。
- **对外展示**：批准接入那一刻，控制面向接入层问一次这个仓库在托管平台上是公开还是私有（问不出结果不影响批准），记在仓库行上；之后由已有的刷新循环与手动重新识别更新。**对外展示 = 平台上是公开 且 没被关掉 且 仓库可用**（被停用或已到期的仓库不对外展示，恢复或续期之后自动恢复）：识别结果是公开时，批准那一刻就打开；识别结果是私有的不展示，也不能由人设成展示（409 `repository_not_public`）。负责人可以关掉、也可以再打开（平台上是公开的才行），平台管理员两个方向都能设；重新识别成私有时展示随之关闭；识别不出来（接入层连不上、平台限流）时只是暂时不展示，负责人「对外展示」的设置保留，下一次识别成公开就自动恢复。比 ADR 的文字更具体的一条细则：批准时接入层没答上来的仓库，之后第一次识别成公开时自动打开展示；除此之外，重新识别不替负责人打开他已经关掉的展示。
- **匿名只读**：四条接口（见上表）没有身份依赖，只回答对外展示的仓库；应答形状与登录后的对应接口相同（作业清单随构建详情一起返回，不单独开接口；与登录后的那份只差一处——作业清单里每一项不带作业的输出 `outputs`），日志的分段上限更小（200 行 / 256 KiB）。此外有一条只给汇总数字的 `GET /v1/public/runs/summary`（12-21 增，CI 功能包登记），同样匿名、同样只算对外展示的仓库。
- **审计**：`repo_member_added` / `repo_member_updated` / `repo_member_removed` / `repo_visibility_updated`（系统链）；负责人签发的登记票据记在已有的 `ticket.created` 里（载荷多带 `repo_id`）。已登录的用户在某次请求里因为不可见（404）或角色不够（403）被拒时另记一条 `authz_denied`（谁、哪条路由、原因、涉及的仓库与需要的权限）；匿名的请求、工位与服务令牌的请求、在身份依赖那一层就被挡回的（401 / 403 forbidden）不记。
- **没做的**：平台管理员仍在配置名单里（没有搬进数据库与管理界面）；匿名接口的按 IP 限流放在反向代理上做。

**每个仓库自己的平台访问令牌**（12-15 增；ADR-009；迁移 030：新表 `repo_access_request_tokens`（申请附带的令牌，申请编号为主键，申请删除时级联）与 `repo_forge_tokens`（仓库自己的令牌，仓库编号为主键，仓库删除时级联；另记谁在何时设置）；两表的密文三列与 `repository_webhook_keys` 相同，用凭证库的 `Encrypt` / `Decrypt`。代码 `ohpcd-kernel/control/repos` 的 `forge_token.go` / `forge_token_pg.go`，路由见上表；接入层一侧在 `ohpcd-ci/internal/ingress/forge_token.go`）。此前接入层对所有的 AtomGit 仓库用同一枚平台级令牌（配置 `OHPCD_WEBHOOK_ATOMGIT_TOKEN`），要由管理员写在服务器上。用户 12-15 决定：令牌由接入仓库的人在页面上填写、平台按仓库保存，并且先把这一项改好再继续上线。

- **流程**：申请接入时（或申请待审期间）填写这个仓库的访问令牌 → 控制面加密后挂在申请上 → 批准时转到仓库名下（仓库原来有一枚的被替换）、驳回或撤回时删掉。已接入的仓库在设置里替换或删除。接入层处理某个仓库的请求之前按仓库向控制面取（`GET /v1/forge-token`），缓存 30 秒；没有、或者没取到时用配置里那一枚。于是替换、删除令牌与仓库停用最迟 30 秒对接入层生效。
- **明文只在两处**：收到请求、加密之前，以及给接入层的那一条接口里解密之后。门户的接口只回答「有没有、什么时候、谁设置的」；审计的载荷里只有编号与仓库名；接入层把取到的令牌登记进日志脱敏表。库测试与接口测试都核对「应答与审计里不出现令牌」。
- **权限**：看状态只要看得到这个仓库（`read`）；替换与删除要 `secrets`（负责人、维护者、平台管理员）；申请上的那一枚只认申请人本人写，申请人本人与管理员可看。别人对同一个对象得到的是 404，与对象不存在时一字不差。
- **不在提交时验证令牌**：填写时不向托管平台核对这枚令牌能不能读到这个仓库（不在请求路径上访问外部平台）。识别不出公开还是私有的仓库照常可以批准，之后在设置里换一枚即可。
- **配置里的平台级令牌**：`OHPCD_WEBHOOK_ATOMGIT_TOKEN` 仍是可选项，只在没有仓库自己的令牌时使用；生产上可以不配。

**降级任务派给谁、谁能改最低隔离级别**（12-17 增，放权第二批；迁移 031：`workers` 加 `registered_by`（可空：登记这台工位的人），并按审计记录 `worker.registered` 与票据的签发人回填能查到的旧工位，查不到的留空。代码 `ohpcd-kernel/control/registry/registrant.go`（登记人）、`ohpcd-kernel/control/domain/isolation.go`（规则）、`ohpcd-kernel/control/lease/delegation.go`（认领语句里的闸门）、`ohpcd-kernel/control/repos/delegation_pg.go`（改级别的前提与接入进度）；路由见上表）。此前一个仓库的最低隔离级别只能由平台管理员来改，而降级任务（隔离要求不是 strong）没有内核级的边界——作业与 Runner 是同一个系统用户——却会被派给任何一台隔离级别够得上的工位，包括别的仓库的人登记的工位。

- **登记人**：工位第一次登记时记下所用票据的签发人——负责人经 `POST /v1/repo-access/{repo_id}/join-tickets` 签发的票据，签发人就是这位负责人；平台管理员签发的票据，签发人是平台管理员。只有签发人为空的票据（服务层 `created_by` 为空）登记出来的工位没有登记人；运维用的小命令 `ohpcd-scheduler control issue-ticket` 签出的票据总带着签发人（等于 `--note`，缺省是命令名 `ohpcd-scheduler control issue-ticket`），用它登记的工位的登记人就是这段文字。重新登记不改它。迁移 031 之前登记、又查不到签发人的工位没有登记人，领不到任何仓库的降级任务；平台管理员可以用 `PATCH /v1/workers/{worker_id}`（请求体另带 `registered_by`）给它补写，审计 `worker.registrant_assigned`。
- **认领**：属于某个仓库、隔离要求不是 strong 的任务只派给两类工位——(a) 仓库负责人自己登记的工位：登记人是仓库的申请人，或者成员表里角色为 `owner` 的成员；(b) 平台运营的公共机器：登记人是平台管理员，并且所在的工位组对全部仓库开放。别的工位领不到，即使隔离级别、能力、工位组都够得上；隔离要求是 strong 的任务、不属于任何仓库的任务照旧。规则在认领语句里执行，Runner 的请求不变；排队原因对这种作业给出 `registrant`。
- **改最低隔离级别**：平台管理员可以改任何仓库；仓库负责人（申请人，或角色为 `owner` 的成员）可以改自己的仓库（`PUT /v1/repo-access/{repo_id}/min-isolation-level`），维护者与只读成员 403、不是成员 404。往下降到 strong 以下（strong → workspace / degraded、workspace → degraded）之前，仓库要先有一台够得着目标级别、所在的组用得上这个仓库、并且属于上面两类的工位，否则 409 `no_delegated_worker`（文案提示先登记一台自己的工位，或者等平台提供公共机器）；往上收紧不受限。接入进度里的 `isolation.can_change` / `isolation.lowerable` 告诉门户能不能改、现在真降得下去的是哪几级。

**清理未完成的工位**（12-17 增；协议 1.4 的控制面一侧；迁移 032：`workers` 加 `cleaning`（布尔，缺省 false）。代码 `ohpcd-kernel/control/registry/registrant.go` 的 `SetWorkerRuntime`、`ohpcd-kernel/control/api/handlers_runners.go` 的心跳与认领）。Runner 的任务目录清不掉时如实上报，并在工位级心跳里带 `cleaning: true`；控制面据此把工位标成「清理未完成」——不派任务（认领立刻回空并带 `cleaning: true`），清干净之后的那一次心跳不再带这个键，控制面据此把状态清掉。同一个心跳里的 `runner_version` 用来刷新工位的版本号。讲 1.3 及更早的 Runner 不带这两项，行为与从前完全一样。任务自己的清理结果（`cleaned`，没清掉时另有 `clean_error`）原样记在 `tasks.progress` 里，任务详情里另给一份 `cleaned`；它只是如实记录，不改变任务的结论。

## 8. 前端控制台（开发线 web）

Next.js 14（门户的前端工程），全部为**超管独占**的客户端渲染页（沿用 `/admin/status` 的写法：`useUser()` + `isSuperAdmin` 门控、`data-testid`、15 秒轮询、`visibilitychange` 暂停）。

- **调用层** `src/lib/control/client.ts`：浏览器端相对路径 `/control-api/<path>`（`next.config.mjs` 增加 rewrite → `${CONTROL_API_BASE}/v1/<path>`，默认 `http://127.0.0.1:8091`）；SSR 直连 `CONTROL_API_BASE`；自动附 Bearer（复用 `getToken()`）；信封解包，`ok=false` 抛 `ApiError`。
- **页面**（`src/app/admin/control/`）：
  - `page.tsx` 看板：状态分布、DLQ、waiting_human、verifying、在线工位、成本合计；最近 20 条任务。
  - `tasks/page.tsx` 列表：按状态/工位/租户筛选、task_id 搜索；`tasks/[task_id]/page.tsx` 详情：状态时间线（audit 事件）、租约（owner/token/过期）、成本、验收结论、**审计链校验按钮与结果**。
  - `workers/page.tsx`：心跳时间、隔离级别徽标（strong/workspace/degraded）、并发占用/上限、能力标签、版本、在线状态。
  - `approvals/page.tsx`：待审队列（动作/目标/理由/风险/注入筛查信号）+ 批准/拒绝（拒绝必须填理由）。
- `/admin` 侧栏加「控制台」入口；`middleware.ts` 不需要改（路径在 /admin 下已受保护）。
- e2e：控制台页面的端到端测试，Playwright 拦截 `/control-api/**` 注入固定响应（与 `batch1130.e2e.mjs` 同一套登录桩与 WebSocket 拦截），断言关键 DOM；另加一条对联调环境里真实控制面的冒烟（提交任务 → 列表可见）。
- 视觉：沿用 `v6.css` 既有 token；不新增配色；徽标用现有 `.badge` 类。

**裁决（12-01 晚）· 入口按环境探测**：鸣谢页脚那次出包把控制台页面一并带上了生产（整棵前端树同一个构建包同时上测试环境与生产，构建期开关区分不了环境）。生产上线前闸门没过、控制面没部署，所以入口改为**浏览器端运行时探测**：控制面新增公开探针 `GET /v1/healthz`（与 `/healthz` 同体：不带令牌、不碰库、不记审计），前端 `useControlAvailable()` 探一次（模块级缓存，整页刷新重探）；侧栏入口 `<ControlNavEntry>` 只对超管、且探测通过才渲染；`/admin/control/layout.tsx` 在未开通时整页不挂载（页面一挂载就会轮询）、显示「本环境尚未开通控制台」。生产部署控制面后入口自动出现，不用重新出包。控制面还没有部署的环境里，探测本身会回一条 500（Next rewrite 上游 ECONNREFUSED），只对超管访问 `/admin` 时发生，控制面部署以后消失。环境核对另有一个脚本（控制面还没有部署的环境用 `EXPECT=down`，已经部署的用 `EXPECT=up`）。


## 9. 端到端验收（AC-M0-1~12，开发线 api）

验收用例在 HTTP 层模拟真实调用方（Go 版在 `ohpcd-kernel/control/api` 的 `acceptance_cases_pgtest_test.go` 与 `acceptance_verifier_pgtest_test.go`）。下表是 2026-12-01 的验收记录：当时 14 个测试全过。

| AC | 结果 | 证据 |
|---|---|---|
| M0-1 批处理闭环 | ✅ | 20 个任务 claim→start→report→artifact→result→验收，100% completed；每条链校验通过 |
| M0-2 并发认领 | ✅ | 5 工位 × 4 次并发认领 → 20 个 task_id 无重复；`/v1/stats` 与三表相符 |
| M0-3 崩溃恢复 | ✅ | TTL 1s 过期 → `tick()` 回收（fencing 1→2，不计次）→ 重派；旧主 4 种回写全部 409 |
| M0-4 独立验收 | ✅ | 自报成功但断言不过 → `queued, attempts=1`；断言通过 → `completed` |
| M0-5 重试与 DLQ | ✅ | 连续 3 次不过 → `dead_letter`，退避 30s/120s/600s；死信后再领不到 |
| M0-6 人工审批 | ✅ | `publish` → `waiting_human`；批准回 `running` 且同代 token 可继续；拒绝 → `dead_letter`；普通用户 403；疑似注入 `auto_rejected`、原文不入链 |
| M0-7 预算熔断 | ✅ | `enforce` → `dead_letter`（`budget_exceeded`）+ 审计；之后不再发 key |
| M0-8 凭证最小化 | ✅ | scoped token 换到明文并入审计；认领响应 / 详情 / 审计 / `tasks` 整行明文 0 次；报结果后 401；`secrets` 只有密文 |
| M0-9 沙箱清理 | ✅（控制面部分） | 终态后 `credential_grants` 0 条 active；工位侧一次性目录由 Runner 验收（P2） |
| M0-10 审计链 | ✅ | 篡改 seq=3 的 payload → `ok=false, broken_at_seq=3, payload_digest_mismatch`；删一条 → `broken_at_seq=4` |
| M0-11 成本一致 | ✅ | 详情 `cost` 与 `/v1/stats` 合计、SQL 聚合三处一致 |
| M0-12 双接入路径 | ✅ | strong(linux) + degraded(harmonyos) 注册准确；默认任务 degraded 领到 `null`；受信任来源的 degraded 任务可领 |

验收抓到并修掉的两个缺陷：①协议缺 `POST /v1/runners/tasks/{id}/start`——任务在 HTTP 层永远停在 `claimed`，result / fail / ask-approval 必然 409（RFC 已补 §3.3）；②`complete()` 没清租约列（已修）。顺手修掉：过期重派路径 `infra_failures` 从不递增（`max×3` 兜底永远不触发）；产物上传先落盘后校验（旧主可覆盖磁盘产物，改为先校验再落盘）。

## 迁入时删去的小节

没有整节删去。第 1 节「通用约定」里只对 Python 实现有意义的三条（运行测试的命令、代码风格门禁、数据库驱动 asyncpg 的参数写法）没有迁入，「迁移」一条里登记脚本的说法也去掉了；其余约定的内容不变。

零星的改动还有这些，规则本身都没有改：

- 各处指向 Python 源码的路径改成了 Go 模块里的路径，写成代码位置的函数名改成 Go 版对应的名字；只说明入参与行为的函数签名沿用原来的记法。
- 去掉了只对 Python 实现有意义的库名与工具名，换成不依赖具体实现的说法。
- 「手动触发入口」一节里说明旧版接入层不认 `provider` 这个键的一句删去；注册与签发票据几处「Python 版不检查、Go 版检查」的对比只留下现在的做法（Python 版已退役）。
- 第 9 节开头写的测试文件路径改成了 Go 版验收用例所在的位置，Python 全套测试的条数不再列出。
- 第 0 节是 Python 版开发期间的进度记录，除个别路径外保留原文；里面的提交号和日期都是当时的记录，环境叫法已统一成中性说法。
