#!/usr/bin/env bash
# prod_upgrade_control.sh —— 升级生产上的持续集成新链路。控制面、接入层、验收器共用一个二进制文件，所以一起升级。
#
# 用法（在生产服务器上以 root 运行；先把新二进制上传到服务器上的某个位置）：
#   bash prod_upgrade_control.sh upgrade <新二进制> <它的 sha256> <版本号>
#       不带 --apply：只做检查并打印将要执行的动作（演练；这是默认行为）。
#       加 --apply：真正升级。
#   可选：EXPECT_MIGRATION=<迁移文件名> 环境变量。给了的话，升级之后核对这个迁移已经登记
#         （例如 EXPECT_MIGRATION=025_xxx.sql bash prod_upgrade_control.sh upgrade …）。
#
# upgrade --apply 依次做：
#   1. 执行前检查（这时三个服务照常在跑）：新链路的单元都在运行；新二进制存在、是 x86-64 ELF、哈希与版本号对得上；
#      把它先放成临时文件，再用它以服务用户的身份做控制面与验收器的启动自检（control --check、verifier --dry-run）。
#      接入层的自检（ingress --check）不在这一步做：它会打开接入层自己的小库，所以放到停掉接入层、备份过小库之后（第 4 步）。
#      这些检查没有通过时不改动任何东西（只清掉临时文件）。
#   2. 备份：现在的二进制、三个环境文件、三个单元文件、nginx 站点文件，按原路径存进
#      /var/backups/ohpcd-scheduler/<时间戳>-<进程号>/files/；控制面的库整库导出为 control-before-upgrade-<时间戳>.dump；
#      另存这些文件的 md5 清单。备份目录里的文件只有 root 能读。备份只增不删。
#   3. 确认没有任务处在「上一版二进制不认识的状态」（停服务之前、之后各查一次；有就中止，什么都不改）。
#   4. 依次停掉接入层、验收器、控制面；备份接入层的小库（engine.db 以及同目录的 -wal、-shm 文件，另写一份 md5 清单）；
#      用新二进制做接入层的自检（ingress --check）；原子地替换二进制；用新二进制补迁移（control --migrate）。
#   5. 依次启动控制面、验收器、接入层，每个都做内容级核对（探针正文、端口上监听的是 ohpcd-scheduler、版本、哈希、
#      迁移的登记），并确认三个服务的进程实际运行的文件就是新二进制；最后比对 md5 清单——只应有二进制这一项变化。
#   替换二进制之后任何一步没有通过：自动回退——先停掉三个服务，把上一版二进制与接入层的小库换回去，再按顺序启动、
#   重新核对（包括确认进程实际运行的文件就是上一版），以非 0 退出。库与备份都不动。
#   停服务之后、替换二进制之前没有通过（或被 Ctrl-C、终端断线、终止信号打断）：把服务重新启动并核对，以非 0 退出。
#   替换二进制之后被打断：与上面一样走自动回退。
#
# 注意：迁移不能自动回退。如果新迁移已经执行，而上一版二进制在迁移后的库上跑不起来，就要用第 2 步的库备份恢复，
#       办法见 prod_rollback_control.sh（恢复库会丢掉升级之后产生的数据）。回退之前请先看这两个脚本开头的说明。
#
# 风险：升级期间三个服务会停机（一般十几秒到一分钟）。停机期间工位连不上控制面会自动退避重试；
#       连续失联超过租约时限（5 分钟）的任务才会被收回。停机超过 3 分钟时脚本会在结尾提醒。
#       每次升级生产之前先看一遍不带 --apply 的演练输出；带 --apply 的演练只能在一次性的虚拟机里做。

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prod_common.sh"

