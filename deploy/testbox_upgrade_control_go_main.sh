#!/usr/bin/env bash
# 测试机：升级 Go 版控制面的正式单元（ohpcd-control-go-main.service，监听 8091），以及在它上面做回退演练。
#
#   bash testbox_upgrade_control_go_main.sh upgrade <新二进制> <sha256> <版本号>    升级
#   bash testbox_upgrade_control_go_main.sh rollback                              换回上一版二进制
#
# upgrade 依次做（换二进制之后任何一步没过，都把上一版二进制换回去、重启、重新核对，然后以非 0 退出）：
#   1. 核对上传的二进制的 sha256；用新二进制以服务用户的身份做一遍启动自检（这时服务照常在跑）；
#   2. 现在的二进制留一份作 .prev；
#   3. 备份运行库：pg_dump 到 /var/backups/ohpcd-control/control-before-upgrade-<时间>.dump；
#   4. 停正式单元 → 原子替换二进制 → 用新二进制补迁移（control --migrate）→ 起正式单元 → 重启常驻的 Go 版验收器（装过才有）；
#   5. 核对 /healthz 与 /readyz 的正文、版本、8091 上在听的是 Go 版、迁移的登记。
# 换二进制之前出的错（核对、自检、备份）不动任何东西。
#
# rollback：把 .prev 换回去、重启、核对（现在这份留作 .prev，再跑一次 upgrade 就换回新构建）。库不动——
# Go 版独有的迁移只新增表与带缺省值的列，上一版二进制不读它们；库备份留给人决定要不要恢复。
# 回退之前要先收尾：迁移 022 给任务状态加了三个值（waiting_children、waiting_answer、
# ready_to_resume），比它早的二进制不认识，读到会出错。库里还有任务处在这三个状态时 rollback 会拒绝（见
# refuse_new_states）；收尾用的 SQL 在 deploy/testbox_switch_control_go.sh 的 refuse_new_states 一处，不替人执行。
# 这个检查做两次：停服务之前一次（没过就什么都不动），停服务之后、换二进制之前再一次——第一次
# 检查到停下之间，Go 版还可能把任务转进新的状态。第二次没过就把服务重新拉起来，二进制不换、库不动，以非 0 退出。
# 升级这一步的缺省 EXPECT_MIGRATION 是 030_repo_forge_tokens.sql（与代码里最新的迁移一致）；升到别的版本时显式带
# EXPECT_MIGRATION=<那份迁移的文件名>。
#
# 备份只增不删：结束时只报这类备份的份数与总大小。输出里不出现连接串、密钥、令牌。
set -euo pipefail

MODE="${1:?用法：upgrade <新二进制> <sha256> <版本号> | rollback}"
BIN=/opt/ohpcd-scheduler/bin/ohpcd-scheduler
PREV="$BIN.prev"
GO_UNIT=ohpcd-control-go-main.service
# 常驻的 Go 版验收器（与生产同名；装过才有）：它与控制面共用同一个二进制文件，换过二进制之后要重启一次
VERIFIER_UNIT=ohpcd-scheduler-verifier.service
GO_ENV=/etc/ohpcd-control/control-go-main.env
SERVICE_USER=ohpcdctl
PORT=8091
DB=ohpcd_control
BACKUP_DIR=/var/backups/ohpcd-control
# 这次升级应当登记上的迁移文件名（核对用；库里没有它就按失败处理）
EXPECT_MIGRATION="${EXPECT_MIGRATION:-030_repo_forge_tokens.sql}"
WANT_HEALTH='{"ok":true,"service":"ohpcd-control"}'
WANT_READY='{"ok":true,"db":true}'

die() { echo "!! $*" >&2; exit 1; }
state() { systemctl is-active "$1" 2>/dev/null || true; }

# restart_verifier：换了二进制之后让常驻的 Go 版验收器用上新的一份。没装这个单元的机器上什么都不做；
# 它重启失败不影响控制面的升级与回退，只报出来。
restart_verifier() {
  [ -e "/etc/systemd/system/$VERIFIER_UNIT" ] || return 0
  systemctl try-restart "$VERIFIER_UNIT" \
    || echo "!! Go 版验收器没有重启成功（$(state "$VERIFIER_UNIT")）；控制面不受影响，需要人工看一眼" >&2
}

# version_of：某个二进制自己报的版本（第一行）。
version_of() { "$1" version 2>/dev/null | head -n 1 || echo '（取不到版本）'; }

# redact：报错里万一带着连接串，打掉 @ 之间的凭证部分。
redact() { sed -E 's#(postgres(ql)?(\+[a-z]+)?://)[^[:space:]]+#\1<已打码>#g'; }

