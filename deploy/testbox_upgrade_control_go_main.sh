#!/usr/bin/env bash
# 测试机：升级共用同一个程序（/opt/ohpcd-scheduler/bin/ohpcd-scheduler）的三个服务，以及在这台机器上做演练和回退。
# 三个服务是：Go 版控制面（ohpcd-control-go-main.service，监听 8091）、接入层（ohpcd-webhook-engine-go.service，
# 监听 8093）、常驻的 Go 版验收器（ohpcd-scheduler-verifier.service；装过才有）。没装接入层的机器跳过接入层的各步。
#
#   bash testbox_upgrade_control_go_main.sh rehearse <新二进制> <sha256> <版本号>   只核对、不替换的演练
#   bash testbox_upgrade_control_go_main.sh upgrade  <新二进制> <sha256> <版本号>   升级
#   bash testbox_upgrade_control_go_main.sh rollback [--restore-db]                换回上一版
#
# upgrade 依次做（换二进制之后任何一步没过，都把上一版换回去、需要时还原库与接入层的小库、重启、重新核对，然后以非 0 退出）：
#   1. 核对上传的二进制的 sha256；用新二进制以服务用户的身份做一遍控制面的启动自检（这时服务照常在跑）；
#   2. 现在的二进制留一份作 .prev；
#   3. 备份运行库：pg_dump 到 /var/backups/ohpcd-control/control-before-upgrade-<时间>.dump（带建库语句）；
#   4. 停控制面与接入层 → 备份接入层的小库 → 用新二进制做接入层的自检（ingress --check）→ 原子替换二进制
#      → 用新二进制补迁移（control --migrate）→ 再做一遍控制面的启动自检 → 起控制面与接入层 → 重启验收器；
#   5. 核对 /healthz 与 /readyz 的正文、接入层的 /healthz、8091 与 8093 上在听的是 Go 版、二进制的版本与哈希、
#      三个服务的进程运行的是不是换上去的那一份、迁移的登记。
# 换二进制之前出的错（核对、自检、备份）不动任何东西。
#
# 换装之前的那一遍自检：新程序带着这个库里还没登记的迁移时，自检停在「登记的迁移都要已经应用」这一步（内核在装配时
# 核对，缺了不往下走）。这一种停下不算自检没过——配置与连库排在它前面，都已经过了；缺的迁移在第 4 步换上新程序之后补，
# 补完再自检一遍。别的失败（配置不对、连不上库……）在换装之前就停，什么都不动。
#
# 库能不能不还原、只换回程序，看新程序的迁移改没改原有的表（下面 NEED_DB_RESTORE）。
#
# rollback：把 .prev 换回去、还原接入层的小库、重启、核对（现在这份留作 .prev，再跑一次 upgrade 就换回新构建）。
#   上一次升级带着 NEED_DB_RESTORE=1 时必须带 --restore-db：连同运行库一起还原成升级前的那一份（迁移把任务表上的列搬走了，
#   上一版程序读不了迁移以后的库）。还原以后，升级以后新产生的记录不保留——还原之前会先报出这段时间新增了多少任务与运行记录。
#   还原库要先把常驻的验收器停下（还原是删掉整个库再重建，它的连接都会被断开），还原以后原来在运行的验收器重新启动，
#   起不来按回退没有完成处理（升级中途失败、由 upgrade 自己还原库的那一条路同样处理）。
#   不带 --restore-db 时库不动。这种回退之前要先收尾：迁移 022 给任务状态加了三个值（waiting_children、waiting_answer、
#   ready_to_resume），比它早的二进制不认识，读到会出错。库里还有任务处在这三个状态时 rollback 会拒绝（见 refuse_new_states）；
#   收尾用的 SQL 在 deploy/testbox_switch_control_go.sh 的 refuse_new_states 一处，不替人执行。
#   这个检查做两次：停服务之前一次（没过就什么都不动），停服务之后、换二进制之前再一次——第一次检查到停下之间，
#   控制面还可能把任务转进新的状态。第二次没过就把服务重新拉起来，二进制不换、库不动，以非 0 退出。
#
# rehearse：只核对、不替换。做 upgrade 换装之前的各步（核对哈希、控制面的自检、接入层对一个副本的自检），再把运行库转储到
#   一个临时库，用新二进制对临时库补迁移、做完整的启动自检——在不动运行库、不停服务的情况下把「补迁移」与「补迁移以后能不能
#   起来」先走一遍。做完删掉临时库与转储文件。
#
# 环境变量：
#   EXPECT_MIGRATION   这次升级应当登记上的迁移文件名，几个用空格分开（核对用；库里缺任何一个都按失败处理）。
#                      缺省 0033_baseline.sql（内核的基线）；带功能包的构建要把功能包的基线也写上，例如
#                      「0033_baseline.sql 1001_baseline.sql 2001_baseline.sql」。
#   NEED_DB_RESTORE    新程序的迁移改动了原有的表、上一版程序不能再对着迁移以后的库运行时设为 1（例如从拆分前的构建
#                      换到拆分后的构建：AI 功能包的迁移 2002 把任务表上的 11 列搬到了 AI 自己的表里）。
#                      这时升级中途失败由脚本还原库，rollback 必须带 --restore-db。缺省 0（迁移只新增，库不用还原）。
#
# 备份只增不删：结束时只报这类备份的份数与总大小。输出里不出现连接串、密钥、令牌。
set -euo pipefail
# 字符集固定成 C.UTF-8，不用调用的人传过来的那一些：这个脚本经 ssh 运行，ssh 缺省会把调用的人的 LANG、LC_* 带过来；
# 带过来的字符集在这台机器上没有安装时，psql（Ubuntu 上是一个 perl 脚本）会在标准错误上打出「Setting locale failed」
# 的警告，而下面几处把查询结果连着标准错误一起读进来再逐行认，警告混进去就被当成「认不出查询结果的这一行」。
# 脚本自己打印的中文不受这一项影响（echo 原样写出 UTF-8 的字节）。
export LC_ALL=C.UTF-8

