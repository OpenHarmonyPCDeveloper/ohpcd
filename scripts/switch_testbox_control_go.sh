#!/usr/bin/env bash
# 本机：让测试机的控制面在「Go 版正式单元」与「Python 版」之间切换（只传单元文件与切换脚本，不动二进制与库）。
#
#   bash scripts/switch_testbox_control_go.sh to-go        Go 版接管 8091；Python 版停掉并取消开机自启，单元与代码留着
#   bash scripts/switch_testbox_control_go.sh to-python    回退：Go 版正式单元停掉，Python 版恢复
#
# to-python 之前要收尾：库里有任务处在 Go 版的三个状态（waiting_children、waiting_answer、
# ready_to_resume）时，远端脚本拒绝切换，并打印各状态的数量与收尾用的 SQL（不自动执行）；收尾之后重跑即可。
# 这个检查在停掉 Go 版之后还会再做一次：第二次没过，远端脚本把 Go 版重新拉起来并以非 0 退出（没有切换）。
# 用上一版二进制（.prev）回退时，deploy/testbox_upgrade_control_go_main.sh 的 rollback 会先做同样的检查，有就拒绝回退。
# to-go 的前提：Go 版已经按 scripts/deploy_testbox_control_go.sh 装好，并且并行验证（tools/compare_control_testbox.py）通过。
# 环境变量：OHC_SSH_KEY（登录测试机用的私钥文件）OHC_TEST_HOST（测试机，用户@主机）——两个都要给
#
# 远端脚本用 scp 传文件执行，不用 `ssh bash -s` 喂 stdin（runuser 会把 stdin 上的脚本吃掉）。
set -euo pipefail

MODE="${1:?用法：to-go | to-python}"
KEY="${OHC_SSH_KEY:?请用 OHC_SSH_KEY 指明登录测试机用的私钥文件}"
HOST="${OHC_TEST_HOST:?请用 OHC_TEST_HOST 指明测试机（用户@主机）}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o BatchMode=yes -o ServerAliveInterval=10 -o ServerAliveCountMax=6)
DEPLOY=/tmp/ohpcd-scheduler-switch

chmod 0755 "$ROOT/deploy/testbox_switch_control_go.sh"
for i in 1 2 3 4; do
    if ssh -n "${SSH_OPTS[@]}" "$HOST" "rm -rf $DEPLOY && mkdir -p $DEPLOY" \
       && scp -q "${SSH_OPTS[@]}" "$ROOT/deploy/ohpcd-control-go-main.service" "$ROOT/deploy/testbox_switch_control_go.sh" "$HOST:$DEPLOY/" ; then
        break
    fi
    [ "$i" = 4 ] && { echo "上传失败 4 次" >&2; exit 1; }
    sleep 6
done

ssh -n "${SSH_OPTS[@]}" "$HOST" "bash $DEPLOY/testbox_switch_control_go.sh $MODE; rc=\$?; rm -rf $DEPLOY; exit \$rc"
