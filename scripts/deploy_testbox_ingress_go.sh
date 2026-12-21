#!/usr/bin/env bash
# 把本机交叉编译的 Go 版接入层并行装到测试机 8093。本机是 Windows + Git Bash；测试机不需要 Go 工具链。
#
# 做什么：
#   1. scripts/build.sh linux-amd64（静态二进制，版本号带本机短 commit）
#   2. 二进制 + deploy/ 传到测试机；远端跑 deploy/testbox_install_engine_go.sh：
#      哈希核对后原子替换到 /opt/ohpcd-scheduler/bin/ohpcd-scheduler，从 engine.env 派生 engine-go.env（值不打印），
#      以服务用户跑一遍 ingress --check，装临时单元 ohpcd-webhook-engine-go.service（不 enable），起服务并核对 /healthz 正文
#   3. Python 版（8092）不动：装前装后各看一眼它的状态，变了就报错
#
# 用法：bash scripts/deploy_testbox_ingress_go.sh            # 编译 + 装
#      NOBUILD=1 bash scripts/deploy_testbox_ingress_go.sh   # 不重新编译，装上次 dist/ 里的
# 冒烟（装完在测试机上跑，用的是上面装上去的二进制）：
#   /opt/ohpcd-scheduler/bin/ohpcd-scheduler smoke ingress \
#       --url http://127.0.0.1:8093 --env /etc/ohpcd-webhook/engine-go.env
# 环境变量：OHC_SSH_KEY（登录测试机用的私钥文件）OHC_TEST_HOST（测试机，用户@主机）——两个都要给；Go 从 PATH 找，或设 GOROOT。
#
# 远端脚本用 scp 传文件执行，不用 `ssh bash -s` 喂 stdin（runuser 会把 stdin 上的脚本吃掉）。
set -euo pipefail

KEY="${OHC_SSH_KEY:?请用 OHC_SSH_KEY 指明登录测试机用的私钥文件}"
HOST="${OHC_TEST_HOST:?请用 OHC_TEST_HOST 指明测试机（用户@主机）}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o ServerAliveInterval=10 -o ServerAliveCountMax=6)

# Go 从 PATH 里找，或设 GOROOT。
[ -z "${GOROOT:-}" ] || export PATH="$GOROOT/bin:$PATH"
export GOTOOLCHAIN=local
command -v go >/dev/null 2>&1 || { echo "PATH 里没有 go：设 GOROOT" >&2; exit 1; }

if [ "${NOBUILD:-0}" != 1 ]; then
    echo "== 1/3 编译"
    bash "$ROOT/scripts/build.sh" linux-amd64
fi
# 放二进制的目录：缺省是本仓库 scripts/build.sh 的产物目录；换用带 AI 的构建时（生产用的是那一份），
# 用 OHC_DIST 指到 ohpcd-ai 仓库里 scripts/build.sh 的产物目录（dist/<目标>）
DIST="${OHC_DIST:-$ROOT/dist/linux-amd64}"
SHA="$(cut -d' ' -f1 "$DIST/SHA256SUMS")"
VER="$(cat "$DIST/VERSION")"

echo "== 2/3 上传（$HOST）"
UP=/tmp/ohpcd-scheduler-upload
DEPLOY=/tmp/ohpcd-scheduler-deploy
chmod 0755 "$ROOT"/deploy/*.sh
for i in 1 2 3 4; do
    if ssh -n "${SSH_OPTS[@]}" "$HOST" "rm -rf $DEPLOY && mkdir -p $DEPLOY" \
       && scp -q "${SSH_OPTS[@]}" "$DIST/ohpcd-scheduler" "$HOST:$UP" \
       && scp -q "${SSH_OPTS[@]}" "$ROOT/deploy/ohpcd-webhook-engine-go.service" "$ROOT/deploy/testbox_install_engine_go.sh" \
              "$ROOT/deploy/testbox_remove_engine_go.sh" "$HOST:$DEPLOY/" ; then
        break
    fi
    [ "$i" = 4 ] && { echo "上传失败 4 次" >&2; exit 1; }
    sleep 6
done

echo "== 3/3 测试机安装"
ssh -n "${SSH_OPTS[@]}" "$HOST" "bash $DEPLOY/testbox_install_engine_go.sh $UP $SHA $VER; rc=\$?; rm -f $UP; exit \$rc"