MODE="${1:?用法：rehearse <新二进制> <sha256> <版本号> | upgrade <新二进制> <sha256> <版本号> | rollback [--restore-db]}"
BIN=/opt/ohpcd-scheduler/bin/ohpcd-scheduler
PREV="$BIN.prev"
GO_UNIT=ohpcd-control-go-main.service
# 常驻的 Go 版验收器（装过才有）：它与控制面共用同一个二进制文件，换过二进制之后要重启一次
VERIFIER_UNIT=ohpcd-scheduler-verifier.service
# 接入层（装过才有）：同一个二进制程序的 ingress 子命令，自己的服务用户、自己的 env 与小库
INGRESS_UNIT=ohpcd-webhook-engine-go.service
GO_ENV=/etc/ohpcd-control/control-go-main.env
INGRESS_ENV=/etc/ohpcd-webhook/engine-go.env
SERVICE_USER=ohpcdctl
INGRESS_USER=ohpcdwh
PORT=8091
INGRESS_PORT=8093
DB=ohpcd_control
BACKUP_DIR=/var/backups/ohpcd-control
STATE_FILE="$BACKUP_DIR/upgrade-state"
# 这次升级应当登记上的迁移文件名（核对用；库里缺任何一个就按失败处理）
EXPECT_MIGRATION="${EXPECT_MIGRATION:-0033_baseline.sql}"
NEED_DB_RESTORE="${NEED_DB_RESTORE:-0}"
WANT_HEALTH='{"ok":true,"service":"ohpcd-control"}'
WANT_READY='{"ok":true,"db":true}'
MIN_FREE_MB=2048
TMPDB=ohpcd_control_rehearsal

die() { echo "!! $*" >&2; exit 1; }
state() { systemctl is-active "$1" 2>/dev/null || true; }
have_unit() { [ -e "/etc/systemd/system/$1" ]; }
db_scalar() { runuser -u postgres -- psql -X -At -d "$DB" -c "$1" 2>/dev/null; }

# restart_verifier：换了二进制之后让常驻的 Go 版验收器用上新的一份。没装这个单元的机器上什么都不做；
# 它重启失败不影响控制面的升级与回退，只报出来。
restart_verifier() {
  have_unit "$VERIFIER_UNIT" || return 0
  systemctl try-restart "$VERIFIER_UNIT" \
    || echo "!! Go 版验收器没有重启成功（$(state "$VERIFIER_UNIT")）；控制面不受影响，需要人工看一眼" >&2
}

# stop_verifier_for_restore：还原库之前把常驻的验收器停掉，并记下它停之前在不在运行（VERIFIER_WAS）。
# 没装这个单元的机器上什么都不做。
stop_verifier_for_restore() {
  VERIFIER_WAS=0
  have_unit "$VERIFIER_UNIT" || return 0
  [ "$(state "$VERIFIER_UNIT")" = active ] && VERIFIER_WAS=1
  systemctl stop "$VERIFIER_UNIT" || true
}

# restore_verifier：验收器被本脚本为还原库停下过以后，按停之前的状态处理。原来在运行的要重新启动，并等它真的在运行——
# 不能用 try-restart：它只重启正在运行的单元，对刚被停掉的单元什么都不做，验收器就会一直停着。原来不在运行的保持不运行。
# 原来在运行而起不来时返回 1，并报出来。
restore_verifier() {
  local _
  if [ "${VERIFIER_WAS:-0}" != 1 ]; then return 0; fi
  systemctl start "$VERIFIER_UNIT" || true
  for _ in $(seq 1 20); do
    [ "$(state "$VERIFIER_UNIT")" = active ] && { echo "Go 版验收器已重新启动：$VERIFIER_UNIT active"; return 0; }
    sleep 0.5
  done
  echo "!! Go 版验收器重新启动以后没有在运行（$(state "$VERIFIER_UNIT")），需要人工处理：systemctl status $VERIFIER_UNIT" >&2
  return 1
}

# resume_verifier：服务重新启动时验收器怎么处理——为还原库停下过（VERIFIER_WAS 有值）就按 restore_verifier，
# 没停下过（二进制换过、验收器一直在跑）就重启一次让它用上新的一份。
resume_verifier() {
  if [ -n "${VERIFIER_WAS:-}" ]; then restore_verifier; else restart_verifier; fi
}

# version_of：某个二进制自己报的版本（第一行）。
version_of() { "$1" version 2>/dev/null | head -n 1 || echo '（取不到版本）'; }

# redact：报错里万一带着连接串，打掉 @ 之间的凭证部分。
redact() { sed -E 's#(postgres(ql)?(\+[a-z]+)?://)[^[:space:]]+#\1<已打码>#g'; }

# run_as <二进制> <env 文件> <用户> <工作目录> [变量=值 …] -- <子命令与参数…>：以指定用户的身份、带着指定单元的 env
# （可以再盖几项），在指定目录里运行这个二进制。不打印 env 的值；盖上去的项用 export 交给 runuser，不出现在任何进程的参数里。
run_as() {
  local bin="$1" envf="$2" user="$3" wd="$4"
  shift 4
  (
    umask 077
    set -a; . "$envf"; set +a
    while [ "${1:-}" != -- ]; do export "$1"; shift; done
    shift
    cd "$wd" && exec runuser -u "$user" -- "$bin" "$@"
  )
}

# as_service <二进制> <control 的参数…>：以控制面服务用户的身份、带着正式单元的 env，在工作目录里运行这个二进制的 control 子命令。
# 换装之前的自检传新程序的副本，补迁移传装好的那一份。
as_service() { run_as "$1" "$GO_ENV" "$SERVICE_USER" "$(dirname "$BIN")/.." -- control "${@:2}"; }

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