# 8091 上的存活探针与就绪探针：不看退出码，看正文
healthy() {
  local body="" ready="" _ i=0
  for _ in $(seq 1 40); do
    body="$(curl -fsS --max-time 2 "http://127.0.0.1:$PORT/healthz" 2>/dev/null || true)"
    [ "$body" = "$WANT_HEALTH" ] && break
    sleep 0.5
  done
  if [ "$body" != "$WANT_HEALTH" ]; then
    echo "!! /healthz 正文不对：${body:-（20 秒内没答）}（要 $WANT_HEALTH）" >&2
    return 1
  fi
  ready="$(curl -fsS --max-time 5 "http://127.0.0.1:$PORT/readyz" 2>/dev/null || true)"
  if [ "$ready" != "$WANT_READY" ]; then
    echo "!! /readyz 正文不对：${ready:-（没答）}（要 $WANT_READY）" >&2
    return 1
  fi
}

# 8091 上是谁在听（行形如 … users:(("ohpcd-scheduler",pid=…)）
listener() {
  ss -ltnp 2>/dev/null | awk -v tail=":$PORT" 'index($4, tail) { if (match($0, /users:\(\("[^"]+"/)) print substr($0, RSTART+9, RLENGTH-10) }' | head -n 1
}

# report_backups：备份目录里这类备份的份数与总大小（不删任何一份）。
report_backups() {
  local n bytes
  n="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'control-*.dump' 2>/dev/null | wc -l)"
  bytes="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'control-*.dump' -printf '%s\n' 2>/dev/null | awk '{ s += $1 } END { printf "%d", s }')"
  echo "备份目录 $BACKUP_DIR：control-*.dump 共 $n 份，合计 $bytes 字节（不自动删除）"
}

# new_states_clear：还有没有任务处在这三个新状态——只查、只报告（没有 → 返回 0；有、或查不出来 → 返回 1）。
# 停服务之前与之后各查一次（下面的 refuse_new_states 与 rollback 一段）。迁移 022 给任务状态加了三个值（waiting_children、waiting_answer、
# ready_to_resume），比它早的二进制不认识。还有任务处在这三个状态时拒绝回退，只打印各状态的数量——收尾办法
# （按取消终结这三类任务）在 deploy/testbox_switch_control_go.sh 的 refuse_new_states 一处，不替人执行。
# 查询只读：以 postgres 的身份走本机 peer 认证，不用连接串，输出里只有状态名与数量；查不出来同样拒绝。
# 状态按文本比较：没做过迁移 022 的库里枚举没有这三个值，直接按枚举值比较会报错（那种库里也不会有这样的任务）。
new_states_clear() {
  local out="" total=0 st n
  if ! out="$(runuser -u postgres -- psql -d "$DB" -At -F ' ' -c \
      "SELECT status::text, count(*) FROM tasks WHERE status::text IN ('waiting_children','waiting_answer','ready_to_resume') GROUP BY 1 ORDER BY 1" 2>&1 | redact)"; then
    echo "!! 查不出处在这三个新状态的任务数：$out" >&2
    return 1
  fi
  while read -r st n; do
    [ -n "$st" ] || continue
    case "$n" in ''|*[!0-9]*) echo "!! 认不出查询结果的这一行：$st $n" >&2; return 1 ;; esac
    total=$((total + n))
    echo "处在上一版二进制不认识的状态的任务：$st $n"
  done <<< "$out"
  [ "$total" -eq 0 ] || {
    echo "!! 还有 $total 个任务处在上一版二进制不认识的状态。先把它们按取消收尾，再回退一次（收尾用的 SQL 见 deploy/testbox_switch_control_go.sh 的 refuse_new_states）" >&2
    return 1
  }
}

# refuse_new_states：回退之前、停服务之前的硬检查——没过就到这里为止，什么都不动。
refuse_new_states() {
  new_states_clear || { echo "!! 没有回退" >&2; exit 1; }
}

# as_service <二进制> <control 的参数…>：以服务用户的身份、带着正式单元的 env，在工作目录里跑这个二进制的 control 子命令
# （不打印 env 的值）。换装之前的自检传新程序的副本，补迁移传装好的那一份。
as_service() {
  local bin="$1"
  shift
  ( umask 077; set -a; . "$GO_ENV"; set +a; cd "$(dirname "$BIN")/.." && exec runuser -u "$SERVICE_USER" -- "$bin" control "$@" )
}

