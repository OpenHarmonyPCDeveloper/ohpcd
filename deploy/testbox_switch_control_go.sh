#!/usr/bin/env bash
# 测试机：控制面在「Go 版正式单元」与「Python 版」之间切换。两边听同一个端口（8091）、用同一个库和产物目录，
# 所以门户的代理、接入层的回调、工位的入口、验收器的上报都不用改——换的只是谁在 8091 上应答。
#
#   bash testbox_switch_control_go.sh to-go        Python 版停掉并取消开机自启（单元文件保留），Go 版正式单元接管 8091
#   bash testbox_switch_control_go.sh to-python    回退：Go 版正式单元停掉，Python 版恢复
#
# to-python 先查一遍任务的状态（见下面 refuse_new_states）：还有任务处在 Go 版才有的三个状态时拒绝切换，
# 打印各状态的数量与收尾用的 SQL，不自动执行。这个检查做两次：停 Go 版之前一次，停掉之后、
# 起 Python 版之前再一次——第一次检查到停下之间，Go 版还可能把任务转进新的状态。第二次没过就把 Go 版照原样
# 拉起来（Python 版不动），以非 0 退出。
# to-go 的前提：Go 版已经按 scripts/deploy_testbox_control_go.sh 装到 /opt/ohpcd-scheduler/bin，并且并行验证通过。
# to-go 之前先留一份数据库备份（/var/backups/ohpcd-control，只留最近 3 份）。
# to-go 之后 Python 版单元不能再被拉起：别的单元声明了 Wants=ohpcd-control.service，系统自动升级后重启那些单元时
# 会把它拉起来，而两个单元互斥，它一起来 Go 版就会被停掉。所以 to-go 给 Python 版
# 单元加一段启动条件（标记文件在就不启动），to-python 先删掉标记文件。单元文件与代码都不动。
# 输出里不出现连接串、密钥、令牌。
set -euo pipefail

MODE="${1:?用法：to-go | to-python}"
BIN=/opt/ohpcd-scheduler/bin/ohpcd-scheduler
PY_UNIT=ohpcd-control.service
GO_UNIT=ohpcd-control-go-main.service
SRC_ENV=/etc/ohpcd-control/control.env
GO_ENV=/etc/ohpcd-control/control-go-main.env
SERVICE_USER=ohpcdctl
PORT=8091
DB=ohpcd_control
BACKUP_DIR=/var/backups/ohpcd-control
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WANT_HEALTH='{"ok":true,"service":"ohpcd-control"}'
WANT_READY='{"ok":true,"db":true}'

[ -x "$BIN" ] || { echo "缺少 $BIN（先在本机跑 scripts/deploy_testbox_control_go.sh）" >&2; exit 1; }
[ -f "$here/$GO_UNIT" ] || { echo "缺少 $here/$GO_UNIT" >&2; exit 1; }
id "$SERVICE_USER" >/dev/null 2>&1 || { echo "缺少服务用户 $SERVICE_USER" >&2; exit 1; }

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

# 8091 上是谁在听：只取进程名（行形如 … users:(("ohpcd-scheduler",pid=…)；名字从 users:((" 之后开始，到引号前结束）
listener() {
  ss -ltnp 2>/dev/null | awk -v tail=":$PORT" 'index($4, tail) { if (match($0, /users:\(\("[^"]+"/)) print substr($0, RSTART+9, RLENGTH-10) }' | head -n 1
}

state() { systemctl is-active "$1" 2>/dev/null || true; }

# ── 让 Python 版不能再被拉起 ──────────────────────────────────────────────────
# 标记文件在：Python 版单元的启动条件不成立，谁来拉它都是跳过（单元保持未运行，不算失败）。
# 标记文件不在：这段条件不起作用，Python 版照常可以启动。
RETIRED_MARK=/etc/ohpcd-control/python-control-retired
PY_DROPIN="/etc/systemd/system/$PY_UNIT.d/10-go-main-takes-precedence.conf"
retire_python() {
  install -d -m 0755 "$(dirname "$PY_DROPIN")"
  cat > "$PY_DROPIN" <<EOF
[Unit]
# 测试机的 8091 由 Go 版正式单元（$GO_UNIT）负责。标记文件 $RETIRED_MARK 在的时候本单元不启动。
# 回退到 Python 版：bash testbox_switch_control_go.sh to-python（它会先删除标记文件）
ConditionPathExists=!$RETIRED_MARK
EOF
  chmod 0644 "$PY_DROPIN"
  install -m 0644 /dev/null "$RETIRED_MARK"
  systemctl daemon-reload
}
unretire_python() { rm -f "$RETIRED_MARK"; }