# ingress_healthy：接入层的存活探针——正文以 {"ok":true, 开头（后面是接入模式与待处理的投递数，各台机器不同）。
ingress_healthy() {
  local body="" _ 
  for _ in $(seq 1 40); do
    body="$(curl -fsS --max-time 2 "http://127.0.0.1:$INGRESS_PORT/healthz" 2>/dev/null || true)"
    case "$body" in '{"ok":true,'*) break ;; esac
    sleep 0.5
  done
  case "$body" in
    '{"ok":true,'*) return 0 ;;
  esac
  echo "!! 接入层 /healthz 正文不对：${body:-（20 秒内没答）}（要以 {\"ok\":true, 开头）" >&2
  return 1
}

# listener_on <端口>：这个端口上是谁在听（行形如 … users:(("ohpcd-scheduler",pid=…)）
listener_on() {
  ss -ltnp 2>/dev/null | awk -v tail=":$1" 'index($4, tail) { if (match($0, /users:\(\("[^"]+"/)) print substr($0, RSTART+9, RLENGTH-10) }' | head -n 1
}

# running_new <单元> <哈希>：这个单元的进程运行的是不是换上去的那一份程序。磁盘上的文件换了还不够——换之前起的进程
# 运行的仍是旧的那一份（/proc/<pid>/exe 指向已经被替换掉的旧文件）。单元没装、没在运行的不核对。
running_new() {
  local unit="$1" want="$2" pid sha
  pid="$(systemctl show -p MainPID --value "$unit" 2>/dev/null || true)"
  case "$pid" in ''|0) return 0 ;; esac
  sha="$(sha256sum "/proc/$pid/exe" 2>/dev/null | cut -d' ' -f1 || true)"
  if [ "$sha" != "$want" ]; then
    echo "!! $unit 的进程（pid $pid）运行的不是换上去的那一份程序（sha256 ${sha:0:16}…，应为 ${want:0:16}…）" >&2
    return 1
  fi
}

# report_backups：备份目录里这类备份的份数与总大小（不删任何一份）。
report_backups() {
  local n bytes m
  n="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'control-*.dump' 2>/dev/null | wc -l)"
  bytes="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'control-*.dump' -printf '%s\n' 2>/dev/null | awk '{ s += $1 } END { printf "%d", s }')"
  m="$(find "$BACKUP_DIR" -maxdepth 1 -type d -name 'ingress-db-*' 2>/dev/null | wc -l)"
  echo "备份目录 $BACKUP_DIR：control-*.dump 共 $n 份，合计 $bytes 字节；接入层小库 $m 份（都不自动删除）"
}

# check_new <二进制的副本>：换装之前、以服务用户的身份做控制面的启动自检（配置 + 连库 + 接线；不监听端口，服务照常在跑）。
# 返回 0 = 通过；10 = 只差迁移（缺的文件名打在标准输出上）；1 = 没过（原因打在标准错误上）。
check_new() {
  local bin="$1" rc=0 out="" err_text="" last
  err_file="$(mktemp /tmp/ohpcd-upgrade-check.XXXXXX)"
  out="$(as_service "$bin" --check --port "$PORT" 2>"$err_file" | redact)" || rc=$?
  err_text="$(redact < "$err_file")"
  rm -f -- "$err_file"
  if [ "$rc" = 0 ]; then
    echo "新二进制的控制面自检：$out"
    return 0
  fi
  last="$(printf '%s\n' "$err_text" | tail -n 1)"
  if [ "$rc" = 4 ] && printf '%s' "$last" | grep -q -F -- "数据库还没有应用这些迁移，先运行 ohpcd-scheduler control --migrate："; then
    echo "新二进制的控制面自检：配置与连库通过；库里缺下面这些迁移，换上新程序以后补：${last#*control --migrate：}"
    return 10
  fi
  echo "!! 新二进制的控制面自检没过（退出码 $rc）：$out" >&2
  [ -z "$err_text" ] || printf '%s\n' "$err_text" >&2
  return 1
}

# ingress_db_path：接入层小库的路径（接入层 env 里的 OHPCD_WEBHOOK_DB_PATH；没写就是程序的缺省值）。
ingress_db_path() {
  ( set -a; . "$INGRESS_ENV"; set +a; printf '%s' "${OHPCD_WEBHOOK_DB_PATH:-/var/lib/ohpcd-webhook/engine.db}" )
}

# ingress_check <二进制> <小库的路径> <缓存目录>：以接入层服务用户的身份做接入层的启动自检（配置 + 打开小库，不起服务）。
# 自检时把接入层的后台循环、调度、对账都关掉：自检只为核对配置与小库能打开，不该顺手做起事来。
ingress_check() {
  local bin="$1" db="$2" cache="$3" out="" rc=0
  out="$(run_as "$bin" "$INGRESS_ENV" "$INGRESS_USER" "$(dirname "$BIN")/.." \
        "OHPCD_WEBHOOK_DB_PATH=$db" "OHPCD_WEBHOOK_ARCHIVE_CACHE_DIR=$cache" \
        OHPCD_WEBHOOK_LOOPS_ENABLED=false OHPCD_WEBHOOK_SCHEDULER_ENABLED=false OHPCD_WEBHOOK_RECONCILE_ENABLED=false \
        -- ingress --check 2>&1 | redact)" || rc=$?
  if [ "$rc" != 0 ] || ! printf '%s' "$out" | grep -q -F -- "配置可用："; then
    echo "!! 新二进制的接入层自检没过（退出码 $rc）：$out" >&2
    return 1
  fi
  echo "新二进制的接入层自检：$out"
}