if ! prod_parse_flags "$@"; then prod_usage; exit 0; fi
[ "${#PROD_REST[@]}" -ge 1 ] || { prod_usage; die "要指定 upgrade（--help 看用法）"; }
MODE="${PROD_REST[0]}"
NEW="" SHA="" VER=""
case "$MODE" in
  upgrade)
    NEW="${PROD_REST[1]:?upgrade 后面要跟新二进制的路径}"
    SHA="${PROD_REST[2]:?upgrade 后面要跟新二进制的 sha256}"
    VER="${PROD_REST[3]:?upgrade 后面要跟版本号}" ;;
  *) die "不认识的动作：$MODE（只有 upgrade；回退用 prod_rollback_control.sh）" ;;
esac

set -euo pipefail
EXPECT_MIGRATION="${EXPECT_MIGRATION:-}"
NEW_TMP="$PROD_BIN.new"
SWAPPED=0            # 二进制是否已经换成新版（之后出错、被打断都要自动换回去；替换一完成就置 1）
STOPPED=0            # 三个服务是否已经被本脚本停掉（之后出错、被打断都要把它们重新启动；停服务之前就置 1）
INGRESS_DB_TOUCHED=0 # 新二进制是否已经对接入层的小库执行过 ingress --check（执行过就可能改写了它，没有升级成功时要换回备份的那一份）

# have_unit <单元>：这个单元装了。
have_unit() { [ -f "$PROD_UNIT_DIR/$1" ]; }

# AUDIT_FILES：要备份、要做 md5 清单的文件（存在的那些）。用数组保存、按数组传递，路径不会被重新拆分。
# 接入层的小库不在这里：它随着接入层运行随时在变，不能参加「部署前后 md5 一致」的比对；它由 save_ingress_db 另外备份。
AUDIT_FILES=()
collect_audit_files() {
  local f
  AUDIT_FILES=()
  for f in "$PROD_BIN" "$PROD_CONTROL_ENV" "$PROD_INGRESS_ENV" "$PROD_VERIFIER_ENV" \
           "$PROD_UNIT_DIR/$PROD_CONTROL_UNIT" "$PROD_UNIT_DIR/$PROD_INGRESS_UNIT" "$PROD_UNIT_DIR/$PROD_VERIFIER_UNIT" \
           "$PROD_NGINX_SITE"; do
    [ -f "$f" ] && AUDIT_FILES+=("$f")
  done
  return 0
}

# check_unit <单元>：某个服务的内容级核对。
check_unit() {
  local who
  case "$1" in
    "$PROD_CONTROL_UNIT")
      expect_body "控制面 /healthz 正文" "http://127.0.0.1:$PROD_CONTROL_PORT/healthz" "$PROD_WANT_HEALTH" 40 || return 1
      expect_body "控制面 /readyz 正文" "http://127.0.0.1:$PROD_CONTROL_PORT/readyz" "$PROD_WANT_READY" || return 1
      who="$(listener_name "$PROD_CONTROL_PORT")"
      case "$who" in
        ohpcd-scheduler*) note "[通过] $PROD_CONTROL_PORT 端口上监听的是 ohpcd-scheduler" ;;
        *) warn "[未过] $PROD_CONTROL_PORT 端口上监听的是「${who:-（没有进程）}」"; return 1 ;;
      esac ;;
    "$PROD_INGRESS_UNIT")
      expect_body_prefix "接入层 /healthz 正文" "http://127.0.0.1:$PROD_INGRESS_PORT/healthz" '{"ok":true,"forge":"atomgit","pending_deliveries":' 40 || return 1
      who="$(listener_name "$PROD_INGRESS_PORT")"
      case "$who" in
        ohpcd-scheduler*) note "[通过] $PROD_INGRESS_PORT 端口上监听的是 ohpcd-scheduler" ;;
        *) warn "[未过] $PROD_INGRESS_PORT 端口上监听的是「${who:-（没有进程）}」"; return 1 ;;
      esac ;;
    "$PROD_VERIFIER_UNIT")
      unit_active "$1" || { warn "[未过] $1 没有在运行"; return 1; }
      note "[通过] $1 在运行" ;;
  esac
  return 0
}

