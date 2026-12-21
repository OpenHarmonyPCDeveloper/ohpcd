#!/usr/bin/env bash
# 测试机：把 Go 版控制面并行装到 8094。Python 版在 8091 照常跑；两边各用各的库（Go 用 ohpcd_control_go，
# 是 ohpcd_control 的一份副本）和各用各的产物目录，两个服务进程互不影响。
#
# 由本机的 scripts/deploy_testbox_control_go.sh 上传后调用；也可以在测试机上手工跑：
#   bash testbox_install_control_go.sh <上传的二进制> <期望的 SHA-256> <版本>
#   KEEP_DB=1 bash testbox_install_control_go.sh …   # 不重建库副本（只换二进制，留着上一次的状态）
#
# 密钥一个都不打印：control-go.env 从 Python 版的 control.env 派生（只换库、端口、产物目录三项，去掉测试库那一项），
# 输出里只出现变量名。库副本用 pg_dump | psql 管道直接灌进去，不落盘。
# 这是并行验证用的临时单元——不 enable（机器重启不会自己起来）；撤掉用 testbox_remove_control_go.sh。
set -euo pipefail

upload="${1:?上传的二进制}"
want_sha="${2:?期望的 SHA-256}"
want_ver="${3:?版本}"
SRC_ENV=/etc/ohpcd-control/control.env
GO_ENV=/etc/ohpcd-control/control-go.env
SERVICE_USER=ohpcdctl
BIN_DIR=/opt/ohpcd-scheduler/bin
BIN="$BIN_DIR/ohpcd-scheduler"
UNIT_NAME=ohpcd-control-go.service
UNIT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$UNIT_NAME"
UNIT_DST=/etc/systemd/system/$UNIT_NAME
PORT=8094
STATE_DIR=/var/lib/ohpcd-control
ARTIFACT_DIR="$STATE_DIR/artifacts-go"
SRC_DB=ohpcd_control
GO_DB=ohpcd_control_go
PSQL="runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -q"

[ -f "$upload" ] || { echo "缺少上传的二进制 $upload" >&2; exit 1; }
[ -f "$SRC_ENV" ] || { echo "缺少 $SRC_ENV（先装 Python 版控制面：ohpcd-control/deploy/）" >&2; exit 1; }
[ -f "$UNIT_SRC" ] || { echo "缺少 $UNIT_SRC" >&2; exit 1; }
id "$SERVICE_USER" >/dev/null 2>&1 || { echo "缺少服务用户 $SERVICE_USER（先装 Python 版控制面）" >&2; exit 1; }

python_state="$(systemctl is-active ohpcd-control.service 2>/dev/null || true)"

# ── 装卸脚本与单元留一份在机器上（撤掉时用）──────────────────
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ "$here" != /opt/ohpcd-scheduler/deploy ]; then
    install -d -m 0755 /opt/ohpcd-scheduler/deploy
    install -m 0755 "$here"/*.sh /opt/ohpcd-scheduler/deploy/
    install -m 0644 "$here/$UNIT_NAME" /opt/ohpcd-scheduler/deploy/
    UNIT_SRC=/opt/ohpcd-scheduler/deploy/$UNIT_NAME
fi

# ── 二进制：先写临时文件、核对哈希，再 mv 替换（正在跑的进程继续用旧 inode）────
install -d -m 0755 "$BIN_DIR"
install -m 0755 "$upload" "$BIN.new"
got="$(sha256sum "$BIN.new" | cut -d' ' -f1)"
if [ "$got" != "$want_sha" ]; then
  echo "!! 哈希不符，未替换：$got" >&2
  rm -f "$BIN.new"
  exit 1
fi
mv -f "$BIN.new" "$BIN"
got_ver="$("$BIN" version)"
printf '%s\n' "$got_ver" | grep -q -F "ohpcd-scheduler $want_ver " || { echo "!! 装好的二进制版本不对：$got_ver（要 $want_ver）" >&2; exit 1; }
echo "已装 $BIN  $got_ver  sha256=${got:0:16}…"

# ── 库副本：先停掉可能在跑的 Go 版（它连着副本库），再整个重建——每次装都是一份干净的副本。
# 源库上有活动连接（Python 版、验收器都连着），TEMPLATE 的办法用不了；用管道把导出直接灌进新库，
# 导出里带着 OWNER TO，灌完对象照旧归源库的角色。副本里有与源库相同的加密凭证与工位记录，访问规则也相同
# （只有库的角色和数据库超级用户能读）。──────────────────────────────────────────
systemctl stop "$UNIT_NAME" 2>/dev/null || true
if [ "${KEEP_DB:-0}" != 1 ]; then
    db_owner="$($PSQL -d postgres -Atc "select pg_get_userbyid(datdba) from pg_database where datname = '$SRC_DB'")"
    [ -n "$db_owner" ] || { echo "找不到源库 $SRC_DB" >&2; exit 1; }
    $PSQL -d postgres -c "DROP DATABASE IF EXISTS $GO_DB WITH (FORCE)"
    $PSQL -d postgres -c "CREATE DATABASE $GO_DB OWNER $db_owner"
    runuser -u postgres -- pg_dump "$SRC_DB" | $PSQL -d "$GO_DB"
    tasks="$($PSQL -d "$GO_DB" -Atc 'select count(*) from tasks')"
    echo "库副本：$GO_DB ← $SRC_DB（$tasks 条任务；属主 $db_owner）"
else
    echo "库副本：$GO_DB 保留（KEEP_DB=1）"
fi

# ── env：从 control.env 派生，只换库、端口、产物目录三项，去掉测试库那一项（其余键原样；
# control.env 以后变了重跑本脚本即可）。连接串只换末尾的库名，别的一个字符不动，也不打印。────
umask 027
tmp="$(mktemp /etc/ohpcd-control/.control-go.env.XXXXXX)"
grep -v -E '^OHPCD_CONTROL_(DB_URL|TEST_DB_URL|PORT|ARTIFACT_DIR)=' "$SRC_ENV" > "$tmp" || true
src_db="$(set -a; . "$SRC_ENV"; set +a; printf '%s' "$OHPCD_CONTROL_DB_URL")"
base="${src_db%%\?*}"
query=""
[ "$base" = "$src_db" ] || query="?${src_db#*\?}"
case "$base" in
    */$SRC_DB) go_db="${base%"$SRC_DB"}$GO_DB$query" ;;
    *) rm -f "$tmp"; echo "control.env 里 db_url 的库名不是 $SRC_DB，不替它猜：手工准备 $GO_ENV 后重跑" >&2; exit 1 ;;
