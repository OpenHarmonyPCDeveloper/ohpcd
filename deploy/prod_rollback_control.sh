#!/usr/bin/env bash
# prod_rollback_control.sh —— 把生产上的持续集成新链路退回到某一次备份时的状态。
#
# 用法（在生产服务器上以 root 运行）：
#   bash prod_rollback_control.sh                         默认演练：找出最近一次可用的备份，打印将要做的动作，不改动任何东西
#   bash prod_rollback_control.sh --apply                 换回上一版二进制（取最近一次升级备份里的那一份），重启三个服务并核对
#   bash prod_rollback_control.sh --to <备份目录> --apply 用指定的那一次备份（备份目录在 /var/backups/ohpcd-scheduler/ 下）
#   bash prod_rollback_control.sh --restore-files --apply 除二进制外，把三个环境文件与三个单元文件也还原成备份里的样子
#   bash prod_rollback_control.sh --restore-db --yes-restore-db --apply
#                                                        把控制面的库恢复成备份时的样子（先读下面的风险）。
#                                                        --restore-db 必须和 --yes-restore-db 一起给，缺一个就拒绝执行（演练也一样）
#
# 不带 --to 时，只在升级脚本产生的备份目录里选最新的一个：目录里既有二进制的备份，又有 control-before-upgrade-*.dump 的才算。
# 本脚本自己每次运行也会把当前的二进制备份一份（库导出的文件名是 control-before-rollback-*.dump），那些目录默认不会被选中；
# 要用它们必须带 --to 明确指定。没有可选的目录时会报错并列出现有的备份目录。
#
# --apply 依次做：
#   1. 执行前检查：备份目录里有二进制的备份，且它是 x86-64 ELF；新链路的单元都在运行；
#      没有任务处在「要回退到的那一版二进制不认识的状态」（停服务之前、之后各查一次，有就中止）；
#      要恢复库时，备份目录里必须有库的导出文件。
#   2. 动任何东西之前，先把现在的库再导出一份（control-before-rollback-<时间戳>.dump），把现在的二进制、环境文件、
#      单元文件再备份一份。备份目录里的文件只有 root 能读。备份只增不删。
#   3. 依次停掉接入层、验收器、控制面；备份接入层的小库（engine.db 以及同目录的 -wal、-shm 文件）；
#      按选项还原环境文件与单元文件；需要时恢复库；换回二进制；再依次启动并做内容级核对
#      （包括确认三个服务的进程实际运行的文件就是换回去的那一版）；最后报告 md5 清单的前后对比。
#   4. 换文件之后没有通过核对：自动回退——先停掉三个服务，把回退前的文件与接入层的小库换回来，再按顺序启动、
#      重新核对，以非 0 退出。库不动；如果已经恢复过库，会提示用第 2 步新导出的那一份再恢复一次。
#      停服务之后、换文件之前没有通过（或被 Ctrl-C、终端断线、终止信号打断）：把服务重新启动并核对，以非 0 退出。
#      换文件之后被打断：与上面一样走自动回退。
#
# 风险：--restore-db 会用备份覆盖现在的库，升级之后产生的数据（任务、运行记录、审计记录）都会丢失，不可恢复。
#       只有在「上一版二进制在迁移后的库上跑不起来」时才需要它，所以除了 --apply 之外还必须带 --yes-restore-db，
#       表示已经得到用户同意（不管是不是在终端里运行）。
#       恢复库这一步本身是「整份成功或整份不动」的；但它不会因为之后别的步骤出错而自动改回去，
#       需要时用第 2 步新导出的那一份再恢复一次。
#       回退只换程序，不删除数据。第一次使用之前先看一遍不带 --apply 的演练输出；带 --apply 的演练只能在一次性的虚拟机里做。

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prod_common.sh"

TO="" RESTORE_FILES=0 RESTORE_DB=0 YES_RESTORE_DB=0
if ! prod_parse_flags "$@"; then prod_usage; exit 0; fi
i=0
while [ "$i" -lt "${#PROD_REST[@]}" ]; do
  a="${PROD_REST[$i]}"
  case "$a" in
    --to)
      TO="${PROD_REST[$((i + 1))]:?--to 后面要跟备份目录}"
      i=$((i + 2)) ;;
    --restore-files) RESTORE_FILES=1; i=$((i + 1)) ;;
    --restore-db) RESTORE_DB=1; i=$((i + 1)) ;;
    --yes-restore-db) YES_RESTORE_DB=1; i=$((i + 1)) ;;
    *) die "不认识的参数：$a（--help 看用法）" ;;
  esac