# start_unit <单元>：启动并等待它通过核对。
start_unit() {
  run systemctl start "$1" || return 1
  if [ "$PROD_DRY_RUN" = 1 ]; then return 0; fi
  sleep 1
  check_unit "$1"
}

# start_units_checked：按控制面、验收器、接入层的顺序启动（只启动装了的），逐个核对，每个单元的结果各打印一行。
# 有没有通过的也不停下来：自动回退、被打断后的恢复都要靠它把能启动的服务都启动起来。
# 全部通过返回 0，否则返回 1。
start_units_checked() {
  local u rc=0
  for u in "$PROD_CONTROL_UNIT" "$PROD_VERIFIER_UNIT" "$PROD_INGRESS_UNIT"; do
    if have_unit "$u"; then
      if start_unit "$u"; then
        note "[通过] $u 已启动并通过核对"
      else
        warn "[未过] $u 启动后没有通过核对"
        rc=1
      fi
    fi
  done
  return "$rc"
}

# stop_all：停的顺序是接入层 → 验收器 → 控制面。
stop_all() {
  local u
  for u in "$PROD_INGRESS_UNIT" "$PROD_VERIFIER_UNIT" "$PROD_CONTROL_UNIT"; do
    if have_unit "$u"; then run systemctl stop "$u" || return 1; fi
  done
}

# swap_in <文件>：把它原子地换成正式的二进制（root 所有，0755）。
swap_in() {
  install -m 0755 -o root -g root -- "$1" "$PROD_BIN.tmp" && mv -f -- "$PROD_BIN.tmp" "$PROD_BIN"
}

# arm_signal_traps：装上 INT、TERM、HUP 的处理（见 on_signal）。自动回退（undo）与重新启动服务（restart_stopped）
# 的过程中把这三个信号忽略，避免恢复做到一半再被打断；那两个函数最后都会退出脚本，所以不需要再装回。
arm_signal_traps() {
  trap 'on_signal 130' INT
  trap 'on_signal 143' TERM
  trap 'on_signal 129' HUP
}

# swap_in_new：把临时文件换成正式的二进制，并把「已替换」的标志置 1。这两步之间不接收信号：
# 信号恰好落在两步之间时，磁盘上已经是新版、标志却还是「没有替换」，恢复时会走错分支。
# 替换没有成功时标志同样置 1（按「可能已经换了」处理，交给自动回退换回去最稳妥）。
swap_in_new() {
  local rc=0
  trap '' INT TERM HUP
  swap_in "$NEW_TMP" || rc=1
  SWAPPED=1
  arm_signal_traps
  return "$rc"
}

