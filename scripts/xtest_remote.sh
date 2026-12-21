#!/usr/bin/env bash
# 在 Linux 机器上跑交叉编译出来的测试二进制（scripts/cross_test.sh 拷过来的；$1 是解开后的根目录，下面是四个仓库各自的目录）。
# 每个包跑完打一行汇总，失败与跳过的用例名列出来。退出码非 0 = 有包失败或有用例失败。
#
# 可选 $2：这台机器上的 env 文件（库测试用的连接串放在这里的一个键里；控制面的环境文件里没有测试库这一项）。只从里面取
# OHPCD_CONTROL_TEST_DB_URL 一个键，让连库的测试真跑；文件里其余的值不进测试进程。目标库必须是可丢弃的 *_test 库
# （每个测试开头清空相关的表；库名不对测试自己会拒绝）。
set -u
root="${1:?根目录}"
if [ -n "${2:-}" ]; then
    if [ ! -r "$2" ]; then
        echo "库测试：读不了 env 文件 $2，跳过" >&2
    else
        # 在子 shell 里 source：文件的其余变量不留在本脚本的环境里
        db_url="$(set -a; . "$2" >/dev/null 2>&1; printf '%s' "${OHPCD_CONTROL_TEST_DB_URL:-}")"
        if [ -z "$db_url" ]; then
            echo "库测试：$2 里没有 OHPCD_CONTROL_TEST_DB_URL，跳过"
        else
            export OHPCD_CONTROL_TEST_DB_URL="$db_url"
            echo "库测试：已启用（目标库须是 *_test）"
        fi
    fi
fi
mkdir -p "$root/logs"
rc=0
# 一行一个「仓库/包目录:测试二进制名」（scripts/cross_test.sh 用 go list 列出后写成 packages.txt 随包带上；二进制放在各自的
# 包目录下，所以每一条的「仓库/包目录」就是二进制所在的目录；根包的目录记成「仓库/.」。
# 从 Windows 打的包不带可执行位，这里补上）。二进制的 stdin 接 /dev/null，免得谁读了清单文件
while read -r item; do
    [ -n "$item" ] || continue
    pkg="${item%%:*}"
    bin="${item##*:}"
    dir="$root/$pkg"
    log="$root/logs/$(printf '%s' "$pkg" | tr / _).log"
    if [ ! -f "$dir/$bin" ]; then
        echo "$pkg：找不到测试二进制 $dir/$bin"
        rc=1
        continue
    fi
    chmod 0755 "$dir/$bin"
    (cd "$dir" && "./$bin" -test.count=1 -test.v -test.timeout 600s < /dev/null) > "$log" 2>&1
    r=$?
    pass="$(grep -c '^--- PASS' "$log")"
    sub="$(grep -c '^    --- PASS' "$log")"
    fail="$(grep -c -- '--- FAIL' "$log")"
    skip="$(grep -c -- '--- SKIP' "$log")"
    echo "$pkg：rc=$r  顶层通过 $pass  子测试通过 $sub  失败 $fail  跳过 $skip"
    grep -- '--- FAIL\|--- SKIP' "$log" | head -30
    if [ "$r" != 0 ] || [ "$fail" != 0 ]; then rc=1; grep -B 2 -A 12 -- '--- FAIL:' "$log" | head -120; fi
done < "$root/../packages.txt"
if [ "$rc" != 0 ]; then
    echo "有包没有通过：各包的完整输出在 $root/logs/ 下"
fi
exit $rc