# save_ingress_db：接入层已经停了，把小库（以及同目录的 -wal、-shm）拷一份，目录名记进 upgrade-state。
save_ingress_db() {
  local p b s
  p="$(ingress_db_path)"; b="$(basename "$p")"
  INGRESS_DIR="$BACKUP_DIR/ingress-db-before-upgrade-$(date +%Y%m%d-%H%M%S)"
  install -d -m 0700 "$INGRESS_DIR"
  for s in "" -wal -shm; do
    if [ -e "$p$s" ]; then cp -p -- "$p$s" "$INGRESS_DIR/$b$s"; fi
  done
  INGRESS_SAVED=1
  {
    echo "ingress_dir=$INGRESS_DIR"
    cat "$STATE_FILE"
  } > "$STATE_FILE.new" && mv -f "$STATE_FILE.new" "$STATE_FILE"
  echo "接入层小库备份：$INGRESS_DIR"
}

# restore_ingress_db：接入层已经停了，把小库换回最近一次升级之前的那一份（新程序可能改过它的表结构）。
restore_ingress_db() {
  local dir p b s
  dir="$(sed -n 's/^ingress_dir=//p' "$STATE_FILE" 2>/dev/null | tail -n 1)"
  if [ -z "$dir" ]; then
    # 上一次升级不是这个版本的脚本做的：新程序没有经它碰过小库，小库不用换回
    echo "没有接入层小库的备份记录（$STATE_FILE 里没有 ingress_dir=）：小库不动"
    return 0
  fi
  if [ ! -d "$dir" ]; then
    echo "!! 接入层小库的备份目录不在了（$dir），小库没有换回，需要人工处理" >&2
    return 1
  fi
  p="$(ingress_db_path)"; b="$(basename "$p")"
  rm -f -- "$p" "$p-wal" "$p-shm"
  cp -p -- "$dir/$b" "$p"
  for s in -wal -shm; do
    if [ -e "$dir/$b$s" ]; then cp -p -- "$dir/$b$s" "$p$s"; fi
  done
  echo "接入层小库已换回升级前的那一份（$dir）"
}

# restore_db <带建库语句的转储>：把运行库还原成转储时的样子。调用之前三个服务都要停掉（不然删不掉库）。
# 转储带建库语句（pg_dump -C），恢复到 postgres 库上就是「按原来的属主与区域设置重建 $DB，再灌入数据」。
# 转储经标准输入交给 pg_restore：postgres 用户不用能读备份目录。
restore_db() {
  local dump="$1" rc=0
  if [ ! -s "$dump" ]; then
    echo "!! 找不到库的转储 $dump，库没有还原，需要人工处理" >&2
    return 1
  fi
  runuser -u postgres -- psql -X -At -d postgres -c "DROP DATABASE IF EXISTS $DB WITH (FORCE)" >/dev/null \
    || { echo "!! 删不掉现在的 $DB，库没有还原，需要人工处理" >&2; return 1; }
  runuser -u postgres -- pg_restore -C -d postgres < "$dump" || rc=$?
  if [ "$rc" != 0 ]; then
    echo "!! 库还原没有完成（pg_restore 退出码 $rc；转储在 $dump），需要人工处理" >&2
    return 1
  fi
  echo "运行库已还原成 $dump"
}

# new_states_clear：还有没有任务处在这三个新状态——只查、只报告（没有 → 返回 0；有、或查不出来 → 返回 1）。
# 停服务之前与之后各查一次（下面的 refuse_new_states 与 rollback 一段）。迁移 022 给任务状态加了三个值（waiting_children、waiting_answer、
# ready_to_resume），比它早的二进制不认识。还有任务处在这三个状态时拒绝只换程序的回退，只打印各状态的数量——收尾办法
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

# refuse_new_states：只换程序的回退之前、停服务之前的硬检查——没过就到这里为止，什么都不动。
refuse_new_states() {
  new_states_clear || { echo "!! 没有回退" >&2; exit 1; }
}

# swap_in <文件>：把一个文件原子地换成现在的二进制（属主、权限照 .prev 的）。
swap_in() {
  local owner group mode
  owner="$(stat -c %U "$PREV")" group="$(stat -c %G "$PREV")" mode="$(stat -c %a "$PREV")"
  install -o "$owner" -g "$group" -m "$mode" "$1" "$BIN.new" && mv -f "$BIN.new" "$BIN"
}

# registered：<版本号> 登记的迁移文件名（空 = 没登记）。
registered() { runuser -u postgres -- psql -X -At -d "$DB" -c "select filename from schema_migrations where version = $1"; }