# 任务状态里的 waiting_children、waiting_answer、ready_to_resume 是 Go 版才有的三个值。Python 版
# 不认识它们，读到会出错。所以 to-python 之前先数一遍：还有任务处在这三个状态就拒绝切换，只打印各状态的数量与
# 收尾用的 SQL（把这三类任务按取消终结），不替管理员执行。
# 查询是只读的：以 postgres 的身份走本机 peer 认证，不用连接串，输出里只有状态名与数量。查不出来（查询出错）
# 同样拒绝——宁可多留一步人工确认，也不带着新状态切回去。
# 状态按文本比较：枚举里还没有这三个值的库，直接按枚举值比较会报错（那种库里也不会有这样的任务）。
NEW_STATES="'waiting_children','waiting_answer','ready_to_resume'"
new_state_tasks() {
  runuser -u postgres -- psql -d "$DB" -At -F ' ' -c \
    "SELECT status::text, count(*) FROM tasks WHERE status::text IN ($NEW_STATES) GROUP BY 1 ORDER BY 1"
}
# new_states_clear：还有没有任务处在这三个状态——只查、只报告（没有 → 返回 0；有、或查不出来 → 返回 1）。
# 停 Go 版之前与之后各查一次（下面的 refuse_new_states 与 to-python 一段）。
new_states_clear() {
  local out="" total=0 st n
  if ! out="$(new_state_tasks 2>&1)"; then
    echo "!! 查不出处在这三个新状态的任务：$out" >&2
    return 1
  fi
  while read -r st n; do
    [ -n "$st" ] || continue
    case "$n" in ''|*[!0-9]*) echo "!! 认不出查询结果的这一行：$st $n" >&2; return 1 ;; esac
    total=$((total + n))
    echo "处在 Python 版不认识的状态的任务：$st $n"
  done <<< "$out"
  [ "$total" -gt 0 ] || return 0
  cat >&2 <<EOF
!! 还有 $total 个任务处在 Python 版不认识的状态（waiting_children / waiting_answer / ready_to_resume），没有切换。
   先把它们按取消收尾，再跑一次 to-python。首选在 Go 版还在跑的时候用现有的取消接口取消这些任务的根任务
   （POST /v1/tasks/{task_id}/cancel，会记审计）。来不及的话在测试机上以 postgres 的身份执行下面这一段
   （不记审计；整段在一个事务里，最后一句之后三个状态的计数应为 0）：
     runuser -u postgres -- psql -d $DB -v ON_ERROR_STOP=1
     BEGIN;
     UPDATE questions SET state = 'cancelled', answered_by = 'system', answered_at = now()
      WHERE state = 'open' AND task_id IN (SELECT task_id FROM tasks WHERE status::text IN ($NEW_STATES));
     UPDATE delegations SET state = 'cancelled', ended_at = now()
      WHERE state = 'open' AND child_task_id IN (SELECT task_id FROM tasks WHERE status::text IN ($NEW_STATES));
     UPDATE todos SET state = 'cancelled', resolved_at = now(), resolved_by = 'system'
      WHERE state = 'open' AND task_id IN (SELECT task_id FROM tasks WHERE status::text IN ($NEW_STATES));
     UPDATE tasks SET status = 'dead_letter', error = 'cancelled: rollback to python control',
            cancel_reason = 'cancelled: rollback to python control', finished_at = now(), updated_at = now()
      WHERE status::text IN ($NEW_STATES);
     COMMIT;
EOF
  return 1
}

# refuse_new_states：停 Go 版之前的硬检查——没过就到这里为止，什么都不动。
refuse_new_states() {
  new_states_clear || { echo "!! 没有切换" >&2; exit 1; }
}

# 系统单元：systemd 键名区分大小写，写错的键会被静默忽略——装之前先验一遍（只看本服务自己的问题）
install_unit() {
  local problems=""
  if command -v systemd-analyze >/dev/null 2>&1; then
    problems="$(systemd-analyze verify "$here/$GO_UNIT" 2>&1 | grep -F "$GO_UNIT" | grep -i -E "unknown key|failed|error" || true)"
    if [ -n "$problems" ]; then
      echo "$problems" >&2
      echo "单元文件有问题（见上）" >&2
      exit 1
    fi
  fi
  install -m 0644 "$here/$GO_UNIT" "/etc/systemd/system/$GO_UNIT"
  systemctl daemon-reload
}

