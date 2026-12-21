#!/usr/bin/env bash
# 交叉测试：把四个仓库的测试编译成 linux/amd64，拷到一台 Linux 机器上跑一遍。本机是 Windows，文件权限、真 socket 这些行为
# 只在 Linux 上成立——这一步才是真门禁；本机的 gate_local.sh 只管能不能过。
#
# 用法（Git Bash）：bash scripts/cross_test.sh [linux-amd64|linux-arm64]
# 环境变量：
#   OHC_SSH_KEY           登录那台机器用的私钥文件（要给）
#   OHC_TEST_HOST         那台机器，形如 用户@主机（要给）
#   OHC_XTEST_ENV_FILE    （可选）那台机器上的 env 文件：库测试用的连接串从它里面取（取法见 xtest_remote.sh 的说明）
#   Go 从 PATH 找，或设 GOROOT。
#
# 要跑的包是四个仓库里所有带测试的包，用 go list 自动列出，不手工维护清单；同级的 ohpcd-ai 仓库在就一起跑。
# 四个仓库的源码树（不带 .git）原样带上：测试按包目录的相对位置读迁移文件、金样与夹具。测试二进制放在各自的包目录下。
# 整个暂存目录拷到那台机器的 /tmp/ohpcd-scheduler-xtest/ 下，跑完整个目录删掉。
# 结果看每个包那一行的 rc / 失败 / 跳过，别只看脚本的退出码。
# 各仓库在本机用各自的工作区文件（scripts/go_work.sh 生成）连起来，编译时读的就是它们。
set -euo pipefail

release="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
parent="$(cd "$release/.." && pwd)"
KEY="${OHC_SSH_KEY:?请用 OHC_SSH_KEY 指明登录那台机器用的私钥文件}"
HOST="${OHC_TEST_HOST:?请用 OHC_TEST_HOST 指明那台机器（用户@主机）}"
GO="${GO:-go}"
command -v "$GO" >/dev/null 2>&1 || { echo "PATH 里没有 go：设 GOROOT" >&2; exit 1; }
[ -z "${GOROOT:-}" ] || export PATH="$GOROOT/bin:$PATH"
export GOTOOLCHAIN=local
SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o ServerAliveInterval=10 -o ServerAliveCountMax=6)

target="${1:-linux-amd64}"
case "$target" in linux-amd64) arch=amd64 ;; linux-arm64) arch=arm64 ;; *) echo "未知目标：$target" >&2; exit 2 ;; esac

# 要跑的仓库：内核、持续集成功能包、发行入口，加上 AI 功能包（同级的 ohpcd-ai 目录在时）
repos=(ohpcd-kernel ohpcd-ci)
[ -d "$parent/ohpcd-ai" ] && repos+=(ohpcd-ai)
repos+=(ohpcd)
for repo in "${repos[@]}"; do
    [ -f "$parent/$repo/go.mod" ] || { echo "同级的目录里没有 $repo 仓库：四个仓库要放在同一个上级目录下" >&2; exit 1; }
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# 给 go（Windows 程序）的路径要写成 C:/…；给 coreutils / scp / tar 的保持 POSIX 形式
if command -v cygpath >/dev/null 2>&1; then workm="$(cygpath -m "$work")"; else workm="$work"; fi
stage="$work/xtest"

echo "==> 暂存四个仓库的源码树"
mkdir -p "$stage"
tar -cf - --exclude=.git --exclude=go.work --exclude=go.work.sum --exclude=bin --exclude=dist \
    --exclude=__pycache__ --exclude='*.exe' --exclude='*.test' -C "$parent" "${repos[@]}" | tar -xf - -C "$stage"

