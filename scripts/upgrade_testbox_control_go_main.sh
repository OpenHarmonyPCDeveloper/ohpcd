#!/usr/bin/env bash
# 升级测试机上 Go 版控制面的正式单元（ohpcd-control-go-main.service，监听 8091），可以带上回退演练。
# 本机是 Windows + Git Bash；测试机不需要 Go 工具链。
#
# 做什么：
#   1. scripts/build.sh linux-amd64（静态二进制；版本号固定 0.0.1，构建提交号与时间另行注入，换上去的是哪一份靠哈希核对）
#   2. 二进制与 deploy/testbox_upgrade_control_go_main.sh 传到测试机（连不上会重试）
#   3. 测试机上跑 upgrade：核对哈希 → 新二进制启动自检 → 现在的二进制留作 .prev → 备份运行库
#      → 停单元、原子替换、补迁移、起单元 → 核对探针正文、版本、迁移登记；
#      换二进制之后任何一步没过，测试机上的脚本自己把上一版换回去
#   4. 带 --drill 时接着做回退演练：rollback（换回上一版、重启、核对）→ 再 upgrade 一次（换回新构建）
#
# 回退：--rollback 只做「换回上一版」这一件事——不编译、不传新二进制，只把测试机那一侧的脚本传上去跑 rollback
# （把 .prev 换回去、重启、核对探针与版本；库不动）。换回去之后现在这份留作 .prev，再升级一次就换回它。
# 回退前查「有没有任务处在上一版不认识的状态」做两次：停服务之前一次，停掉之后再一次——第二次没过，测试机上的
# 脚本把服务重新拉起来并以非 0 退出（二进制不换、库不动），这里随之报「回退没有完成」。
#
# 用法：bash scripts/upgrade_testbox_control_go_main.sh               # 编译 + 升级
#      bash scripts/upgrade_testbox_control_go_main.sh --drill       # 编译 + 升级 + 回退演练
#      bash scripts/upgrade_testbox_control_go_main.sh --rollback    # 回退到上一版二进制
#      NOBUILD=1 bash scripts/upgrade_testbox_control_go_main.sh     # 不重新编译，用上次 dist/ 里的
# 环境变量：OHC_SSH_KEY（登录测试机用的私钥文件）OHC_TEST_HOST（测试机，用户@主机）——两个都要给；
#          EXPECT_MIGRATION（这次升级应当登记的迁移文件名，缺省 0033_baseline.sql，与代码里内核最新的迁移一致）。
#
# 输出里不出现连接串、密钥、令牌。
set -euo pipefail

DRILL=0
ROLLBACK=0
case "${1:-}" in
  "") ;;
  --drill) DRILL=1 ;;
  --rollback) ROLLBACK=1 ;;
  *) echo "用法：bash scripts/upgrade_testbox_control_go_main.sh [--drill | --rollback]" >&2; exit 2 ;;
esac

KEY="${OHC_SSH_KEY:?请用 OHC_SSH_KEY 指明登录测试机用的私钥文件}"
HOST="${OHC_TEST_HOST:?请用 OHC_TEST_HOST 指明测试机（用户@主机）}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o ServerAliveInterval=10 -o ServerAliveCountMax=6)
UP=/tmp/ohpcd-scheduler-upgrade
DEPLOY=/tmp/ohpcd-scheduler-upgrade-deploy
SCRIPT=testbox_upgrade_control_go_main.sh
EXPECT_MIGRATION="${EXPECT_MIGRATION:-0033_baseline.sql}"

remote() { ssh -n "${SSH_OPTS[@]}" "$HOST" "$1"; }
# 远端的升级与回退：传进去的参数都是本机生成的简单字符（路径、哈希、版本号、迁移文件名）
remote_upgrade() { remote "EXPECT_MIGRATION=$EXPECT_MIGRATION bash $DEPLOY/$SCRIPT upgrade $UP $SHA $VER"; }
remote_rollback() { remote "bash $DEPLOY/$SCRIPT rollback"; }
cleanup() { remote "rm -f $UP $DEPLOY/$SCRIPT; rmdir $DEPLOY 2>/dev/null || true" || true; }

if [ "$ROLLBACK" = 1 ]; then
  echo "== 回退：把上一版二进制换回去（$HOST；不编译、不传新二进制，库不动）"
  chmod 0755 "$ROOT/deploy/$SCRIPT"
  uploaded=0
  for i in 1 2 3; do
    if remote "rm -rf $DEPLOY && mkdir -p $DEPLOY" \
       && scp -q "${SSH_OPTS[@]}" "$ROOT/deploy/$SCRIPT" "$HOST:$DEPLOY/" ; then
      uploaded=1
      break
    fi
    [ "$i" = 3 ] && break
    echo "   没传上去，等 6 秒重试（第 $i 次）"
    sleep 6
  done
  [ "$uploaded" = 1 ] || { echo "测试机那一侧的脚本没有传上去（试了 3 次）" >&2; cleanup; exit 1; }
  remote_rollback || { echo "!! 回退没有完成（见上）" >&2; cleanup; exit 1; }
  cleanup
  exit 0
fi

# Go 从 PATH 里找，或设 GOROOT。
[ -z "${GOROOT:-}" ] || export PATH="$GOROOT/bin:$PATH"
export GOTOOLCHAIN=local
command -v go >/dev/null 2>&1 || { echo "PATH 里没有 go：设 GOROOT" >&2; exit 1; }

if [ "${NOBUILD:-0}" != 1 ]; then
  echo "== 1/4 编译"
  bash "$ROOT/scripts/build.sh" linux-amd64
fi
# 放二进制的目录：缺省是本仓库 scripts/build.sh 的产物目录；换用带 AI 的构建时（生产用的是那一份），
# 用 OHC_DIST 指到 ohpcd-ai 仓库里 scripts/build.sh 的产物目录（dist/<目标>）
DIST="${OHC_DIST:-$ROOT/dist/linux-amd64}"
SHA="$(cut -d' ' -f1 "$DIST/SHA256SUMS")"
VER="$(cat "$DIST/VERSION")"

echo "== 2/4 上传（$HOST）"
chmod 0755 "$ROOT/deploy/$SCRIPT"
uploaded=0
for i in 1 2 3 4; do
  if remote "rm -rf $DEPLOY && mkdir -p $DEPLOY" \
     && scp -q "${SSH_OPTS[@]}" "$DIST/ohpcd-scheduler" "$HOST:$UP" \
     && scp -q "${SSH_OPTS[@]}" "$ROOT/deploy/$SCRIPT" "$HOST:$DEPLOY/" ; then
    uploaded=1
    break
  fi
  [ "$i" = 4 ] && break
  echo "   上传没成功，等 6 秒重试（第 $i 次）"
  sleep 6
done
[ "$uploaded" = 1 ] || { echo "上传失败 4 次" >&2; exit 1; }

echo "== 3/4 测试机升级（版本 $VER）"
remote_upgrade || { echo "!! 升级没有完成（见上）" >&2; cleanup; exit 1; }

if [ "$DRILL" = 1 ]; then
  echo "== 4/4 回退演练：换回上一版，再换回这一版"
  remote_rollback || { echo "!! 回退演练的第一步没有完成（见上）" >&2; cleanup; exit 1; }
  remote_upgrade || { echo "!! 回退演练的第二步（换回新构建）没有完成（见上）" >&2; cleanup; exit 1; }
  echo "回退演练完成：两次切换都通过了核对"
else
  echo "== 4/4 跳过（没有带 --drill）"
fi
cleanup
