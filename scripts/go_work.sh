#!/usr/bin/env bash
# 生成本机开发用的工作区文件（go.work）。
#
# 发行入口仓库与功能包仓库要引用同级的兄弟仓库。本仓库、ohpcd-ci、ohpcd-ai 三个仓库的 go.mod 现在对兄弟仓库
# 写的版本都是 v0.1.0。工作区文件的用处是本机开发时使用同级的兄弟目录，可以用到本地还没有打标签的改动；
# 正式构建与发布不用工作区文件（scripts/build.sh 设了 GOWORK=off，按 go.mod 里写的版本取）。
#
# 用法（在本仓库里）：bash scripts/go_work.sh
# 生成三份：本仓库的 go.work（用同级的 ohpcd-kernel、ohpcd-ci）、../ohpcd-ci/go.work（用 ohpcd-kernel），
# 以及 ../ohpcd-ai/go.work（用 ohpcd-kernel、ohpcd-ci、本仓库；同级的 ohpcd-ai 目录不在就跳过）。
# 内核仓库不依赖别的仓库，不需要工作区文件。
# 工作区文件只在本机使用，不提交（各仓库的 .gitignore 已忽略）。go.work.sum 由 go 命令在第一次构建时自己生成。
set -euo pipefail

release="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
parent="$(cd "$release/.." && pwd)"

need() {
    [ -d "$parent/$1" ] || { echo "同级的目录里没有 $1：四个仓库要放在同一个上级目录下" >&2; exit 1; }
}
need ohpcd-kernel
need ohpcd-ci

# write_work <仓库目录> <用到的仓库目录…>：use 把各仓库目录列入工作区，依赖解析到同级目录，不看 go.mod 里写的版本号。
write_work() {
    local dir="$1"
    shift
    local out="" path
    out="go 1.27"$'\n\n'"use ("$'\n'
    for path in "$@"; do
        if [ "$path" = "$dir" ]; then out+=$'\t./\n'; else out+=$'\t../'"$(basename "$path")"$'\n'; fi
    done
    out+=")"$'\n'
    printf '%s' "$out" > "$dir/go.work"
    echo "已生成 ${dir#$parent/}/go.work"
}

write_work "$release" "$release" "$parent/ohpcd-kernel" "$parent/ohpcd-ci"
write_work "$parent/ohpcd-ci" "$parent/ohpcd-ci" "$parent/ohpcd-kernel"
if [ -d "$parent/ohpcd-ai" ]; then
    write_work "$parent/ohpcd-ai" "$parent/ohpcd-ai" "$parent/ohpcd-kernel" "$parent/ohpcd-ci" "$release"
fi