# undo <原因>：替换二进制之后出错或被打断时的自动回退。库与备份都不动。做法：
#   1. 先停掉三个服务。进程里运行的还是新二进制，不停掉的话，磁盘上的文件换回去也不会生效。
#   2. 换回上一版二进制；把接入层的小库换回停服务之后备份的那一份（新二进制执行过 ingress --check，表结构可能已经变了）。
#   3. 按控制面、验收器、接入层的顺序启动，逐个核对；再比对三个服务的进程实际运行的文件与上一版二进制是否一致。
# 回退的过程中不再被信号打断（忽略 INT、TERM、HUP）。无论结果如何都以 1 退出。
undo() {
  local old="$PROD_RUN_DIR/files$PROD_BIN" why="${1:-升级没有完成}" ok=1 u
  set +e
  trap - EXIT
  trap '' INT TERM HUP
  SWAPPED=0
  STOPPED=0
  warn "!! $why。开始自动回退：停服务、换回上一版二进制与接入层的小库、重新启动并核对。" >&2
  if [ "$PROD_DRY_RUN" = 1 ]; then
    warn "（演练模式不应该走到自动回退这一步；没有执行任何恢复动作。）" >&2
    exit 1
  fi
  for u in "$PROD_INGRESS_UNIT" "$PROD_VERIFIER_UNIT" "$PROD_CONTROL_UNIT"; do
    if have_unit "$u"; then
      systemctl stop "$u" || { warn "停 $u 没有成功（继续往下做）" >&2; ok=0; }
    fi
  done
  if swap_in "$old"; then
    note "已把上一版二进制换回 $PROD_BIN"
  else
    warn "上一版二进制换不回去：从 $old 手工恢复（root，0755），然后依次启动控制面、验收器、接入层" >&2
    ok=0
  fi
  restore_ingress_db || ok=0
  start_units_checked || ok=0
  if check_running_exe "$old"; then
    note "[通过] 三个服务（装了的那些）的进程实际运行的文件就是上一版二进制（与备份的哈希一致）"
  else
    warn "[未过] 有服务的进程实际运行的文件不是上一版二进制（见上面标了「未过」的行）" >&2
    ok=0
  fi
  if [ "$ok" = 1 ]; then
    warn "自动回退完成：已回到上一版 $(binary_version "$PROD_BIN")，三个服务都在运行上一版。" >&2
  else
    warn "自动回退没有全部完成，需要人工处理。看上面标了「未过」的各行；手工处理的命令：" >&2
    warn "  systemctl stop $PROD_INGRESS_UNIT $PROD_VERIFIER_UNIT $PROD_CONTROL_UNIT" >&2
    warn "  install -m 0755 -o root -g root -- $old $PROD_BIN" >&2
    warn "  接入层小库的备份在 ${PROD_RUN_DIR}files$PROD_INGRESS_STATE/ 下（engine.db 以及 -wal、-shm），换回时要先停掉接入层" >&2
    warn "  systemctl start $PROD_CONTROL_UNIT $PROD_VERIFIER_UNIT $PROD_INGRESS_UNIT" >&2
  fi
  warn "上一版如果在迁移后的库上跑不起来：用 prod_rollback_control.sh --restore-db --yes-restore-db 恢复库（会丢掉升级之后产生的数据）。" >&2
  report_backups >&2
  exit 1
}

# restart_stopped <原因>：服务已经被本脚本停掉、二进制还没有替换时出错或被打断。磁盘上的二进制、环境文件、单元文件都没有动过，
# 把服务重新启动并核对即可；新二进制已经对接入层的小库执行过自检时，先把小库换回备份的那一份。
# 过程中不再被信号打断。无论结果如何都以 1 退出。
restart_stopped() {
  local why="${1:-}" ok=1
  set +e
  trap - EXIT
  trap '' INT TERM HUP
  SWAPPED=0
  STOPPED=0
  [ -z "$why" ] || warn "!! $why。" >&2
  warn "二进制还没有替换：把服务重新启动并核对。" >&2
  if [ "$PROD_DRY_RUN" = 1 ]; then
    warn "（演练模式不应该走到这一步；没有执行任何恢复动作。）" >&2
    exit 1
  fi
  rm -f -- "$NEW_TMP" "$PROD_BIN.tmp"
  if [ "$INGRESS_DB_TOUCHED" = 1 ]; then restore_ingress_db || ok=0; fi
  start_units_checked || ok=0
  if [ "$ok" = 1 ]; then
    warn "三个服务已重新启动并逐个核对通过。二进制还是 $PROD_BIN 原来的那一份，没有升级。" >&2
  else
    warn "有服务重新启动后没有通过核对，需要人工处理。看上面标了「未过」的各行；手工处理的命令：" >&2
    warn "  systemctl start $PROD_CONTROL_UNIT $PROD_VERIFIER_UNIT $PROD_INGRESS_UNIT" >&2
    warn "  然后运行 bash prod_verify.sh 核对" >&2
  fi
  exit 1
}