# swap_in <文件>：把一个文件原子地换成现在的二进制（属主、权限照 .prev 的）。
swap_in() {
  local owner group mode
  owner="$(stat -c %U "$PREV")" group="$(stat -c %G "$PREV")" mode="$(stat -c %a "$PREV")"
  install -o "$owner" -g "$group" -m "$mode" "$1" "$BIN.new" && mv -f "$BIN.new" "$BIN"
}

# registered：<版本号> 登记的迁移文件名（空 = 没登记）。
registered() { runuser -u postgres -- psql -X -At -d "$DB" -c "select filename from schema_migrations where version = $1"; }

# finish：升级或回退之后的共同核对——探针、在听的是 Go 版、二进制的版本、二进制的哈希（给了才核对）、
# 迁移的登记（want_migration 为空时不核对）。
finish() {
  local want_ver="$1" want_migration="$2" want_sha="${3:-}" who ver sha mig
  # 这个函数都在「… || undo」里调用，出错不会自己中断：每一步都要把失败带出去
  healthy || return 1
  who="$(listener)"
  case "$who" in
    ohpcd-scheduler*) ;;
    *) echo "!! 8091 上在听的不是 Go 版：${who:-（没有人监听）}" >&2; return 1 ;;
  esac
  ver="$(version_of "$BIN")"
  if [ -n "$want_ver" ] && ! printf '%s' "$ver" | grep -qF -- "$want_ver"; then
    echo "!! 版本对不上：二进制是「$ver」，应为「$want_ver」" >&2
    return 1
  fi
  # 版本号在没提交的工作区里每次编译都一样，认「换上去的是哪一份」要靠哈希（want_sha 为空时不核对）
  sha="$(sha256sum "$BIN" | cut -d' ' -f1)"
  if [ -n "$want_sha" ] && [ "$sha" != "$want_sha" ]; then
    echo "!! 换上去的二进制哈希对不上（现在是 ${sha:0:16}…，应为 ${want_sha:0:16}…）" >&2
    return 1
  fi
  if [ -n "$want_migration" ]; then
    mig="$(registered "${want_migration%%_*}")"
    if [ "$mig" != "$want_migration" ]; then
      echo "!! 迁移登记里没有 $want_migration（登记的是：${mig:-无}）" >&2
      return 1
    fi
  fi
  echo "核对通过：/healthz=$WANT_HEALTH /readyz=$WANT_READY；8091 上在听：$who"
  echo "现在的二进制：$ver；sha256 ${sha:0:16}…；$GO_UNIT $(state "$GO_UNIT")"
}

[ "$(id -u)" = 0 ] || die "要用 root 跑"
[ -x "$BIN" ] || die "缺少 $BIN"
[ -r "$GO_ENV" ] || die "缺少 $GO_ENV"
id "$SERVICE_USER" >/dev/null 2>&1 || die "缺少服务用户 $SERVICE_USER"

