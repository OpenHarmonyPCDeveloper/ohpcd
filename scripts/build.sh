#!/usr/bin/env bash
# 交叉编译 ohpcd-scheduler——公开的构建，装的是内核与持续集成功能包，一个二进制（控制面、接入层、验收器、冒烟子命令都在里面）。
# 静态链接：CGO_ENABLED=0，SQLite 用的是纯 Go 的 modernc，部署环境里不需要 Go 工具链。
#
# 用法：scripts/build.sh [目标]
#   目标：linux-amd64（缺省）| linux-arm64
#   Go 从 PATH 找，或设 GOROOT。
#
# 不用工作区文件（GOWORK=off）：内核与持续集成功能包按 go.mod 里写的版本取，所以构建之前这两个仓库要先有打了版本标签的
# 版本。本机开发期间用工作区文件（scripts/go_work.sh），不走这个脚本。
#
# 产物：dist/<目标>/ohpcd-scheduler、SHA256SUMS、VERSION
# 版本信息经 -ldflags 注入。版本号未发布期间固定为 0.0.1（VERSION 环境变量可覆盖）；构建提交号与构建时间另行注入，
# 用来区分一次构建（工作区有改动时提交号后面加 .dirty）。构建提交号是本仓库的；内核与持续集成功能包用到的版本在
# 二进制的模块信息里（go version -m 可以看）。
# 从干净导出目录（不是 git 仓库，如 git archive 解出来的目录）构建时，用 COMMIT 环境变量写明对应的提交号，否则记成 unknown。
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
module="$(cd "$here/.." && pwd)"
GO="${GO:-go}"
[ -z "${GOROOT:-}" ] || export PATH="$GOROOT/bin:$PATH"
command -v "$GO" >/dev/null 2>&1 || { echo "PATH 里没有 go：设 GOROOT" >&2; exit 1; }
export CGO_ENABLED=0 GOWORK=off GOFLAGS="${GOFLAGS:--mod=mod}" GOTOOLCHAIN=local

target="${1:-linux-amd64}"
case "$target" in
  linux-amd64) arch=amd64 ;;
  linux-arm64) arch=arm64 ;;
  *) echo "未知目标：$target" >&2; exit 2 ;;
esac

cd "$module"
commit="${COMMIT:-$(git rev-parse --short HEAD 2>/dev/null || echo unknown)}"
dirty="$(git status --porcelain -- . 2>/dev/null | grep -q . && echo .dirty || true)"
version="${VERSION:-0.0.1}"
date_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
# 版本信息放在内核的 version 包里（程序各个子命令打印的版本取自那里）
ldflags="-s -w -X github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/version.Version=${version}"
ldflags+=" -X github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/version.Commit=${commit}${dirty}"
ldflags+=" -X github.com/OpenHarmonyPCDeveloper/ohpcd-kernel/version.Date=${date_utc}"

out="$module/dist/$target"
rm -rf "$out" && mkdir -p "$out"
echo "==> 编译 $target（linux/$arch）version=$version"
GOOS=linux GOARCH=$arch $GO build -trimpath -ldflags "$ldflags" -o "$out/ohpcd-scheduler" ./cmd/ohpcd-scheduler
printf '%s\n' "$version" > "$out/VERSION"
(cd "$out" && sha256sum ohpcd-scheduler > SHA256SUMS && cat SHA256SUMS)
ls -la "$out/ohpcd-scheduler" | awk '{print "    大小", $5, "字节"}'