done
# 恢复库会丢数据：不管是演练还是正式执行、不管是不是在终端里运行，都要求另一个明确的开关。
if [ "$RESTORE_DB" = 1 ] && [ "$YES_RESTORE_DB" != 1 ]; then
  die "带了 --restore-db，但没有带 --yes-restore-db：恢复库会丢掉升级之后产生的全部数据（任务、运行记录、审计记录），必须同时带 --yes-restore-db 表示已经确认。没有改动任何东西。"
fi
if [ "$YES_RESTORE_DB" = 1 ] && [ "$RESTORE_DB" != 1 ]; then
  die "--yes-restore-db 只在和 --restore-db 一起使用时才有意义。没有改动任何东西。"
fi

set -euo pipefail
CHANGED=0            # 回退前的文件是否已经换了（之后出错、被打断都要自动换回来；开始换的那一刻就置 1）
STOPPED=0            # 三个服务是否已经被本脚本停掉（之后出错、被打断都要把它们重新启动；停服务之前就置 1）
DUMP_NOW=""

have_unit() { [ -f "$PROD_UNIT_DIR/$1" ]; }

# AUDIT_FILES：要备份、要做 md5 清单的文件（存在的那些）。用数组保存、按数组传递，路径不会被重新拆分。
# 接入层的小库不在这里：它随着接入层运行随时在变，不能参加「回退前后 md5 一致」的比对；它由 save_ingress_db 另外备份。
AUDIT_FILES=()
collect_audit_files() {
  local f
  AUDIT_FILES=()
  for f in "$PROD_BIN" "$PROD_CONTROL_ENV" "$PROD_INGRESS_ENV" "$PROD_VERIFIER_ENV" \
           "$PROD_UNIT_DIR/$PROD_CONTROL_UNIT" "$PROD_UNIT_DIR/$PROD_INGRESS_UNIT" "$PROD_UNIT_DIR/$PROD_VERIFIER_UNIT"; do
    [ -f "$f" ] && AUDIT_FILES+=("$f")
  done
  return 0
}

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

start_unit() {
  systemctl start "$1" || return 1
  sleep 1
  check_unit "$1"
}

# start_units_checked：按控制面、验收器、接入层的顺序启动（只启动装了的），逐个核对，每个单元的结果各打印一行。
# 有没有通过的也不停下来：自动回退、被打断后的恢复都要靠它把能启动的服务都启动起来。全部通过返回 0，否则返回 1。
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
    if have_unit "$u"; then systemctl stop "$u" || return 1; fi
  done
}

# put_bin <二进制备份文件>：把它原子地换成正式的二进制（root 所有，0755）。
put_bin() {
  cp -- "$1" "$PROD_BIN.tmp" && chmod 0755 "$PROD_BIN.tmp" && chown root:root "$PROD_BIN.tmp" && mv -f -- "$PROD_BIN.tmp" "$PROD_BIN"
}

# upgrade_backup_dirs：升级脚本产生的备份目录（既有二进制备份、又有 control-before-upgrade-*.dump 的那些），按目录名排序。
# 回退脚本自己产生的目录里是 control-before-rollback-*.dump，不在其中。
upgrade_backup_dirs() {
  local d
  for d in "$PROD_BACKUP_ROOT"/*/; do
    [ -d "$d" ] || continue
    [ -f "${d}files$PROD_BIN" ] || continue
    ls -- "$d"control-before-upgrade-*.dump >/dev/null 2>&1 || continue
    printf '%s\n' "${d%/}"
  done | sort
  return 0
}

# describe_backup_dirs：把备份根目录下现有的目录逐个列出来（有没有二进制备份、库导出是哪一种），选备份或报错时参考。
describe_backup_dirs() {
  local d kind
  for d in "$PROD_BACKUP_ROOT"/*/; do
    [ -d "$d" ] || continue
    kind="没有库导出"
    if ls -- "$d"control-before-upgrade-*.dump >/dev/null 2>&1; then
      kind="库导出是升级脚本留下的（control-before-upgrade-*.dump）"
    elif ls -- "$d"control-before-rollback-*.dump >/dev/null 2>&1; then
      kind="库导出是回退脚本留下的（control-before-rollback-*.dump）"
    fi
    if [ -f "${d}files$PROD_BIN" ]; then
      printf '   %s  有二进制备份  %s\n' "${d%/}" "$kind"
    else
      printf '   %s  没有二进制备份  %s\n' "${d%/}" "$kind"
    fi
  done
  return 0
}