# 一个仓库里所有带测试的包：「仓库/包目录:测试二进制名」一行一个。根包的目录记成「仓库/.」，二进制以仓库的名字命名。
# 模块名从 go.mod 里读：工作区模式下 go list -m 列出的是工作区里的全部模块，不只是当前这一个。
list_packages() {
    local repo="$1" mod rel name
    mod="$(awk '$1 == "module" {print $2}' go.mod)"
    go list -f '{{if or .TestGoFiles .XTestGoFiles}}{{.ImportPath}}{{end}}' ./... | while read -r ip; do
        [ -n "$ip" ] || continue
        rel="${ip#"$mod"}"
        if [ -z "$rel" ]; then rel="."; name="$repo"; else rel="${rel#/}"; name="$(basename "$rel")"; fi
        echo "$repo/$rel:$name.test"
    done
}

packages=()
for repo in "${repos[@]}"; do
    echo "==> $repo：静态检查（$target）与测试二进制"
    (
        cd "$parent/$repo"
        # 工作区模式下 -mod 只能是 readonly（缺省）：不沿用环境里的 GOFLAGS
        export CGO_ENABLED=0 GOFLAGS=
        GOOS=linux GOARCH=$arch $GO vet ./...
        while read -r item; do
            rel="${item#"$repo/"}"; rel="${rel%%:*}"
            mkdir -p "$stage/$repo/$rel"
            # 去掉调试信息与符号表：上传包小一半以上，测试的输出与失败时的堆栈不受影响
            GOOS=linux GOARCH=$arch $GO test -c -ldflags '-s -w' -o "$stage/$repo/$rel/${item##*:}" "./$rel"
            echo "$item"
        done < <(list_packages "$repo")
    ) | while read -r item; do printf '%s\n' "$item" >> "$work/packages.txt"; echo "    $item"; done
done
[ -s "$work/packages.txt" ] || { echo "没有列出任何带测试的包" >&2; exit 1; }
cp "$release/scripts/xtest_remote.sh" "$work/xtest_remote.sh"

# 连库的测试要 OHPCD_CONTROL_TEST_DB_URL：远端脚本只从 OHC_XTEST_ENV_FILE 指的文件里取这一个键，其余的值不进测试进程。
# 目标库必须是可丢弃的 *_test 库——每个测试开头清空相关表；库名不对测试自己会拒绝。
ENV_FILE="${OHC_XTEST_ENV_FILE:-}"

REMOTE=/tmp/ohpcd-scheduler-xtest
tar -czf "$work/xtest.tgz" -C "$work" xtest xtest_remote.sh packages.txt
echo "==> 上传并在那台机器上跑（$HOST:$REMOTE）"
ssh -n "${SSH_OPTS[@]}" "$HOST" "rm -rf $REMOTE && mkdir -p $REMOTE"
# 这条链路整包上传偶发被重置：切成 16 MB 一块逐块传，哪一块断了只重传那一块；远端拼回去以后先核对总大小，再解包
size=$(wc -c < "$work/xtest.tgz")
split -b 16m -d -a 2 "$work/xtest.tgz" "$work/xtest.part."
for part in "$work"/xtest.part.*; do
    uploaded=""
    for attempt in 1 2 3 4 5; do
        if scp -q "${SSH_OPTS[@]}" "$part" "$HOST:$REMOTE/$(basename "$part")"; then
            uploaded=1
            break
        fi
        echo "==> $(basename "$part") 第 $attempt 次上传没传完，重传这一块"
        sleep 2
    done
    if [ -z "$uploaded" ]; then
        echo "上传失败：$(basename "$part")" >&2
        exit 1
    fi
done
ssh -n "${SSH_OPTS[@]}" "$HOST" "cat $REMOTE/xtest.part.* > $REMOTE/xtest.tgz && rm -f $REMOTE/xtest.part.* \
    && [ \"\$(wc -c < $REMOTE/xtest.tgz)\" = $size ] \
    && tar -xzf $REMOTE/xtest.tgz -C $REMOTE && bash $REMOTE/xtest_remote.sh $REMOTE/xtest $ENV_FILE; rc=\$?; rm -rf $REMOTE; exit \$rc"
