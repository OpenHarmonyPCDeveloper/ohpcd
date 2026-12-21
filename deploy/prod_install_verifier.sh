#!/usr/bin/env bash
# prod_install_verifier.sh —— 在生产上首次安装持续集成新链路的验收器（ohpcd-scheduler verifier，常驻进程，不监听端口）。
#
# 验收器是独立的一环：工位报告任务结果之后，由它核对结果、写验收证据，再把结论交给控制面；只有经过这一步，
# 任务才会变成「已完成」。没有验收器，任务会一直停在「待验收」。
# 它连数据库用的是权限受限的角色 ohpcd_verifier：能读任务、写验收证据和审计记录，不能改任务的状态。
#
# 用法（以 root 运行；先装好控制面）：
#   bash prod_install_verifier.sh            默认演练（只检查、只打印）
#   bash prod_install_verifier.sh --apply    真正安装
#
# --apply 依次做：
#   1. 执行前检查：控制面在运行；迁移已经应用（验收器要读写的表都在）；验收器确实还没有装过。
#      没有通过时不改动任何东西。
#   2. 建数据库角色 ohpcd_verifier（口令在服务器上随机生成：建角色的语句里不带口令，口令用单独的一条语句设置，
#      经标准输入交给 psql，不进命令行、不进输出），按最小权限授权。授权语句与仓库里
#      deploy/verifier-role.sql 的内容相同。
#   3. 写环境文件 /etc/ohpcd-scheduler/verifier.env（root:ohpcdctl，0640）：内容取自控制面的环境文件，
#      只把连库用的那一条（OHPCD_CONTROL_DB_URL）换成验收器角色自己的。
#   4. 装系统单元 ohpcd-scheduler-verifier.service。
#   5. 以服务用户的身份做配置自检（verifier --dry-run），再启动服务并设为开机自启。
#   6. 内容级核对：服务在运行；用验收器的配置跑一轮（verifier --once）能连上库；
#      角色权限符合最小权限（能读 tasks，不能改 tasks，能写 verifications）。
#   第 2 步之后任何一步没有通过：自动停掉并撤下系统单元与环境文件，以非 0 退出。数据库角色会保留，脚本结尾打印处理办法。
#
# 风险：会在生产上新建数据库角色、环境文件和系统服务。
#       第一次使用前先在测试机上演练，启动后要看一眼它的日志（journalctl -u ohpcd-scheduler-verifier.service）。
#       带 --apply 的完整演练只能在一次性的虚拟机里做到底：测试机上有同名的数据库角色。

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prod_common.sh"

if ! prod_parse_flags "$@"; then prod_usage; exit 0; fi
[ "${#PROD_REST[@]}" -eq 0 ] || die "不认识的参数：${PROD_REST[*]}（--help 看用法）"

set -euo pipefail

VERIFIER_PW=""          # 验收器角色的口令：只在内存与环境文件里，不输出
DONE_ENV=0 DONE_UNIT=0 DONE_ROLE=0