# arm_signal_traps：装上 INT、TERM、HUP 的处理（见 on_signal）。自动回退（undo）与重新启动服务（restart_stopped）
# 的过程中把这三个信号忽略，避免恢复做到一半再被打断；那两个函数最后都会退出脚本，所以不需要再装回。
arm_signal_traps() {
  trap 'on_signal 130' INT
  trap 'on_signal 143' TERM
  trap 'on_signal 129' HUP
}

# put_bin_flagged <二进制备份文件>：换回二进制，并把「文件已经换过」的标志置 1。这两步之间不接收信号：
# 信号恰好落在两步之间时，磁盘上的文件已经换了、标志却还是「没有换过」，恢复时会走错分支。
# 换回没有成功时标志同样置 1（按「可能已经换了」处理，交给自动回退换回来最稳妥）。
put_bin_flagged() {
  local rc=0
  trap '' INT TERM HUP
  put_bin "$1" || rc=1
  CHANGED=1
  arm_signal_traps
  return "$rc"
}

# undo <原因>：换文件之后出错或被打断时的自动回退。做法：
#   1. 先停掉三个服务（进程里运行的还是换过的文件，不停掉的话，磁盘上的文件换回来也不会生效）；
#   2. 把回退前的二进制、环境文件、单元文件从本次运行的备份里换回来（连同它们原来的属主与权限）；
#      把接入层的小库换回停服务之后备份的那一份；
#   3. 重新读取单元文件，按控制面、验收器、接入层的顺序启动，逐个核对；
#      再比对三个服务的进程实际运行的文件与回退前的二进制是否一致。
# 库不动。回退的过程中不再被信号打断（忽略 INT、TERM、HUP）。无论结果如何都以 1 退出。
undo() {
  local why="${1:-回退没有完成}" ok=1 f u before_bin="$PROD_RUN_DIR/files$PROD_BIN"
  set +e
  trap - EXIT
  trap '' INT TERM HUP
  CHANGED=0
  STOPPED=0
  warn "!! $why。开始自动回退：停服务、把回退前的文件换回来、重新启动并核对。" >&2
  if [ "$PROD_DRY_RUN" = 1 ]; then
    warn "（演练模式不应该走到自动回退这一步；没有执行任何恢复动作。）" >&2
    exit 1
  fi
  for u in "$PROD_INGRESS_UNIT" "$PROD_VERIFIER_UNIT" "$PROD_CONTROL_UNIT"; do
    if have_unit "$u"; then
      systemctl stop "$u" || { warn "停 $u 没有成功（继续往下做）" >&2; ok=0; }
    fi
  done
  for f in "$PROD_CONTROL_ENV" "$PROD_INGRESS_ENV" "$PROD_VERIFIER_ENV" \
           "$PROD_UNIT_DIR/$PROD_CONTROL_UNIT" "$PROD_UNIT_DIR/$PROD_INGRESS_UNIT" "$PROD_UNIT_DIR/$PROD_VERIFIER_UNIT"; do
    if [ -f "$PROD_RUN_DIR/files$f" ]; then
      restore_saved "$PROD_RUN_DIR" "$f" || { warn "换不回来：$f（备份在 $PROD_RUN_DIR/files$f）" >&2; ok=0; }
    fi
  done
  if [ -f "$before_bin" ]; then
    if put_bin "$before_bin"; then
      note "已把回退前的二进制换回 $PROD_BIN"
    else
      warn "回退前的二进制换不回来：从 $before_bin 手工恢复（root，0755）" >&2
      ok=0
    fi
  fi
  restore_ingress_db || ok=0
  systemctl daemon-reload
  start_units_checked || ok=0
  if [ -f "$before_bin" ] && check_running_exe "$before_bin"; then
    note "[通过] 三个服务（装了的那些）的进程实际运行的文件就是回退前的二进制（与本次备份的哈希一致）"
  else
    warn "[未过] 有服务的进程实际运行的文件不是回退前的二进制（见上面标了「未过」的行）" >&2
    ok=0
  fi
  if [ "$ok" = 1 ]; then
    warn "自动回退完成：已回到回退前的状态（$(binary_version "$PROD_BIN")），三个服务都在运行回退前的二进制。" >&2
  else
    warn "自动回退没有全部完成，需要人工处理。看上面标了「未过」的各行；本次运行的备份目录：$PROD_RUN_DIR" >&2
    warn "  手工处理：停掉三个服务，按 ${PROD_RUN_DIR}files 下的原路径把文件复制回原处（二进制要是 root 所有、0755），再依次启动" >&2
  fi
  if [ "$RESTORE_DB" = 1 ] && [ -n "$DUMP_NOW" ]; then
    warn "库可能已经被恢复过。要回到恢复之前的样子，用这份导出再恢复一次：$DUMP_NOW" >&2
  fi
  report_backups >&2
  exit 1
}