# finish：升级或回退之后的共同核对——控制面的探针、接入层的探针（该运行时）、两个端口上在听的是 Go 版、二进制的版本、
# 二进制的哈希、三个服务的进程运行的是不是这一份（给了哈希才核对）、迁移的登记（EXPECT_MIGRATION 为空时不核对）。
finish() {
  local want_ver="$1" want_sha="${2:-}" who ver sha m mig
  # 这个函数都在「… || undo」里调用，出错不会自己中断：每一步都要把失败带出去
  healthy || return 1
  who="$(listener_on "$PORT")"
  case "$who" in
    ohpcd-scheduler*) ;;
    *) echo "!! $PORT 上在听的不是 Go 版：${who:-（没有人监听）}" >&2; return 1 ;;
  esac
  if [ "$INGRESS_RUN" = 1 ]; then
    ingress_healthy || return 1
    who="$(listener_on "$INGRESS_PORT")"
    case "$who" in
      ohpcd-scheduler*) ;;
      *) echo "!! $INGRESS_PORT 上在听的不是 Go 版：${who:-（没有人监听）}" >&2; return 1 ;;
    esac
  fi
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
  if [ -n "$want_sha" ]; then
    for m in "$GO_UNIT" "$VERIFIER_UNIT" "$INGRESS_UNIT"; do
      if have_unit "$m"; then running_new "$m" "$want_sha" || return 1; fi
    done
  fi
  for m in $EXPECT_MIGRATION; do
    mig="$(registered "${m%%_*}")"
    if [ "$mig" != "$m" ]; then
      echo "!! 迁移登记里没有 $m（登记的是：${mig:-无}）" >&2
      return 1
    fi
  done
  echo "核对通过：/healthz=$WANT_HEALTH /readyz=$WANT_READY；$PORT 上在听：$(listener_on "$PORT")"
  if [ "$INGRESS_RUN" = 1 ]; then
    echo "接入层的 /healthz 正文的开头：$(curl -fsS --max-time 3 "http://127.0.0.1:$INGRESS_PORT/healthz" 2>/dev/null | head -c 60)"
  fi
  echo "现在的二进制：$ver；sha256 ${sha:0:16}…；$GO_UNIT $(state "$GO_UNIT")"
  if [ -n "$want_sha" ]; then
    for m in "$GO_UNIT" "$VERIFIER_UNIT" "$INGRESS_UNIT"; do
      if have_unit "$m"; then echo "运行着这一份程序的进程：$m $(state "$m")"; fi
    done
  fi
}

# ingress_state：这次升级中接入层要不要跟着停、起、核对——装了单元而且现在在运行才做；装了没在运行的保持不运行，没装的跳过。
ingress_state() {
  INGRESS_RUN=0
  if have_unit "$INGRESS_UNIT" && [ -r "$INGRESS_ENV" ]; then
    if [ "$(state "$INGRESS_UNIT")" = active ]; then
      INGRESS_RUN=1
    else
      echo "接入层 $INGRESS_UNIT 装了但不在运行（$(state "$INGRESS_UNIT")）：保持不运行，接入层只做小库备份"
    fi
  else
    echo "这台机器没有装接入层（$INGRESS_UNIT 或 $INGRESS_ENV 不在）：跳过接入层的各步"
  fi
}

# rehearse_migrate <二进制的副本>：迁移演练——把运行库转储到一个临时库，用新二进制对临时库补迁移，再对临时库做完整的启动自检。
# 运行库本身不动，三个服务照常运行；做完删掉临时库与转储文件。临时库的连接串只在脚本内部由运行库的连接串换一个库名得来，不打印。
rehearse_migrate() {
  local bin="$1" dir url tmp_url owner enc collate ctype out="" rc=0 ok=0
  dir="$(mktemp -d /tmp/ohpcd-rehearse.XXXXXX)"
  chmod 0700 "$dir"
  echo "迁移演练：把运行库 $DB（$(runuser -u postgres -- psql -X -At -c "select pg_size_pretty(pg_database_size('$DB'))" | head -n 1)）转储到临时库 $TMPDB……"
  if runuser -u postgres -- pg_dump -Fc "$DB" > "$dir/main.dump.partial"; then
    mv -f "$dir/main.dump.partial" "$dir/main.dump"
  else
    rm -rf -- "$dir"
    echo "!! 转储没有完成，迁移演练没有做" >&2
    return 1
  fi
  chmod 0600 "$dir/main.dump"
  echo "转储完成：$(stat -c %s "$dir/main.dump") 字节；$(date '+%H:%M:%S')"
  # 临时库按运行库的属主、编码与区域设置建（PG 15 起 public 模式归库的属主，属主不对的话服务用户在里面建不了表）
  read -r owner enc collate ctype < <(runuser -u postgres -- psql -X -At -F ' ' -d postgres \
      -c "select pg_get_userbyid(datdba), pg_encoding_to_char(encoding), datcollate, datctype from pg_database where datname = '$DB'")
  if [ -z "${owner:-}" ]; then
    rm -rf -- "$dir"
    echo "!! 读不出运行库的属主、编码与区域设置，迁移演练没有做" >&2
    return 1
  fi
  runuser -u postgres -- dropdb --if-exists "$TMPDB"
  runuser -u postgres -- createdb -T template0 -O "$owner" -E "$enc" --lc-collate="$collate" --lc-ctype="$ctype" "$TMPDB" \
    || { rm -rf -- "$dir"; echo "!! 建临时库失败" >&2; return 1; }
  echo "把转储灌进临时库……$(date '+%H:%M:%S')"
  if ! runuser -u postgres -- pg_restore -d "$TMPDB" < "$dir/main.dump" > "$dir/restore.log" 2>&1; then
    echo "!! 灌入没有完成（前几行）：" >&2; head -n 5 "$dir/restore.log" >&2
  else
    ok=1
  fi
  rm -f -- "$dir/main.dump"
  if [ "$ok" = 1 ]; then
    echo "灌入完成：$(date '+%H:%M:%S')"
    url="$( (set -a; . "$GO_ENV"; set +a; printf '%s' "$OHPCD_CONTROL_DB_URL") )"
    # 只换连接串里的库名：其余各段原样保留（连接串不经过命令参数，也不打印）
    tmp_url="$(printf '%s' "$url" | python3 -c 'import sys, urllib.parse as u
p = u.urlsplit(sys.stdin.read().strip())
print(u.urlunsplit((p.scheme, p.netloc, "/" + sys.argv[1], p.query, p.fragment)))' "$TMPDB")"
    unset url
    out="$(run_as "$bin" "$GO_ENV" "$SERVICE_USER" "$(dirname "$BIN")/.." "OHPCD_CONTROL_DB_URL=$tmp_url" -- control --migrate 2>&1 | redact)" || rc=$?
    echo "对临时库补迁移（退出码 $rc）：$out"
    if [ "$rc" = 0 ]; then
      out="$(run_as "$bin" "$GO_ENV" "$SERVICE_USER" "$(dirname "$BIN")/.." "OHPCD_CONTROL_DB_URL=$tmp_url" -- control --check --port "$PORT" 2>&1 | redact)" || rc=$?
      echo "对临时库做完整的启动自检（退出码 $rc）：$out"
    fi
    unset tmp_url
    echo "临时库里登记的迁移：$(runuser -u postgres -- psql -X -At -d "$TMPDB" -c "select string_agg(version::text, ',' order by version) from schema_migrations where version >= 30")"
    echo "临时库的任务表上还有没有 AI 功能包的那 10 列（0 = 已经搬走）：$(runuser -u postgres -- psql -X -At -d "$TMPDB" -c "select count(*) from information_schema.columns where table_name = 'tasks' and column_name in ('team_id','task_type_name','task_type_version','risk_level','data_sensitivity','ruleset_ref','routing_decision','tree_id','parent_task_id','depth')")"
    echo "任务数：运行库 $(db_scalar 'select count(*) from tasks')，临时库 $(runuser -u postgres -- psql -X -At -d "$TMPDB" -c 'select count(*) from tasks')"
  fi
  runuser -u postgres -- dropdb --if-exists "$TMPDB"
  rm -rf -- "$dir"
  if [ "$ok" = 1 ] && [ "$rc" = 0 ]; then return 0; fi
  return 1
}