# check_prerequisites：控制面、迁移、是否已装过。
check_prerequisites() {
  local bad=0 need t missing=""
  if [ "$(http_body "http://127.0.0.1:$PROD_CONTROL_PORT/healthz")" != "$PROD_WANT_HEALTH" ]; then
    die "控制面没有在运行，或者它的 /healthz 正文不对。先用 prod_install_control.sh 装好（或修好）控制面"
  fi
  note "[通过] 控制面在运行（/healthz 正文正确）"
  [ -r "$PROD_CONTROL_ENV" ] || die "读不到控制面的环境文件 $PROD_CONTROL_ENV"
  id "$PROD_CONTROL_USER" >/dev/null 2>&1 || die "缺少服务用户 $PROD_CONTROL_USER（控制面没有装好）"
  # 验收器要读写的表必须都已经建好
  for t in tasks tenants verifications audit_chains audit_events audit_anchors audit_anchor_leaves repositories workers leases; do
    [ "$(pg_sql "select to_regclass('public.$t') is not null")" = "t" ] || missing="$missing $t"
  done
  [ -z "$missing" ] || die "控制面的库里还没有这些表：$missing。迁移没有应用完整，先在控制面上跑一次迁移"
  note "[通过] 验收器要读写的表都在"
  [ ! -e "$PROD_UNIT_DIR/$PROD_VERIFIER_UNIT" ] || { warn "系统单元 $PROD_VERIFIER_UNIT 已经存在"; bad=1; }
  [ ! -e "$PROD_VERIFIER_ENV" ] || { warn "环境文件 $PROD_VERIFIER_ENV 已经存在"; bad=1; }
  pg_role_exists "$PROD_VERIFIER_DB_ROLE" && { warn "数据库角色 $PROD_VERIFIER_DB_ROLE 已经存在"; bad=1; } || true
  [ "$bad" = 0 ] || die "验收器已经装过（或上次安装没有完成），这不是首次安装。升级用 prod_upgrade_control.sh"
  check_secret_generator
}

# create_role：建验收器的数据库角色。口令在服务器上生成，经标准输入交给 psql。
# 分成两条语句：建角色的语句里不带口令（它出错时——例如角色已经存在——出错的语句里没有口令；PostgreSQL 的服务端日志
# 默认会记下出错的语句），口令用单独的 ALTER ROLE 设置。
create_role() {
  local pw
  if [ "$PROD_DRY_RUN" = 1 ]; then
    printf '[演练] 以 postgres 的身份建角色 %s（语句里不带口令）、给它设口令（随机生成，不输出）\n' "$PROD_VERIFIER_DB_ROLE"
    VERIFIER_PW="演练"
    return 0
  fi
  pw="$(gen_secret)"
  pg_admin -w "CREATE ROLE $PROD_VERIFIER_DB_ROLE LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 5;" \
    || die "建角色 $PROD_VERIFIER_DB_ROLE 没有成功（见上面打码后的输出）"
  DONE_ROLE=1
  pg_admin -w "ALTER ROLE $PROD_VERIFIER_DB_ROLE PASSWORD '$pw';" \
    || die "给角色 $PROD_VERIFIER_DB_ROLE 设口令没有成功（角色已经建成，见上面打码后的输出）"
  VERIFIER_PW="$pw"
  note "已建角色 $PROD_VERIFIER_DB_ROLE（口令没有输出）"
}

# grant_least_privilege：以库的属主身份授权（权限只有属主给得出来）。语句与 verifier-role.sql 相同，可以重复执行。
grant_least_privilege() {
  local sql
  sql="SET ROLE $PROD_DB_ROLE;
REVOKE ALL ON tasks, tenants, repositories, workers, leases, verifications, audit_chains, audit_events, audit_anchors, audit_anchor_leaves FROM $PROD_VERIFIER_DB_ROLE;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM $PROD_VERIFIER_DB_ROLE;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM $PROD_VERIFIER_DB_ROLE;
REVOKE CREATE ON SCHEMA public FROM $PROD_VERIFIER_DB_ROLE;
GRANT USAGE ON SCHEMA public TO $PROD_VERIFIER_DB_ROLE;
GRANT SELECT ON tasks, tenants TO $PROD_VERIFIER_DB_ROLE;
GRANT INSERT, UPDATE, SELECT ON verifications TO $PROD_VERIFIER_DB_ROLE;
GRANT SELECT, INSERT, UPDATE ON audit_chains, audit_events TO $PROD_VERIFIER_DB_ROLE;
GRANT SELECT ON audit_anchors, audit_anchor_leaves TO $PROD_VERIFIER_DB_ROLE;
RESET ROLE;"
  if [ "$PROD_DRY_RUN" = 1 ]; then
    printf '[演练] 以 %s 的身份对 %s 按最小权限授权（读 tasks、tenants；写 verifications 与审计表；不能改 tasks）\n' "$PROD_DB_ROLE" "$PROD_VERIFIER_DB_ROLE"
    return 0
  fi
  pg_sql -w "$sql" || die "授权没有成功（见上面打码后的输出）"
  note "已对 $PROD_VERIFIER_DB_ROLE 完成最小权限授权"
}

# render_env：验收器的环境文件内容，写到标准输出。里面有密钥，只能交给 write_env_file，不能打印。
render_env() {
  local line key
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    key="${line%%=*}"
    if [ "$key" = OHPCD_CONTROL_DB_URL ]; then
      printf 'OHPCD_CONTROL_DB_URL=%s\n' "$(db_dsn "$PROD_VERIFIER_DB_ROLE" "$VERIFIER_PW")"
    else
      printf '%s\n' "$line"
    fi
  done < "$PROD_CONTROL_ENV"
  return 0
}

render_unit() {
  cat <<EOF
[Unit]
Description=OHPCD CI verifier (ohpcd-scheduler verifier)
After=network-online.target $PG_UNIT $PROD_CONTROL_UNIT
Wants=network-online.target $PG_UNIT

[Service]
Type=exec
User=$PROD_CONTROL_USER
Group=$PROD_CONTROL_USER
WorkingDirectory=$PROD_APP_DIR
EnvironmentFile=$PROD_VERIFIER_ENV
ExecStart=$PROD_BIN verifier
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=true
LockPersonality=true
MemoryDenyWriteExecute=true
ReadOnlyPaths=$PROD_APP_DIR
StateDirectory=ohpcd-control
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
}

# self_check：verifier --dry-run 只打印配置摘要、不连库；配置不合格会以非 0 退出。
self_check() {
  local out
  out="$(svc_exec "$PROD_CONTROL_USER" "$PROD_VERIFIER_ENV" verifier --dry-run)" \
    || { printf '%s\n' "$out" >&2; return 1; }
  note "配置自检（verifier --dry-run）：$(printf '%s' "$out" | head -n 1)"
}

verify_running() {
  local out rc=0 line=""
  if unit_active "$PROD_VERIFIER_UNIT" && unit_enabled "$PROD_VERIFIER_UNIT"; then
    note "[通过] $PROD_VERIFIER_UNIT 在运行，已设为开机自启"
  else
    warn "[未过] $PROD_VERIFIER_UNIT 没有在运行或没有设为开机自启"; rc=1
  fi
  # 用验收器的配置跑一轮：证明它用受限角色连得上库、读得到产物目录。
  # verifier --once 先打印启动摘要（「verifier 启动: …」），最后才打印这一轮的结果：显示的是结果那一行，不是启动摘要。
  if out="$(svc_exec "$PROD_CONTROL_USER" "$PROD_VERIFIER_ENV" verifier --once)"; then
    line="$(printf '%s\n' "$out" | grep -F -- 'verifier 一轮结束' | head -n 1 || true)"
    [ -n "$line" ] || line="$(printf '%s\n' "$out" | head -n 1 || true)"
    note "[通过] 以验收器的配置跑了一轮（verifier --once）：$line"
  else
    printf '%s\n' "$out" >&2
    warn "[未过] 以验收器的配置跑一轮没有成功（见上面打码后的输出）"; rc=1
  fi
  local priv
  priv="$(pg_sql "select has_table_privilege('$PROD_VERIFIER_DB_ROLE', 'tasks', 'SELECT'), has_table_privilege('$PROD_VERIFIER_DB_ROLE', 'tasks', 'UPDATE'), has_table_privilege('$PROD_VERIFIER_DB_ROLE', 'verifications', 'INSERT')")"
  if [ "$priv" = "t|f|t" ]; then
    note "[通过] 角色权限：能读 tasks，不能改 tasks，能写 verifications"
  else
    warn "[未过] 角色权限不对：读 tasks、改 tasks、写 verifications = ${priv:-查不出来}（应为 t|f|t）"; rc=1
  fi
  return "$rc"
}

rollback_install() {
  set +e
  trap - EXIT
  local d="$PROD_RUN_DIR/undo"
  install -d -m 0700 -o root -g root "$PROD_BACKUP_ROOT" "$PROD_RUN_DIR"
  install -d -m 0700 "$d"
  echo "!! 安装没有完成，正在回退……" >&2
  if [ "$DONE_UNIT" = 1 ]; then
    systemctl disable --now "$PROD_VERIFIER_UNIT" 2>/dev/null
    mv -f -- "$PROD_UNIT_DIR/$PROD_VERIFIER_UNIT" "$d/"
    systemctl daemon-reload 2>/dev/null
    echo "   已停止并撤下系统单元 $PROD_VERIFIER_UNIT（文件移到 $d）" >&2
  fi
  if [ "$DONE_ENV" = 1 ]; then
    mv -f -- "$PROD_VERIFIER_ENV" "$d/"
    echo "   已把环境文件移到 $d（root 专属，里面是密钥）" >&2
  fi
  if [ "$DONE_ROLE" = 1 ]; then
    echo "   保留、没有自动删除的东西：数据库角色 $PROD_VERIFIER_DB_ROLE。" >&2
    echo "   再次安装之前：确认不要这个角色后手工执行 runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -d postgres -c 'DROP ROLE $PROD_VERIFIER_DB_ROLE;'" >&2
  fi
  echo "   这次的备份目录：$PROD_RUN_DIR" >&2
  exit 1
}

on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$PROD_DRY_RUN" = 0 ] && [ "$DONE_ENV$DONE_UNIT$DONE_ROLE" != "000" ]; then
    rollback_install
  fi
  return "$rc"
}
trap on_exit EXIT