esac
printf 'OHPCD_CONTROL_DB_URL=%s\nOHPCD_CONTROL_PORT=%s\nOHPCD_CONTROL_ARTIFACT_DIR=%s\n' "$go_db" "$PORT" "$ARTIFACT_DIR" >> "$tmp"
chown root:"$SERVICE_USER" "$tmp" && chmod 640 "$tmp"
mv -f "$tmp" "$GO_ENV"
umask 022

# ── 配置自检：以服务用户的身份、加载这份 env 跑一遍启动校验——配置、连库、接线一次走完（值不回显）。
# 在服务自己的工作目录里跑：进程会读当前目录的 .env，与服务单元看到的情形保持一致。────
umask 077
out="$(set -a; . "$GO_ENV"; set +a; cd "$BIN_DIR/.." && exec runuser -u "$SERVICE_USER" -- "$BIN" control --check --port "$PORT")" \
    || { echo "配置自检失败（见上）" >&2; exit 1; }
umask 022
echo "配置自检通过：$out"

# ── 系统单元：systemd 键名区分大小写，写错的键会被静默忽略——装之前先验一遍。
# verify 会顺着 Wants= 把依赖单元一起加载，别的单元的告警不归这里管——只看本服务自己的。
if command -v systemd-analyze >/dev/null 2>&1; then
    PROBLEMS="$(systemd-analyze verify "$UNIT_SRC" 2>&1 \
        | grep -F "$UNIT_NAME" | grep -i -E "unknown key|failed|error" || true)"
    if [ -n "$PROBLEMS" ]; then
        echo "$PROBLEMS" >&2
        echo "单元文件有问题（见上）" >&2
        exit 1
    fi
fi
install -m 644 "$UNIT_SRC" "$UNIT_DST"
systemctl daemon-reload

# ── 起服务 + 内容级健康检查（不看退出码，看正文）：存活探针与就绪探针各核一次 ──────────
systemctl restart "$UNIT_NAME"
body=""
for _ in $(seq 1 30); do
    body="$(curl -fsS --max-time 2 "http://127.0.0.1:$PORT/healthz" 2>/dev/null || true)"
    [ -n "$body" ] && break
    sleep 0.5
done
want_body='{"ok":true,"service":"ohpcd-control"}'
if [ "$body" != "$want_body" ]; then
    echo "!! /healthz 正文不对：${body:-（15 秒内没答）}（要 $want_body）" >&2
    systemctl --no-pager --lines=20 status "$UNIT_NAME" >&2 || true
    exit 1
fi
ready="$(curl -fsS --max-time 5 "http://127.0.0.1:$PORT/readyz" 2>/dev/null || true)"
if [ "$ready" != '{"ok":true,"db":true}' ]; then
    echo "!! /readyz 正文不对：${ready:-（没答）}（要 {\"ok\":true,\"db\":true}）" >&2
    systemctl --no-pager --lines=20 status "$UNIT_NAME" >&2 || true
    exit 1
fi
now_python="$(systemctl is-active ohpcd-control.service 2>/dev/null || true)"
[ "$now_python" = "$python_state" ] || { echo "!! Python 版控制面的状态变了：$python_state → $now_python" >&2; exit 1; }

echo "单元：$UNIT_NAME $(systemctl is-active "$UNIT_NAME")（未 enable：$(systemctl is-enabled "$UNIT_NAME" 2>/dev/null || true)）"
echo "Python 版：ohpcd-control.service $now_python（没动）"
echo "healthz：$body"
echo "readyz：$ready"
echo "control-go.env 变量（仅名字）：$(grep -o -E '^[A-Za-z_]+=' "$GO_ENV" | tr -d '=' | tr '\n' ' ')"