# rehearse_ingress <二进制的副本>：接入层的自检对小库的一份副本来做——接入层在运行，直接用新程序打开它自己的小库不合适。
# 副本用 sqlite3 的 .backup 取（接入层在运行，直接拷文件可能拷到写到一半的）。
rehearse_ingress() {
  local bin="$1" p b dir rc=0
  p="$(ingress_db_path)"; b="$(basename "$p")"
  dir="$(mktemp -d /tmp/ohpcd-ingress-check.XXXXXX)"
  chown "$INGRESS_USER": "$dir"; chmod 0700 "$dir"
  if ! runuser -u "$INGRESS_USER" -- sqlite3 "$p" ".backup '$dir/$b'" 2>/dev/null; then
    cp -p -- "$p" "$dir/$b"; chown "$INGRESS_USER": "$dir/$b"
  fi
  echo "接入层小库的副本：$(stat -c %s "$dir/$b") 字节"
  ingress_check "$bin" "$dir/$b" "$dir/archive-cache" || rc=$?
  rm -rf -- "$dir"
  return "$rc"
}

[ "$(id -u)" = 0 ] || die "要用 root 跑"
[ -x "$BIN" ] || die "缺少 $BIN"
[ -r "$GO_ENV" ] || die "缺少 $GO_ENV"
id "$SERVICE_USER" >/dev/null 2>&1 || die "缺少服务用户 $SERVICE_USER"
INGRESS_RUN=0
INGRESS_SAVED=0
err_file=""
VERIFIER_WAS=""      # 空＝这次运行还没有为还原库停下过验收器；0、1＝停下时它不在运行、在运行