# on_signal <退出码>：收到 INT（Ctrl-C）、TERM、HUP（终端断线）时不能一走了之：
#   二进制已经换过 → 走自动回退；服务已被停掉、二进制还没有换 → 把服务重新启动；服务还没有停 → 只清掉临时文件。
on_signal() {
  local rc="$1"
  set +e
  if [ "$SWAPPED" = 1 ]; then
    undo "被信号打断（退出码 $rc）"
  elif [ "$STOPPED" = 1 ]; then
    restart_stopped "被信号打断（退出码 $rc）"
  fi
  trap - EXIT
  rm -f -- "$NEW_TMP" "$PROD_BIN.tmp"
  warn "被信号打断（退出码 $rc）：服务没有被停过，二进制没有被替换，没有改动任何东西。" >&2
  exit "$rc"
}

on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$PROD_DRY_RUN" = 0 ]; then
    if [ "$SWAPPED" = 1 ]; then
      undo "升级没有完成"
    elif [ "$STOPPED" = 1 ]; then
      restart_stopped "升级没有完成"
    else
      # 还没有停服务：只清掉临时文件
      rm -f -- "$NEW_TMP" "$PROD_BIN.tmp"
    fi
  fi
  return "$rc"
}
trap on_exit EXIT
arm_signal_traps

prod_mode_line
need_root
need_cmds install ss curl sha256sum md5sum runuser psql systemctl pg_dump stat
[[ "$SHA" =~ ^[0-9a-f]{64}$ ]] || die "--sha256 要是 64 位十六进制字符"

log "1. 执行前检查（服务照常运行；没有通过时不改动任何东西）"
[ -x "$PROD_BIN" ] || die "找不到 $PROD_BIN：新链路还没有安装，不能用这个脚本（首次安装用 prod_install_*.sh）"
[ -r "$PROD_CONTROL_ENV" ] || die "读不到 $PROD_CONTROL_ENV"
for u in "$PROD_CONTROL_UNIT" "$PROD_INGRESS_UNIT" "$PROD_VERIFIER_UNIT"; do
  if have_unit "$u"; then
    unit_active "$u" || die "$u 现在不在运行。先弄清原因再升级（不在运行时升级，回退就没有可靠的参照）"
  fi
done
note "新链路的单元都在运行：$(for u in "$PROD_CONTROL_UNIT" "$PROD_INGRESS_UNIT" "$PROD_VERIFIER_UNIT"; do have_unit "$u" && printf '%s ' "$u"; done)"
avail="$(free_mb /opt)"
[ "$avail" -ge "$PROD_MIN_FREE_MB" ] || die "/opt 所在文件系统可用 ${avail} MB，不足 ${PROD_MIN_FREE_MB} MB"
check_binary "$NEW" "$SHA" "$VER" || die "上传的二进制没有通过检查"
old_ver="$(binary_version "$PROD_BIN")"
log "升级前：$old_ver"

# 新二进制先放成临时文件并核对哈希；启动自检都用这份临时文件做
run install -m 0755 -o root -g root -- "$NEW" "$NEW_TMP"
if [ "$PROD_DRY_RUN" = 0 ]; then
  [ "$(sha256sum -- "$NEW_TMP" | cut -d' ' -f1)" = "$SHA" ] || { rm -f -- "$NEW_TMP"; die "放到服务器上的新二进制哈希对不上（已删掉临时文件）"; }
fi

