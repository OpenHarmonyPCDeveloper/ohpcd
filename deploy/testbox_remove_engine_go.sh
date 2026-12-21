#!/usr/bin/env bash
# 测试机：撤掉并行验证用的 Go 版接入层（8093）。只删本脚本装的东西，Python 版（8092）不碰：
#   单元 ohpcd-webhook-engine-go.service、/etc/ohpcd-webhook/engine-go.env、/opt/ohpcd-scheduler、
#   小库 /var/lib/ohpcd-webhook/engine-go.db（连同 -wal / -shm）
# 用法：bash testbox_remove_engine_go.sh            # 全删
#      KEEP_DB=1 bash testbox_remove_engine_go.sh   # 留着小库（要对账时用）
set -euo pipefail

UNIT_NAME=ohpcd-webhook-engine-go.service
GO_ENV=/etc/ohpcd-webhook/engine-go.env
BIN_DIR=/opt/ohpcd-scheduler
STATE_DIR=/var/lib/ohpcd-webhook

systemctl disable --now "$UNIT_NAME" 2>/dev/null || true
rm -f "/etc/systemd/system/$UNIT_NAME"
systemctl daemon-reload
rm -f "$GO_ENV"
# 二进制目录与控制面 Go 版（8094）共用：那边还装着就留着
if [ ! -f /etc/systemd/system/ohpcd-control-go.service ]; then
    rm -rf "$BIN_DIR"
fi
if [ "${KEEP_DB:-0}" != 1 ]; then
    rm -f "$STATE_DIR"/engine-go.db "$STATE_DIR"/engine-go.db-wal "$STATE_DIR"/engine-go.db-shm
fi
echo "已撤：$UNIT_NAME、$GO_ENV、$BIN_DIR$([ "${KEEP_DB:-0}" = 1 ] && printf '（小库保留）')"
echo "Python 版：ohpcd-webhook-engine.service $(systemctl is-active ohpcd-webhook-engine.service 2>/dev/null || true)（没动）"
echo "控制面 Go 版：ohpcd-control-go.service $(systemctl is-active ohpcd-control-go.service 2>/dev/null || true)（没动）"
