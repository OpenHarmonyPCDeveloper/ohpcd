#!/usr/bin/env bash
# 测试机：把 Go 版接入层并行装到 8093。Python 版在 8092 照常跑，两边共用控制面与本地仓库目录，各用各的小库。
#
# 由本机的 scripts/deploy_testbox_ingress_go.sh 上传后调用；也可以在测试机上手工跑：
#   bash testbox_install_engine_go.sh <上传的二进制> <期望的 SHA-256> <版本>
#
# 密钥一个都不打印：engine-go.env 从 Python 版的 engine.env 派生（只换端口与小库两行），输出里只出现变量名。
# 这是并行验证用的临时单元——不 enable（机器重启不会自己起来）；撤掉用 testbox_remove_engine_go.sh。
set -euo pipefail

upload="${1:?上传的二进制}"
want_sha="${2:?期望的 SHA-256}"
want_ver="${3:?版本}"
SRC_ENV=/etc/ohpcd-webhook/engine.env
GO_ENV=/etc/ohpcd-webhook/engine-go.env
SERVICE_USER=ohpcdwh
STATE_DIR=/var/lib/ohpcd-webhook
BIN_DIR=/opt/ohpcd-scheduler/bin
BIN="$BIN_DIR/ohpcd-scheduler"
UNIT_NAME=ohpcd-webhook-engine-go.service
UNIT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$UNIT_NAME"
UNIT_DST=/etc/systemd/system/$UNIT_NAME
PORT=8093

[ -f "$upload" ] || { echo "缺少上传的二进制 $upload" >&2; exit 1; }
[ -f "$SRC_ENV" ] || { echo "缺少 $SRC_ENV（先装 Python 版接入层：ohpcd-webhook-engine/deploy/testbox_configure.sh）" >&2; exit 1; }
[ -f "$UNIT_SRC" ] || { echo "缺少 $UNIT_SRC" >&2; exit 1; }
id "$SERVICE_USER" >/dev/null 2>&1 || { echo "缺少服务用户 $SERVICE_USER（先装 Python 版接入层）" >&2; exit 1; }

python_state="$(systemctl is-active ohpcd-webhook-engine.service 2>/dev/null || true)"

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

# ── env：从 engine.env 派生，只换端口与小库两行（其余键原样；engine.env 以后变了重跑本脚本即可）──
umask 027
tmp="$(mktemp /etc/ohpcd-webhook/.engine-go.env.XXXXXX)"
grep -v -E '^OHPCD_WEBHOOK_(PORT|DB_PATH)=' "$SRC_ENV" > "$tmp" || true
printf 'OHPCD_WEBHOOK_PORT=%s\nOHPCD_WEBHOOK_DB_PATH=%s\n' "$PORT" "$STATE_DIR/engine-go.db" >> "$tmp"
chown root:"$SERVICE_USER" "$tmp" && chmod 640 "$tmp"
mv -f "$tmp" "$GO_ENV"
umask 022

# ── 配置自检：以服务用户的身份、加载这份 env 跑一遍启动校验（校验规则与启动时同一条；值不回显）。
# 小库文件在这一步就建出来了，权限按单元里的 UMask=0077 来（umask 跟着子 shell 走）。────
umask 077
out="$(set -a; . "$GO_ENV"; set +a; exec runuser -u "$SERVICE_USER" -- "$BIN" ingress --check)" \
    || { echo "配置自检失败（见上）" >&2; exit 1; }
umask 022
echo "配置自检通过：$out"
forge="$(set -a; . "$GO_ENV"; set +a; printf '%s' "${OHPCD_WEBHOOK_FORGE_MODE:-atomgit}")"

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

# ── 起服务 + 内容级健康检查（不看退出码，看正文）──────────────────
systemctl restart "$UNIT_NAME"
body=""
for _ in $(seq 1 30); do
    body="$(curl -fsS --max-time 2 "http://127.0.0.1:$PORT/healthz" 2>/dev/null || true)"
    [ -n "$body" ] && break
    sleep 0.5
done
want_body="{\"ok\":true,\"forge\":\"$forge\",\"pending_deliveries\":0}"
if [ "$body" != "$want_body" ]; then
    echo "!! /healthz 正文不对：${body:-（15 秒内没答）}（要 $want_body）" >&2
    systemctl --no-pager --lines=20 status "$UNIT_NAME" >&2 || true
    exit 1
fi
now_python="$(systemctl is-active ohpcd-webhook-engine.service 2>/dev/null || true)"
[ "$now_python" = "$python_state" ] || { echo "!! Python 版接入层的状态变了：$python_state → $now_python" >&2; exit 1; }

echo "单元：$UNIT_NAME $(systemctl is-active "$UNIT_NAME")（未 enable：$(systemctl is-enabled "$UNIT_NAME" 2>/dev/null || true)）"
echo "Python 版：ohpcd-webhook-engine.service $now_python（没动）"
echo "healthz：$body"
echo "engine-go.env 变量（仅名字）：$(grep -o -E '^[A-Za-z_]+=' "$GO_ENV" | tr -d '=' | tr '\n' ' ')"