self_check_new() {
  local out
  if have_unit "$PROD_CONTROL_UNIT"; then
    out="$(svc_exec_as "$NEW_TMP" "$PROD_CONTROL_USER" "$PROD_CONTROL_ENV" control --check --port "$PROD_CONTROL_PORT")" \
      || { rm -f -- "$NEW_TMP"; printf '%s\n' "$out" >&2; die "新二进制的控制面自检没有通过（没有升级）"; }
    printf '%s' "$out" | grep -q -F -- "配置可用：env=prod listen=127.0.0.1:$PROD_CONTROL_PORT db=ok" \
      || { rm -f -- "$NEW_TMP"; printf '%s\n' "$out" >&2; die "新二进制的控制面自检结果不对（没有升级）"; }
    note "新二进制的控制面自检：$out"
  fi
  if have_unit "$PROD_VERIFIER_UNIT"; then
    out="$(svc_exec_as "$NEW_TMP" "$PROD_CONTROL_USER" "$PROD_VERIFIER_ENV" verifier --dry-run)" \
      || { rm -f -- "$NEW_TMP"; printf '%s\n' "$out" >&2; die "新二进制的验收器配置自检没有通过（没有升级）"; }
    note "新二进制的验收器配置自检：$(printf '%s' "$out" | head -n 1)"
  fi
}
if [ "$PROD_DRY_RUN" = 1 ]; then
  printf '[演练] 用 %s 以服务用户的身份做控制面与验收器的启动自检（control --check、verifier --dry-run）；接入层的自检放在第 4 步\n' "$NEW_TMP"
else
  self_check_new
fi
log "执行前检查通过。"

log "2. 备份与 md5 清单（部署前）"
backup_begin
collect_audit_files
backup_file "${AUDIT_FILES[@]}"
if [ "$PROD_DRY_RUN" = 1 ]; then
  printf '[演练] runuser -u postgres -- pg_dump -Fc %s > %s/control-before-upgrade-%s.dump（0600，只有 root 能读）\n' "$PROD_DB" "$PROD_RUN_DIR" "$PROD_TS"
  printf '[演练] 写 md5 清单 %s/md5-before.txt\n' "$PROD_RUN_DIR"
else
  dump="$PROD_RUN_DIR/control-before-upgrade-$PROD_TS.dump"
  ( umask 077; runuser -u postgres -- pg_dump -Fc "$PROD_DB" > "$dump.partial" ) || die "库备份没有完成（留下 $dump.partial）；没有升级"
  mv -- "$dump.partial" "$dump"
  chmod 0600 -- "$dump"
  note "库备份：$dump（$(stat -c %s -- "$dump") 字节，只有 root 能读）"
  manifest_write "$PROD_RUN_DIR/md5-before.txt" "${AUDIT_FILES[@]}"
fi

log "3. 确认没有任务处在上一版二进制不认识的状态"
if [ "$PROD_DRY_RUN" = 1 ]; then
  printf '[演练] 查询 tasks 表里状态为 waiting_children、waiting_answer、ready_to_resume 的任务数（应全为 0；停服务之后再查一次）\n'
else
  new_states_clear || die "没有升级"
fi

# ingress_check_new：接入层的小库已经备份之后才做。用新二进制以接入层服务用户的身份执行 ingress --check——
# 它会打开（必要时改写）接入层的小库，所以不能在接入层运行着的时候、也不能在备份之前做。
ingress_check_new() {
  local out
  have_unit "$PROD_INGRESS_UNIT" || return 0
  INGRESS_DB_TOUCHED=1
  out="$(svc_exec_as "$NEW_TMP" "$PROD_INGRESS_USER" "$PROD_INGRESS_ENV" ingress --check)" \
    || { printf '%s\n' "$out" >&2; return 1; }
  printf '%s' "$out" | grep -q -F -- "配置可用：env=prod forge=atomgit listen=127.0.0.1:$PROD_INGRESS_PORT" \
    || { printf '%s\n' "$out" >&2; return 1; }
  note "新二进制的接入层自检：$out"
}

log "4. 停服务、备份接入层的小库、接入层自检、替换二进制、补迁移"
STOPPED=1            # 从停服务起：之后出错或被打断，都要把服务重新启动（stop_all 做到一半时被打断也算）
stop_all
if [ "$PROD_DRY_RUN" = 0 ]; then
  STOPPED_AT="$(date +%s)"
  new_states_clear || { warn "停服务之后的检查没有通过：把服务重新拉起来，不升级"; restart_stopped ""; }
