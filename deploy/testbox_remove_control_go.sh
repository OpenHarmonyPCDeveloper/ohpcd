#!/usr/bin/env bash
# 测试机：撤掉并行验证用的 Go 版控制面（8094）。只删本脚本装的东西，Python 版（8091）不碰：
#   单元 ohpcd-control-go.service、/etc/ohpcd-control/control-go.env、库副本 ohpcd_control_go、
#   产物目录 /var/lib/ohpcd-control/artifacts-go；二进制目录只在接入层 Go 版（8093）也没装的时候才删（两边共用）
# 用法：bash testbox_remove_control_go.sh            # 全删
#      KEEP_DB=1 bash testbox_remove_control_go.sh   # 留着库副本与产物目录（还要对账时用）
set -euo pipefail

UNIT_NAME=ohpcd-control-go.service
GO_ENV=/etc/ohpcd-control/control-go.env
BIN_DIR=/opt/ohpcd-scheduler
GO_DB=ohpcd_control_go
ARTIFACT_DIR=/var/lib/ohpcd-control/artifacts-go
PSQL="runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -q"

systemctl disable --now "$UNIT_NAME" 2>/dev/null || true
rm -f "/etc/systemd/system/$UNIT_NAME"
systemctl daemon-reload
rm -f "$GO_ENV"
if [ ! -f /etc/systemd/system/ohpcd-webhook-engine-go.service ]; then
    rm -rf "$BIN_DIR"
fi
if [ "${KEEP_DB:-0}" != 1 ]; then
    $PSQL -d postgres -c "DROP DATABASE IF EXISTS $GO_DB WITH (FORCE)"
    rm -rf "$ARTIFACT_DIR"
fi
echo "已撤：$UNIT_NAME、$GO_ENV$([ "${KEEP_DB:-0}" = 1 ] || printf '、库副本 %s、%s' "$GO_DB" "$ARTIFACT_DIR")"
echo "Python 版：ohpcd-control.service $(systemctl is-active ohpcd-control.service 2>/dev/null || true)（没动）"
echo "接入层 Go 版：ohpcd-webhook-engine-go.service $(systemctl is-active ohpcd-webhook-engine-go.service 2>/dev/null || true)（没动）"