# restart_stopped <原因>：服务已经被本脚本停掉、回退前的文件还没有换过时出错或被打断。磁盘上的文件都没有动过，
# 把服务重新启动并核对即可。过程中不再被信号打断。无论结果如何都以 1 退出。
restart_stopped() {
  local why="${1:-}" ok=1
  set +e
  trap - EXIT
  trap '' INT TERM HUP
  CHANGED=0
  STOPPED=0
  [ -z "$why" ] || warn "!! $why。" >&2
  warn "回退前的文件都还没有换过：把服务重新启动并核对。" >&2
  if [ "$PROD_DRY_RUN" = 1 ]; then
    warn "（演练模式不应该走到这一步；没有执行任何恢复动作。）" >&2
    exit 1
  fi
  rm -f -- "$PROD_BIN.tmp"
  start_units_checked || ok=0
  if [ "$ok" = 1 ]; then
    warn "三个服务已重新启动并逐个核对通过。没有回退，现在的文件都还是原样。" >&2
  else
    warn "有服务重新启动后没有通过核对，需要人工处理。看上面标了「未过」的各行；手工处理的命令：" >&2
    warn "  systemctl start $PROD_CONTROL_UNIT $PROD_VERIFIER_UNIT $PROD_INGRESS_UNIT" >&2
    warn "  然后运行 bash prod_verify.sh 核对" >&2
  fi
  exit 1
}

# on_signal <退出码>：收到 INT（Ctrl-C）、TERM、HUP（终端断线）时不能一走了之：
#   文件已经换过 → 走自动回退；服务已被停掉、文件还没有换 → 把服务重新启动；服务还没有停 → 什么都不用做。
on_signal() {
  local rc="$1"
  set +e
  if [ "$CHANGED" = 1 ]; then
    undo "被信号打断（退出码 $rc）"
  elif [ "$STOPPED" = 1 ]; then
    restart_stopped "被信号打断（退出码 $rc）"
  fi
  trap - EXIT
  rm -f -- "$PROD_BIN.tmp"
  warn "被信号打断（退出码 $rc）：服务没有被停过，文件没有被换过，没有改动任何东西。" >&2
  exit "$rc"
}

on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$PROD_DRY_RUN" = 0 ]; then
    if [ "$CHANGED" = 1 ]; then
      undo "回退没有完成"
    elif [ "$STOPPED" = 1 ]; then
      restart_stopped "回退没有完成"
    else
      # 还没有停服务：只清掉临时文件
      rm -f -- "$PROD_BIN.tmp"
    fi
  fi
  return "$rc"
}
trap on_exit EXIT
arm_signal_traps