fi
if [ "$PROD_DRY_RUN" = 1 ]; then
  printf '[演练] 备份接入层的小库（%s 以及同目录的 -wal、-shm）到 %s/files/，文件名单与 md5 清单另外记录\n' "$PROD_INGRESS_DB" "$PROD_RUN_DIR"
  printf '[演练] 用 %s 以 %s 的身份做接入层的自检（ingress --check）\n' "$NEW_TMP" "$PROD_INGRESS_USER"
  printf '[演练] 把 %s 原子地换成 %s\n' "$NEW_TMP" "$PROD_BIN"
  printf '[演练] 以 %s 的身份运行 ohpcd-scheduler control --migrate\n' "$PROD_CONTROL_USER"
else
  save_ingress_db
  ingress_check_new || restart_stopped "新二进制的接入层自检没有通过（没有升级）"
  swap_in_new || undo "替换二进制失败"
  rm -f -- "$NEW_TMP"
  mig_out="$(svc_exec "$PROD_CONTROL_USER" "$PROD_CONTROL_ENV" control --migrate)" \
    || { printf '%s\n' "$mig_out" >&2; undo "补迁移没有完成"; }
  note "迁移：$mig_out"
fi

log "5. 启动与内容级核对"
start_units_checked || undo "有服务启动后没有通过核对"
if [ "$PROD_DRY_RUN" = 1 ]; then
  note "核对项：三个服务的探针正文与监听进程；版本与哈希；三个服务的进程实际运行的文件是不是新二进制；md5 清单（只应有二进制这一项变化）"
  log "演练结束：没有改动任何东西。确认无误后加 --apply 执行。"
  exit 0
fi
got_ver="$(binary_version "$PROD_BIN")"
printf '%s' "$got_ver" | grep -q -F -- " $VER " || undo "升级后的版本对不上（二进制报的是「$got_ver」）"
[ "$(sha256sum -- "$PROD_BIN" | cut -d' ' -f1)" = "$SHA" ] || undo "升级后二进制的哈希对不上"
# 磁盘上的文件对还不够：进程必须是换了二进制之后才启动的，实际运行的才是新二进制
check_running_exe "$PROD_BIN" || undo "有服务的进程实际运行的文件不是升级后的二进制"
if [ -n "$EXPECT_MIGRATION" ]; then
  mig="$(pg_sql "select filename from schema_migrations where version = ${EXPECT_MIGRATION%%_*}")"
  [ "$mig" = "$EXPECT_MIGRATION" ] || undo "迁移登记里没有 $EXPECT_MIGRATION（登记的是：${mig:-无}）"
  note "[通过] 迁移 $EXPECT_MIGRATION 已登记"
fi
note "已登记的迁移：$(pg_migration_count) 个，最新 $(pg_latest_migration)"
manifest_write "$PROD_RUN_DIR/md5-after.txt" "${AUDIT_FILES[@]}"
if manifest_report "$PROD_RUN_DIR/md5-before.txt" "$PROD_RUN_DIR/md5-after.txt" "$PROD_RUN_DIR/md5.diff" "部署前后"; then
  undo "md5 清单前后完全一致：二进制似乎没有被替换"
else
  # 有差异是正常的（二进制换了）；除了二进制以外不允许有别的差异
  others="$(grep -E -e '^[-+][0-9a-f]{32}' -- "$PROD_RUN_DIR/md5.diff" | grep -v -F -- "$PROD_BIN" || true)"
  [ -z "$others" ] || undo "md5 清单里除了二进制还有别的文件变了：$others"
  note "[通过] md5 清单：只有二进制一项变化"
fi
elapsed=$(( $(date +%s) - STOPPED_AT ))
SWAPPED=0
STOPPED=0
log "升级完成：$old_ver → $got_ver（服务停机约 ${elapsed} 秒）"
[ "$elapsed" -le 180 ] || warn "停机时间超过 3 分钟：按协议，连续失联超过 5 分钟的任务会被收回，请到门户上确认有没有任务被重新排队"
report_backups
