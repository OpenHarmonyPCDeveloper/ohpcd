#!/usr/bin/env bash
# 本机 Go 门禁：各仓库做一遍 gofmt → build → vet → test。在本仓库里运行；按同级的兄弟目录找内核（ohpcd-kernel）与持续集成
# 功能包（ohpcd-ci），同级的 ohpcd-ai 目录在时连 AI 功能包一起做。
# 做这些之前先核对四个仓库里的提交前扫描脚本（scripts/scan_before_commit.py）逐字相同：本仓库里的是正本。
#
# 用法（Git Bash）：bash scripts/gate_local.sh [-v] [包...]
#   包：各个仓库里都要跑的包，写法同 go test（如 ./control/lease/...）；不给就各个仓库跑全部。
#   Go 从 PATH 找，或设 GOROOT。
#
# 本机开发用工作区文件把各仓库连起来（scripts/go_work.sh 生成）；没有它时功能包仓库与本仓库取不到内核。
# 交叉测试（linux/amd64）才是真门禁，见 scripts/cross_test.sh；这个只管本机能不能过。
# 一个仓库没过不停下，接着做下一个；最后有没过的就以非 0 退出。
set -uo pipefail

release="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
parent="$(cd "$release/.." && pwd)"
[ -z "${GOROOT:-}" ] || export PATH="$GOROOT/bin:$PATH"
command -v go >/dev/null 2>&1 || { echo "PATH 里没有 go：设 GOROOT" >&2; exit 1; }
# 工作区模式下 -mod 只能是 readonly（缺省）：不沿用环境里的 GOFLAGS
export GOTOOLCHAIN=local GOFLAGS=

mode="${1:-}"
pkgs=()
if [ "$mode" = "-v" ]; then pkgs=("${@:2}"); else if [ -n "$mode" ]; then pkgs=("$@"); fi; fi

rc=0
# 提交前扫描脚本：本仓库里的是正本，同级的其他仓库各有一份副本，必须逐字相同；缺了或不相同都算没过，
# 处理办法是用正本覆盖副本。同级的目录不在时跳过，和下面的循环一样。
for repo in ohpcd-kernel ohpcd-ci ohpcd-ai; do
    copy="$parent/$repo/scripts/scan_before_commit.py"
    [ -d "$parent/$repo" ] || continue
    if [ ! -f "$copy" ]; then
        echo "$repo：没有 scripts/scan_before_commit.py（扫描脚本的副本）" >&2
        rc=1
    elif ! cmp -s "$release/scripts/scan_before_commit.py" "$copy"; then
        echo "$repo：scripts/scan_before_commit.py 与发行入口仓库里的正本不相同，用正本覆盖它" >&2
        rc=1
    fi
done
for repo in ohpcd-kernel ohpcd-ci ohpcd-ai ohpcd; do
    dir="$parent/$repo"
    if [ ! -d "$dir" ]; then
        if [ "$repo" = ohpcd-ai ]; then echo "======== ohpcd-ai：同级的目录不在，跳过"; continue; fi
        echo "同级的目录里没有 $repo" >&2
        rc=1
        continue
    fi
    echo "======== $repo"
    (
        cd "$dir"
        echo "== gofmt"
        unformatted="$(gofmt -l .)"
        if [ -n "$unformatted" ]; then
            echo "$unformatted"
            gofmt -w .
            echo "（已就地格式化，重跑一遍确认）"
        fi
        echo "== go build"
        go build ./...
        echo "== go vet"
        go vet ./...
        echo "== go test"
        if [ "$mode" = "-v" ]; then
            go test -count=1 -v "${pkgs[@]:-./...}"
        else
            go test -count=1 "${pkgs[@]:-./...}"
        fi
    ) || { echo "======== $repo：没有通过" >&2; rc=1; }
done
exit $rc