prod_mode_line
need_root
need_cmds cp install ss curl runuser psql systemctl pg_dump sha256sum stat
[ -x "$PROD_BIN" ] || die "找不到 $PROD_BIN：新链路还没有安装"
if [ -z "$TO" ]; then
  # 不带 --to：只在升级脚本产生的备份目录里选最新的一个（见文件头的说明）
  ROLLBACK_DIRS=()
  mapfile -t ROLLBACK_DIRS < <(upgrade_backup_dirs)
  if [ "${#ROLLBACK_DIRS[@]}" -eq 0 ]; then
    describe_backup_dirs >&2
    die "没有找到升级脚本产生的备份目录：在 $PROD_BACKUP_ROOT 下，要同时有二进制备份（files$PROD_BIN）和库导出（control-before-upgrade-*.dump）的目录才算。上面列出的是现有的备份目录（一行都没有，就是还没有任何备份）；要用其中某一个，请带 --to <备份目录> 明确指定。没有改动任何东西。"
  fi
  TO="${ROLLBACK_DIRS[${#ROLLBACK_DIRS[@]} - 1]}"
else
  if ls -- "$TO"/control-before-upgrade-*.dump >/dev/null 2>&1; then
    :
  elif [ -f "$TO/files$PROD_BIN" ] && ls -- "$TO"/control-before-rollback-*.dump >/dev/null 2>&1; then
    warn "注意：$TO 是回退脚本产生的备份目录（里面的二进制是那一次回退之前正在运行的那一版），不是升级脚本在替换二进制之前留下的备份。请确认这就是要回到的那一版。"
  fi
fi
[ -n "$TO" ] && [ -f "$TO/files$PROD_BIN" ] || die "找不到带着二进制备份的备份目录（$PROD_BACKUP_ROOT/<时间戳>-<进程号>/files$PROD_BIN）。升级脚本在替换二进制之前会做备份；没有备份就没有可回退到的版本"
OLD_BIN="$TO/files$PROD_BIN"
is_x86_64_elf "$OLD_BIN" || die "备份里的二进制 $OLD_BIN 不是 x86-64 的 ELF，不能用"
for u in "$PROD_CONTROL_UNIT" "$PROD_INGRESS_UNIT" "$PROD_VERIFIER_UNIT"; do
  if have_unit "$u"; then
    unit_active "$u" || die "$u 现在不在运行。回退要求三个服务都在运行（否则回退之后没有可靠的核对参照），先弄清现状"
  fi
done
DB_DUMP=""
if [ "$RESTORE_DB" = 1 ]; then
  for f in "$TO"/control-before-upgrade-*.dump; do
    [ -f "$f" ] || continue
    [ -z "$DB_DUMP" ] || die "备份目录 $TO 里不止一个库导出文件，无法判断该用哪一个：请把要用的那一份单独放到一个目录里，再用 --to 指定"
    DB_DUMP="$f"
  done
  [ -n "$DB_DUMP" ] || die "备份目录 $TO 里没有库的导出文件（control-before-upgrade-*.dump），不能恢复库"
fi

log "将回退到：$TO"
note "二进制：现在的版本「$(binary_version "$PROD_BIN")」→ 备份里的版本「$(binary_version "$OLD_BIN")」"
[ "$RESTORE_FILES" = 1 ] && note "同时还原环境文件与单元文件" || note "环境文件与单元文件保持现在的样子（要还原加 --restore-files）"
[ "$RESTORE_DB" = 1 ] && note "同时把库恢复成备份时的样子（升级之后的数据会丢失）" || note "库不动（要恢复库加 --restore-db --yes-restore-db）"
if [ "$PROD_DRY_RUN" = 1 ]; then
  log "将要执行的动作"
  printf '[演练] 先把现在的库导出一份，把现在的二进制、环境文件、单元文件备份到 %s\n' "$PROD_RUN_DIR"
  printf '[演练] 查询有没有任务处在上一版不认识的状态；停掉接入层、验收器、控制面；再查一次\n'
  printf '[演练] 备份接入层的小库（%s 以及同目录的 -wal、-shm）到 %s/files/，文件名单与 md5 清单另外记录\n' "$PROD_INGRESS_DB" "$PROD_RUN_DIR"
  [ "$RESTORE_FILES" = 1 ] && printf '[演练] 用备份里的环境文件与单元文件覆盖现在的\n'
  [ "$RESTORE_DB" = 1 ] && printf '[演练] 用 %s 恢复库（整份成功或整份不动）\n' "$DB_DUMP"
  printf '[演练] 把二进制换成 %s；启动控制面、验收器、接入层并逐个核对（包括确认进程实际运行的文件就是换回去的那一版）\n' "$OLD_BIN"
  log "演练结束：没有改动任何东西。确认无误后加 --apply 执行。"
  exit 0