case "$MODE" in
upgrade)
  NEW="${2:?缺少新二进制的路径}" SHA="${3:?缺少新二进制的 sha256}" VER="${4:?缺少新二进制的版本号}"
  EXPECT_MIGRATION="${EXPECT_MIGRATION:-030_repo_forge_tokens.sql}"
  [ -f "$NEW" ] || die "找不到上传的二进制 $NEW"
  [ "$(sha256sum "$NEW" | cut -d' ' -f1)" = "$SHA" ] || die "上传的二进制的 sha256 对不上（没有改任何东西）"
  [ "$(state "$GO_UNIT")" = active ] || die "Go 版正式单元现在不在运行（$(state "$GO_UNIT")），先确认现状再升级"
  old_ver="$(version_of "$BIN")"
  echo "升级前：$old_ver（$GO_UNIT $(state "$GO_UNIT")）"

  # 1. 新二进制的启动自检（配置 + 连库 + 接线）：不监听端口，服务照常在跑。自检的是上传的新程序，不是装着的这一份
  #    （做法与生产相同：先在程序目录里放一份副本，root 所有、所有用户可执行，服务用户才运行得了它；查完就删）
  install -m 0755 -o root -g root -- "$NEW" "$BIN.check"
  check_rc=0
  check_out="$(as_service "$BIN.check" --check --port "$PORT" 2>&1 | redact)" || check_rc=$?
  rm -f -- "$BIN.check"
  if [ "$check_rc" != 0 ]; then
    echo "!! 新二进制的启动自检没过；没有升级：$check_out" >&2
    exit 1
  fi
  echo "新二进制自检：$check_out"

  # 2. 现在的二进制留作 .prev（回退用）
  cp -p "$BIN" "$PREV.tmp" && mv -f "$PREV.tmp" "$PREV"

  # 3. 备份运行库：管道由本壳层重定向到 root 专属目录，postgres 只往标准输出写；成功了才改成正式的文件名
  install -d -m 0700 "$BACKUP_DIR"
  dump="$BACKUP_DIR/control-before-upgrade-$(date +%Y%m%d-%H%M%S).dump"
  runuser -u postgres -- pg_dump -Fc "$DB" > "$dump.partial" \
    || die "备份没有完成（留下 $dump.partial）；没有升级"
  mv "$dump.partial" "$dump"
  echo "库备份：$dump（$(stat -c %s "$dump") 字节）"

  # 换二进制之后出的错：把上一版换回去、重启、重新核对，再以非 0 退出（库与备份都不动）
  undo() {
    echo "!! $1；把上一版二进制换回去" >&2
    if ! swap_in "$PREV"; then
      echo "!! 上一版二进制也换不回去：从 $PREV 手工恢复" >&2
      report_backups
      exit 1
    fi
    systemctl restart "$GO_UNIT" || true
    restart_verifier
    if healthy; then
      echo "已回到上一版：$(version_of "$BIN")（$GO_UNIT $(state "$GO_UNIT")）" >&2
    else
      echo "!! 上一版也没有通过健康检查，需要人工处理（库备份：$dump）" >&2
    fi
    report_backups
    exit 1
  }

  # 4. 停 → 原子替换 → 补迁移 → 起
  systemctl stop "$GO_UNIT"
  swap_in "$NEW" || undo "替换二进制失败"
  if ! mig_out="$(as_service "$BIN" --migrate 2>&1 | redact)"; then
    printf '%s\n' "$mig_out" >&2
    undo "补迁移没有完成"
  fi
  echo "迁移：$mig_out"
  systemctl start "$GO_UNIT" || undo "正式单元起不来"
  restart_verifier

  # 5. 核对（哈希也要对：换上去的正是核对过哈希的那一份）
  finish "$VER" "$EXPECT_MIGRATION" "$SHA" || undo "升级后的核对没过"
  report_backups
  echo "升级完成：$old_ver → $(version_of "$BIN")"
  ;;
rollback)
  [ -x "$PREV" ] || die "没有上一版二进制（$PREV）：先升级过一次"
  [ "$(state "$GO_UNIT")" = active ] || die "Go 版正式单元现在不在运行（$(state "$GO_UNIT")），先确认现状再回退"
  echo "回退前：$(version_of "$BIN")（$GO_UNIT $(state "$GO_UNIT")）"
  refuse_new_states                  # 还有任务处在上一版不认识的状态时，到这里为止，什么都不动
  systemctl stop "$GO_UNIT"
  # 停服务之后再查一遍：第一次检查到停下之间，Go 版还可能把任务转进新的状态。没过就把服务
  # 重新拉起来——二进制没有换、库没有动，以非 0 退出。
  if ! new_states_clear; then
    echo "!! 停服务之后的回退检查没过，没有回退；把服务重新拉起来" >&2
    systemctl start "$GO_UNIT" || true
    healthy || echo "!! 服务重新拉起后没有通过健康检查，需要人工处理" >&2
    report_backups
    exit 1
  fi
  # 换回去之后在线的应当正是现在这份 .prev：先记下它的哈希
  back_sha="$(sha256sum "$PREV" | cut -d' ' -f1)"
  # 现在这一份留作 .prev：再升级一次就换回它。服务这时已经停了：换不成就把它重新拉起来，别让 8091 空着
  cp -p "$BIN" "$BIN.drill" && cp -p "$PREV" "$PREV.tmp" \
    && mv -f "$PREV.tmp" "$BIN" && mv -f "$BIN.drill" "$PREV" \
    || {
      echo "!! 换回上一版二进制失败；把服务重新拉起来（换到一半的话需要人工处理 $BIN 与 $PREV）" >&2
      systemctl start "$GO_UNIT" || true
      restart_verifier
      exit 1
    }
  systemctl start "$GO_UNIT"
  restart_verifier
  # 回退后不核对迁移的登记：库里的登记保持升级后的样子（021 只新增，上一版不读它；022 另加了三个任务状态值，
  # 回退前要先收尾，见文件头的说明）
  finish "$(version_of "$BIN")" "" "$back_sha" || { echo "!! 回退后的核对没过，需要人工处理" >&2; report_backups; exit 1; }
  echo "回退完成（库没有动；再跑一次 upgrade 就换回新构建）"
  ;;
*)
  echo "用法：upgrade <新二进制> <sha256> <版本号> | rollback" >&2
  exit 2
  ;;
esac
