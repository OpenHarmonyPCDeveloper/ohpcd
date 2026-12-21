#!/usr/bin/env bash
# 本机 Go 门禁：各仓库做一遍 gofmt → build → vet → test。在本仓库里运行；按同级的兄弟目录找内核（ohpcd-kernel）与持续集成
# 功能包（ohpcd-ci），同级的 ohpcd-ai 目录在时连 AI 功能包一起做。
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