fi

prod_confirm_apply
backup_begin
log "1. 先把现状备份下来"
DUMP_NOW="$PROD_RUN_DIR/control-before-rollback-$PROD_TS.dump"
( umask 077; runuser -u postgres -- pg_dump -Fc "$PROD_DB" > "$DUMP_NOW.partial" ) || die "现在的库没有导出成功（留下 $DUMP_NOW.partial）；没有回退"
mv -- "$DUMP_NOW.partial" "$DUMP_NOW"
chmod 0600 -- "$DUMP_NOW"
note "现在的库已导出：$DUMP_NOW（$(stat -c %s -- "$DUMP_NOW") 字节，只有 root 能读）"
collect_audit_files
backup_file "${AUDIT_FILES[@]}"
manifest_write "$PROD_RUN_DIR/md5-before.txt" "${AUDIT_FILES[@]}"

log "2. 确认没有任务处在要回退到的那一版不认识的状态"
new_states_clear || die "没有回退"

log "3. 停服务、备份接入层的小库、还原、启动"
STOPPED=1            # 从停服务起：之后出错或被打断，都要把服务重新启动（stop_all 做到一半时被打断也算）
stop_all
if ! new_states_clear; then
  warn "停服务之后的检查没有通过：把服务重新拉起来，不回退"
  restart_stopped ""
fi
save_ingress_db
if [ "$RESTORE_FILES" = 1 ]; then
  for f in "$PROD_CONTROL_ENV" "$PROD_INGRESS_ENV" "$PROD_VERIFIER_ENV" \
           "$PROD_UNIT_DIR/$PROD_CONTROL_UNIT" "$PROD_UNIT_DIR/$PROD_INGRESS_UNIT" "$PROD_UNIT_DIR/$PROD_VERIFIER_UNIT"; do
    # 只还原「现在有、备份里也有」的文件：备份之后才装上的组件不在还原范围内
    if [ -f "$f" ] && [ -f "$TO/files$f" ]; then
      CHANGED=1
      restore_saved "$TO" "$f" || undo "还原 $f 失败"
      note "已还原 $f（原来的属主与权限一并恢复）"
    fi
  done
  systemctl daemon-reload
fi
if [ "$RESTORE_DB" = 1 ]; then
  CHANGED=1
  note "正在恢复库（来自 $DB_DUMP）……"
  if ! printf '' | runuser -u postgres -- pg_restore -d "$PROD_DB" --clean --if-exists --single-transaction "$DB_DUMP" 2>&1 | redact | sed 's/^/      /'; then
    undo "恢复库没有成功（库没有被改动）"
  fi
  note "库已恢复"
fi
put_bin_flagged "$OLD_BIN" || undo "换回二进制失败"
start_units_checked || undo "回退之后的核对没有全部通过"
# 磁盘上的文件对还不够：进程必须是换了二进制之后才启动的，实际运行的才是换回去的那一版
check_running_exe "$OLD_BIN" || undo "有服务的进程实际运行的文件不是换回去的那一版二进制"

manifest_write "$PROD_RUN_DIR/md5-after.txt" "${AUDIT_FILES[@]}"
manifest_report "$PROD_RUN_DIR/md5-before.txt" "$PROD_RUN_DIR/md5-after.txt" "$PROD_RUN_DIR/md5.diff" "回退前后" || true
CHANGED=0
STOPPED=0
log "回退完成：现在的版本是「$(binary_version "$PROD_BIN")」。"
[ "$RESTORE_DB" = 1 ] || note "库没有动。如果这一版二进制在库上跑不起来（日志里有不认识的表、列或状态），先用 prod_upgrade_control.sh 升级回去。"
report_backups