case "$MODE" in
rehearse|upgrade)
  NEW="${2:?缺少新二进制的路径}" SHA="${3:?缺少新二进制的 sha256}" VER="${4:?缺少新二进制的版本号}"
  [ -f "$NEW" ] || die "找不到上传的二进制 $NEW"
  [ "$(sha256sum "$NEW" | cut -d' ' -f1)" = "$SHA" ] || die "上传的二进制的 sha256 对不上（没有改任何东西）"
  [ "$(state "$GO_UNIT")" = active ] || die "Go 版正式单元现在不在运行（$(state "$GO_UNIT")），先确认现状再升级"
  avail="$(df -Pm "$BACKUP_DIR" 2>/dev/null | awk 'NR == 2 { print $4 }')"
  if [ -n "$avail" ] && [ "$avail" -lt "$MIN_FREE_MB" ]; then
    die "备份目录所在的文件系统只剩 ${avail} MB，不足 ${MIN_FREE_MB} MB，先清理再做"
  fi
  old_ver="$(version_of "$BIN")"
  echo "升级前：$old_ver（$GO_UNIT $(state "$GO_UNIT")）"
  ingress_state
  case "$NEED_DB_RESTORE" in 0|1) ;; *) die "NEED_DB_RESTORE 只能是 0 或 1" ;; esac

  # 1. 新二进制的启动自检（配置 + 连库 + 接线）：不监听端口，服务照常在跑。自检的是上传的新程序，不是装着的这一份
  #    （做法与生产相同：先在程序目录里放一份副本，root 所有、所有用户可执行，服务用户才运行得了它；查完就删）
  install -m 0755 -o root -g root -- "$NEW" "$BIN.check"
  check_rc=0
  check_new "$BIN.check" || check_rc=$?
  if [ "$check_rc" = 1 ]; then
    rm -f -- "$BIN.check"
    exit 1
  fi
  pending="$([ "$check_rc" = 10 ] && echo 有 || echo 无)"

  if [ "$MODE" = rehearse ]; then
    echo "== 演练：只核对，不替换"
    echo "接入层：$INGRESS_UNIT $(state "$INGRESS_UNIT")；验收器：$VERIFIER_UNIT $(state "$VERIFIER_UNIT")"
    echo "接入层 /healthz 正文的开头：$(curl -fsS --max-time 3 "http://127.0.0.1:$INGRESS_PORT/healthz" 2>/dev/null | head -c 60)"
    echo "现在登记的迁移（第 30 版起）：$(runuser -u postgres -- psql -X -At -F ' ' -d "$DB" -c "select string_agg(version::text || ' ' || filename, '；' order by version) from schema_migrations where version >= 30")"
    echo "任务数：$(db_scalar 'select count(*) from tasks')；处在回退时要留意的三个状态的任务：$(db_scalar "select count(*) from tasks where status::text in ('waiting_children','waiting_answer','ready_to_resume')")"
    if ! new_states_clear; then echo "（以上：只换程序的回退现在会被拒绝）" >&2; fi
    report_backups
    echo "备份目录所在文件系统可用：${avail:-?} MB"
    if [ "$INGRESS_RUN" = 1 ]; then
      rehearse_ingress "$BIN.check" || echo "!! 接入层的自检没过（见上）；正式升级会在这一步停下，不替换二进制" >&2
    fi
    if [ "$pending" = 有 ]; then
      rehearse_migrate "$BIN.check" || echo "!! 迁移演练没有通过（见上）" >&2
    else
      echo "库里不缺迁移，迁移演练没有可做的；用新程序对运行库做的自检已经通过"
    fi
    rm -f -- "$BIN.check"
    echo "演练结束：没有改动任何东西（三个服务照常运行，二进制、运行库、接入层小库都没有动）"
    exit 0
  fi

  # 2. 现在的二进制留作 .prev（回退用）
  cp -p "$BIN" "$PREV.tmp" && mv -f "$PREV.tmp" "$PREV"

  # 3. 备份运行库（带建库语句，回退时才能按原样重建）：管道由本壳层重定向到 root 专属目录，postgres 只往标准输出写；
  #    成功了才改成正式的文件名
  install -d -m 0700 "$BACKUP_DIR"
  dump="$BACKUP_DIR/control-before-upgrade-$(date +%Y%m%d-%H%M%S).dump"
  runuser -u postgres -- pg_dump -Fc -C "$DB" > "$dump.partial" \
    || die "备份没有完成（留下 $dump.partial）；没有升级"
  mv "$dump.partial" "$dump"
  echo "库备份：$dump（$(stat -c %s "$dump") 字节）"
  tasks_before="$(db_scalar 'select count(*) from tasks')"
  migrations_before="$(db_scalar 'select count(*) from schema_migrations')"
  {
    echo "dump=$dump"
    echo "restore_db=$NEED_DB_RESTORE"
    echo "from_version=$old_ver"
    echo "tasks=$tasks_before"
    echo "at=$(date '+%Y-%m-%d %H:%M:%S %z')"
  } > "$STATE_FILE.new" && mv -f "$STATE_FILE.new" "$STATE_FILE"

  # 换二进制之后出的错：把上一版换回去、重启、重新核对，再以非 0 退出。迁移已经动过、而新程序的迁移改了原有的表时，连库一起还原；
  # 新程序碰过接入层的小库时，小库也换回。库备份与接入层小库的备份都不删。
  undo() {
    echo "!! $1；把上一版换回去" >&2
    rm -f -- "$BIN.check"
    if ! swap_in "$PREV"; then
      echo "!! 上一版二进制也换不回去：从 $PREV 手工恢复" >&2
      report_backups
      exit 1
    fi
    if [ "$MIGRATED" = 1 ] && [ "$NEED_DB_RESTORE" = 1 ]; then
      stop_verifier_for_restore
      restore_db "$dump" || echo "!! 库没有还原成升级前的样子，需要人工处理（转储在 $dump）" >&2
    fi
    if [ "$INGRESS_SAVED" = 1 ]; then
      restore_ingress_db || echo "!! 接入层小库没有换回，需要人工处理" >&2
    fi
    systemctl start "$GO_UNIT" || true
    resume_verifier
    if [ "$INGRESS_RUN" = 1 ]; then systemctl start "$INGRESS_UNIT" || true; fi
    if healthy; then
      echo "已回到上一版：$(version_of "$BIN")（$GO_UNIT $(state "$GO_UNIT")）" >&2
    else
      echo "!! 上一版也没有通过健康检查，需要人工处理（库备份：$dump）" >&2
    fi
    report_backups
    exit 1
  }
  MIGRATED=0

  # 4. 停 → 备份接入层小库 → 接入层自检 → 原子替换 → 补迁移 → 控制面自检 → 起
  systemctl stop "$GO_UNIT"
  if [ "$INGRESS_RUN" = 1 ]; then systemctl stop "$INGRESS_UNIT"; fi
  if [ "$INGRESS_RUN" = 1 ]; then
    save_ingress_db
    p="$(ingress_db_path)"
    ingress_check "$BIN.check" "$p" "$(dirname "$p")/archive-cache" \
      || undo "新二进制的接入层自检没有通过（二进制没有替换）"
  fi
  swap_in "$NEW" || undo "替换二进制失败"
  rm -f -- "$BIN.check"
  MIGRATED=1
  if ! mig_out="$(as_service "$BIN" --migrate 2>&1 | redact)"; then
    printf '%s\n' "$mig_out" >&2
    undo "补迁移没有完成"
  fi
  echo "迁移：$mig_out"
  # 补迁移之后、起服务之前，再用装好的程序自检一遍（这时迁移都已登记，接线这一步才走得通）
  check_new "$BIN" || undo "补迁移之后新程序的启动自检没过"
  systemctl start "$GO_UNIT" || undo "正式单元起不来"
  restart_verifier
  if [ "$INGRESS_RUN" = 1 ]; then systemctl start "$INGRESS_UNIT" || undo "接入层起不来"; fi

  # 5. 核对（哈希也要对：换上去的正是核对过哈希的那一份；三个服务的进程运行的也都是它）
  finish "$VER" "$SHA" || undo "升级后的核对没过"
  report_backups
  echo "升级完成：$old_ver → $(version_of "$BIN")"
  if [ "$NEED_DB_RESTORE" = 1 ]; then
    echo "回退办法：上一次升级的迁移改动了原有的表，只能用「rollback --restore-db」连同库一起还原成 $dump（升级以后新产生的记录不保留）"
  else
    echo "回退办法：用「rollback」只换回程序，库不动；要连同库一起还原用「rollback --restore-db」（还原成 $dump，升级以后新产生的记录不保留）"
  fi
  ;;