case "$MODE" in
to-go)
  [ "$(state "$PY_UNIT")" = active ] || { echo "Python 版控制面现在不是在运行（$(state "$PY_UNIT")），先确认现状再切" >&2; exit 1; }
  [ "$(state "$GO_UNIT")" = active ] && { echo "Go 版正式单元已经在跑，不用切" >&2; exit 1; }

  # ── 备份：管道由本壳层重定向到 root 专属目录，postgres 只往标准输出写 ──────────
  install -d -m 0700 "$BACKUP_DIR"
  dump="$BACKUP_DIR/control-before-go-$(date +%Y%m%d-%H%M%S).dump"
  runuser -u postgres -- pg_dump -Fc "$DB" > "$dump"
  ls -1t "$BACKUP_DIR"/control-before-go-*.dump 2>/dev/null | tail -n +4 | xargs -r rm -f
  echo "备份：$dump（$(stat -c %s "$dump") 字节）"

  # ── env：第一次接管时从 control.env 派生（库与产物目录原样，去掉测试库那一项，端口写 8091）；值不打印 ──
  if [ -s "$GO_ENV" ]; then
    # 已经有一份就沿用：接管以后管理员名单之类的改动都记在这一份里，重新派生会把它们丢掉
    echo "沿用已有的 $(basename "$GO_ENV")（不重新派生）"
  else
    umask 027
    tmp="$(mktemp /etc/ohpcd-control/.control-go-main.env.XXXXXX)"
    grep -v -E '^OHPCD_CONTROL_(TEST_DB_URL|PORT)=' "$SRC_ENV" > "$tmp" || true
    printf 'OHPCD_CONTROL_PORT=%s\n' "$PORT" >> "$tmp"
    chown root:"$SERVICE_USER" "$tmp" && chmod 640 "$tmp"
    mv -f "$tmp" "$GO_ENV"
    umask 022
    echo "已从 $(basename "$SRC_ENV") 派生 $(basename "$GO_ENV")"
  fi

  # ── 配置自检：以服务用户的身份、加载这份 env 走一遍启动校验（不监听端口，Python 版照常在跑）。
  # 在服务自己的工作目录里跑：进程会读当前目录的 .env，与服务单元看到的情形保持一致。────
  umask 077
  out="$(set -a; . "$GO_ENV"; set +a; cd "$(dirname "$BIN")/.." && exec runuser -u "$SERVICE_USER" -- "$BIN" control --check --port "$PORT")" \
    || { echo "配置自检失败（见上）；没有切换" >&2; exit 1; }
  umask 022
  echo "配置自检通过：$out"

  install_unit
  systemctl disable --now "$PY_UNIT"      # Python 版停掉；单元文件与代码保留，回退用
  retire_python
  systemctl enable --now "$GO_UNIT"
  if ! healthy; then
    echo "!! Go 版接管后健康检查没过，切回 Python 版" >&2
    systemctl disable --now "$GO_UNIT" || true
    unretire_python                   # 标记文件在的时候 Python 版起不来，先删
    systemctl enable --now "$PY_UNIT" || true
    healthy || true
    exit 1
  fi
  who="$(listener)"
  case "$who" in
    ohpcd-scheduler*) ;;
    *) echo "!! 8091 上在听的不是 Go 版：${who:-（没有人监听）}" >&2; exit 1 ;;
  esac
  echo "Go 版正式单元：$GO_UNIT $(state "$GO_UNIT")（开机自启：$(systemctl is-enabled "$GO_UNIT" 2>/dev/null || true)）"
  echo "Python 版：$PY_UNIT $(state "$PY_UNIT")（开机自启：$(systemctl is-enabled "$PY_UNIT" 2>/dev/null || true)；回退用 bash $0 to-python）"
  echo "8091 上在听：$who"
  ;;
to-python)
  [ "$(state "$GO_UNIT")" = inactive ] && [ "$(state "$PY_UNIT")" = active ] && { echo "Python 版已经在跑，不用切" >&2; exit 1; }
  refuse_new_states                   # 还有任务处在 Python 版不认识的状态时，到这里为止，什么都不动
  go_was_enabled="$(systemctl is-enabled "$GO_UNIT" 2>/dev/null || true)"
  systemctl disable --now "$GO_UNIT" 2>/dev/null || true
  # 停服务之后再查一遍：第一次检查到停下之间，Go 版还可能把任务转进新的状态。没过就把 Go 版
  # 照原样拉起来（原来开机自启就还是自启；Python 版的启动条件没动），以非 0 退出。
  if ! new_states_clear; then
    echo "!! 停服务之后的回退检查没过，没有切换；把 Go 版重新拉起来" >&2
    if [ "$go_was_enabled" = enabled ]; then systemctl enable "$GO_UNIT" >/dev/null 2>&1 || true; fi
    systemctl start "$GO_UNIT" || true
    healthy || echo "!! Go 版重新拉起后没有通过健康检查，需要人工处理" >&2
    exit 1
  fi
  unretire_python                     # 标记文件在的时候 Python 版起不来，先删
  systemctl enable --now "$PY_UNIT"
  if ! healthy; then
    echo "!! Python 版恢复后健康检查没过，切回 Go 版" >&2
    systemctl stop "$PY_UNIT" || true
    systemctl enable --now "$GO_UNIT" || true
    healthy || true
    exit 1
  fi
  who="$(listener)"
  case "$who" in
    *icorn*|*ython*) ;;
    *) echo "!! 8091 上在听的不是 Python 版：${who:-（没有人监听）}" >&2; exit 1 ;;
  esac
  echo "Python 版：$PY_UNIT $(state "$PY_UNIT")（开机自启：$(systemctl is-enabled "$PY_UNIT" 2>/dev/null || true)）"
  echo "Go 版正式单元：$GO_UNIT $(state "$GO_UNIT")（开机自启：$(systemctl is-enabled "$GO_UNIT" 2>/dev/null || true)）"
  echo "8091 上在听：$who"
  ;;
*)
  echo "用法：to-go | to-python" >&2
  exit 2
  ;;
esac