PG_UNIT="$(pg_unit_name)"

prod_mode_line
need_root
need_cmds curl ss install stat systemctl
log "1. 执行前检查（没有通过时不改动任何东西）"
check_prerequisites
log "执行前检查通过。"

log "2. 数据库角色与授权"
create_role
grant_least_privilege

log "3. 环境文件"
ENV_CONTENT="$(render_env)"
empty="$(env_empty_keys "$ENV_CONTENT" OHPCD_CONTROL_APPROVER_USERNAMES OHPCD_CONTROL_WEBHOOK_BASE_URL)"
[ -z "$empty" ] || die "拼出来的环境文件里有空的键：$empty"
if [ "$PROD_DRY_RUN" = 0 ]; then backup_begin; fi
printf '%s\n' "$ENV_CONTENT" | write_env_file "$PROD_VERIFIER_ENV" "$PROD_CONTROL_USER"
DONE_ENV=1

log "4. 系统单元"
UNIT_CONTENT="$(render_unit)"
printf '%s\n' "$UNIT_CONTENT" | write_unit "$PROD_VERIFIER_UNIT"
DONE_UNIT=1

if [ "$PROD_DRY_RUN" = 1 ]; then
  log "5. 自检与启动"
  printf '[演练] 以 %s 的身份运行 ohpcd-scheduler verifier --dry-run\n' "$PROD_CONTROL_USER"
  printf '[演练] systemctl daemon-reload && systemctl enable --now %s\n' "$PROD_VERIFIER_UNIT"
  log "6. 核对（正式执行时逐项做）"
  note "$PROD_VERIFIER_UNIT 在运行并已设为开机自启；verifier --once 能跑完一轮；角色权限为「读 tasks、不能改 tasks、写 verifications」"
  log "演练结束：没有改动任何东西。确认无误后加 --apply 执行。"
  exit 0
fi

log "5. 自检与启动"
self_check || die "配置自检没有通过"
run systemctl daemon-reload
run systemctl enable --now "$PROD_VERIFIER_UNIT"
sleep 1

log "6. 内容级核对"
verify_running || die "启动之后的核对没有全部通过"

manifest_write "$PROD_RUN_DIR/md5-after.txt" "$PROD_BIN" "$PROD_UNIT_DIR/$PROD_VERIFIER_UNIT" "$PROD_VERIFIER_ENV"
log "验收器安装完成。"
note "服务：$PROD_VERIFIER_UNIT（常驻，不监听端口，用户 $PROD_CONTROL_USER，开机自启）"
note "环境文件：$PROD_VERIFIER_ENV（root:$PROD_CONTROL_USER，0640）；键名：$(env_keys "$PROD_VERIFIER_ENV" | tr '\n' ' ')"
note "数据库角色：$PROD_VERIFIER_DB_ROLE（最小权限）"
note "md5 清单：$PROD_RUN_DIR/md5-after.txt"
note "新链路的三个服务都装好了。下一步：bash prod_verify.sh 做一次整体验证，然后按上线方案进入「预热」。"
report_backups