rollback)
  RESTORE_DB=0
  case "${2:-}" in
    "") ;;
    --restore-db) [ -z "${3:-}" ] || die "用法：rollback [--restore-db]"; RESTORE_DB=1 ;;
    *) die "用法：rollback [--restore-db]" ;;
  esac
  [ -x "$PREV" ] || die "没有上一版二进制（$PREV）：先升级过一次"
  [ "$(state "$GO_UNIT")" = active ] || die "Go 版正式单元现在不在运行（$(state "$GO_UNIT")），先确认现状再回退"
  need="$(sed -n 's/^restore_db=//p' "$STATE_FILE" 2>/dev/null | tail -n 1)"
  dump="$(sed -n 's/^dump=//p' "$STATE_FILE" 2>/dev/null | tail -n 1)"
  if [ "$need" = 1 ] && [ "$RESTORE_DB" = 0 ]; then
    die "上一次升级的迁移改动了原有的表（NEED_DB_RESTORE=1）：只换回程序的话，上一版程序读不了现在的库。要连同库一起还原，用 rollback --restore-db（升级以后新产生的记录不保留）"
  fi
  echo "回退前：$(version_of "$BIN")（$GO_UNIT $(state "$GO_UNIT")）"
  ingress_state
  if [ "$RESTORE_DB" = 1 ]; then
    tasks_now="$(db_scalar 'select count(*) from tasks')"
    runs_now="$(db_scalar 'select count(*) from runs' || echo '?')"
    tasks_backup="$(sed -n 's/^tasks=//p' "$STATE_FILE" | tail -n 1)"
    echo "连同库一起还原成 $(sed -n 's/^at=//p' "$STATE_FILE" | tail -n 1) 的备份（$(sed -n 's/^from_version=//p' "$STATE_FILE" | tail -n 1)）：现在任务 $tasks_now 个、运行记录 $runs_now 个；备份里任务 ${tasks_backup:-?} 个。升级以后新产生的记录不保留"
  else
    refuse_new_states                  # 还有任务处在上一版不认识的状态时，到这里为止，什么都不动
  fi
  systemctl stop "$GO_UNIT"
  if [ "$INGRESS_RUN" = 1 ]; then systemctl stop "$INGRESS_UNIT"; fi
  if [ "$RESTORE_DB" = 0 ]; then
    # 停服务之后再查一遍：第一次检查到停下之间，控制面还可能把任务转进新的状态。没过就把服务
    # 重新拉起来——二进制没有换、库没有动，以非 0 退出。
    if ! new_states_clear; then
      echo "!! 停服务之后的回退检查没过，没有回退；把服务重新拉起来" >&2
      systemctl start "$GO_UNIT" || true
      if [ "$INGRESS_RUN" = 1 ]; then systemctl start "$INGRESS_UNIT" || true; fi
      healthy || echo "!! 服务重新拉起后没有通过健康检查，需要人工处理" >&2
      report_backups
      exit 1
    fi
  fi
  # 换回去之后在线的应当正是现在这份 .prev：先记下它的哈希
  back_sha="$(sha256sum "$PREV" | cut -d' ' -f1)"
  # 现在这一份留作 .prev：再升级一次就换回它。服务这时已经停了：换不成就把它重新拉起来，别让端口空着
  cp -p "$BIN" "$BIN.drill" && cp -p "$PREV" "$PREV.tmp" \
    && mv -f "$PREV.tmp" "$BIN" && mv -f "$BIN.drill" "$PREV" \
    || {
      echo "!! 换回上一版二进制失败；把服务重新拉起来（换到一半的话需要人工处理 $BIN 与 $PREV）" >&2
      systemctl start "$GO_UNIT" || true
      restart_verifier
      if [ "$INGRESS_RUN" = 1 ]; then systemctl start "$INGRESS_UNIT" || true; fi
      exit 1
    }
  if [ "$RESTORE_DB" = 1 ]; then
    stop_verifier_for_restore
    restore_db "$dump" || echo "!! 库没有还原：上一版程序对着现在的库可能出错，需要人工处理（转储在 $dump）" >&2
  fi
  if [ "$INGRESS_RUN" = 1 ]; then
    restore_ingress_db || echo "!! 接入层小库没有换回，需要人工处理" >&2
  fi
  systemctl start "$GO_UNIT"
  verifier_ok=0
  resume_verifier && verifier_ok=1
  if [ "$INGRESS_RUN" = 1 ]; then systemctl start "$INGRESS_UNIT"; fi
  # 回退后不核对迁移的登记（NEED_DB_RESTORE=0 时库里的登记保持升级后的样子：新增的表与列上一版不读；
  # 022 另加了三个任务状态值，回退前要先收尾，见文件头的说明；NEED_DB_RESTORE=1 时库就是升级前的那一份）
  EXPECT_MIGRATION=""
  finish "$(version_of "$BIN")" "$back_sha" || { echo "!! 回退后的核对没过，需要人工处理" >&2; report_backups; exit 1; }
  [ "$verifier_ok" = 1 ] || { echo "!! 回退后的核对没过：原来在运行的 Go 版验收器没有重新起来，需要人工处理" >&2; report_backups; exit 1; }
  if [ "$RESTORE_DB" = 1 ]; then
    echo "回退完成：程序与库都回到上一次升级之前（再跑一次 upgrade 就换回新构建）"
  else
    echo "回退完成（库没有动；再跑一次 upgrade 就换回新构建）"
  fi
  ;;
*)
  echo "用法：rehearse <新二进制> <sha256> <版本号> | upgrade <新二进制> <sha256> <版本号> | rollback [--restore-db]" >&2
  exit 2
  ;;
esac
