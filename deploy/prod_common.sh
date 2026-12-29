#!/usr/bin/env bash
# prod_common.sh —— 持续集成新链路的生产部署脚本（prod_*.sh）共用的路径约定与函数库。
#
# 用途：被同目录下的 prod_*.sh 以 source 的方式加载；本文件自己不执行任何动作。
# 用法：在脚本里写
#         source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prod_common.sh"
#         prod_parse_flags "$@"
#       然后调用下面的函数。
#
# 所有 prod_*.sh 共同遵守的规矩：
#   1. 缺省演练（dry-run）：只做只读检查，并打印「将要执行的动作」；带 --apply 才真正改动。
#   2. 口令、令牌、密钥只在服务器上生成，或者从环境文件、「填值文件」里读；不写进命令行参数，不进输出。
#      要把值交给别的程序时走标准输入或文件。输出里出现连接串、Bearer 令牌时一律打码。
#   3. 备份一律放在 /var/backups/ohpcd-scheduler/<时间戳>-<进程号>/ 下（root 专属），只增不删。
#      备份目录里的文件只有 root 能读：脚本自己生成的文件（库导出、清单等）是 0600；按原路径复制进去的文件
#      备份件改成 root 所有、0600，原来的属主与权限记在 file-modes.txt 里，还原时由 restore_saved 恢复。
#   4. 凡是会改动系统的命令都经过 run：它在演练模式下只打印、不执行。
#
# 风险：第一次用于生产之前，先在测试机上把不带 --apply 的演练再走一遍。
#       两点提醒：
#       1. 带 --apply 的演练只能在一台一次性的虚拟机里做。测试机上的库名、数据库角色、服务用户和状态目录与生产同名，
#          在测试机上带 --apply 运行会改到正在使用的测试环境。
#       2. prod_verify.sh 会以服务用户的身份运行接入层的配置自检（ingress --check），它会打开、必要时改写接入层自己的库文件。
#          在测试机上运行它之前，先在一个私有的挂载命名空间里把 /var/lib 挂成只读：
#          unshare -m，然后对 /var/lib 执行 mount --bind /var/lib /var/lib 与 mount -o remount,ro,bind /var/lib。

# 字符集固定成 C.UTF-8，不用运行脚本的人的环境里传过来的那一些：操作的人经 ssh 登录时，LANG、LC_* 会被带过来；
# 带过来的字符集在这台机器上没有安装时，psql（Ubuntu 上是一个 perl 脚本）会在标准错误上打出「Setting locale failed」
# 的警告，而下面几处把查询结果连着标准错误一起读进来再逐行认，警告混进去就被当成「认不出查询结果的这一行」。
# 脚本自己打印的中文不受这一项影响（echo 原样写出 UTF-8 的字节）。
export LC_ALL=C.UTF-8

# ── 路径与名称约定（生产）─────────────────────────────────────────
PROD_DRY_RUN=1
PROD_TS="$(date +%Y%m%d-%H%M%S)"
PROD_BACKUP_ROOT=/var/backups/ohpcd-scheduler
PROD_RUN_DIR="$PROD_BACKUP_ROOT/$PROD_TS.$$"   # 本次运行的备份目录（时间戳加进程号：同一秒内开始的两次运行不会写进同一个目录）

PROD_APP_DIR=/opt/ohpcd-scheduler
PROD_BIN_DIR="$PROD_APP_DIR/bin"
PROD_BIN="$PROD_BIN_DIR/ohpcd-scheduler"
PROD_ETC_DIR=/etc/ohpcd-scheduler
PROD_UNIT_DIR=/etc/systemd/system

PROD_CONTROL_USER=ohpcdctl
PROD_CONTROL_PORT=8091
PROD_CONTROL_UNIT=ohpcd-scheduler-control.service
PROD_CONTROL_ENV="$PROD_ETC_DIR/control.env"
PROD_CONTROL_STATE=/var/lib/ohpcd-control

PROD_INGRESS_USER=ohpcdwh
PROD_INGRESS_PORT=8093
PROD_INGRESS_UNIT=ohpcd-scheduler-ingress.service
PROD_INGRESS_ENV="$PROD_ETC_DIR/ingress.env"
PROD_INGRESS_STATE=/var/lib/ohpcd-webhook
PROD_INGRESS_DB="$PROD_INGRESS_STATE/engine.db"   # 接入层自己的小库（SQLite，WAL 模式；同目录还会有 -wal、-shm 文件）

PROD_VERIFIER_UNIT=ohpcd-scheduler-verifier.service
PROD_VERIFIER_ENV="$PROD_ETC_DIR/verifier.env"

PROD_DB=ohpcd_control                        # 控制面的库
PROD_DB_ROLE=ohpcd_control                   # 库的属主（控制面连库用的角色）
PROD_VERIFIER_DB_ROLE=ohpcd_verifier         # 验收器连库用的角色（权限受限）

PROD_NGINX_SITE=/etc/nginx/sites-enabled/buildbot
PROD_NGINX_SNIPPET=/etc/nginx/snippets/ohpcd-ci.conf
PROD_NGINX_MARK='# ohpcd-ci:prod_cutover_nginx.sh'
PROD_NGINX_INCLUDE="    include $PROD_NGINX_SNIPPET;"
PROD_MIN_FREE_MB=2048                       # 部署要求的磁盘余量（MB）

# 控制面探针的正文（逐字比对，不看状态码）
PROD_WANT_HEALTH='{"ok":true,"service":"ohpcd-control"}'
PROD_WANT_READY='{"ok":true,"db":true}'
# 接入层对「没有带验签头的 webhook」的应答
PROD_WANT_WEBHOOK_DENIED='{"detail":"invalid signature or token"}'

# ── 输出 ─────────────────────────────────────────────────────────
log()  { printf '%s\n' "$*"; }
note() { printf '   %s\n' "$*"; }
warn() { printf '!! %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }

# redact：把输出里可能出现的敏感内容打码（当作过滤器用）：
#   数据库连接地址里「://」之后的部分整段打码（口令在其中，位置不固定）；Bearer 令牌；
#   SQL 语句里 PASSWORD '…' 的值（psql 报错时可能带出语句，不区分大小写）；
#   形如 password=…、token : … 的「名字 + 分隔符 + 值」。宁可多打码，也不漏。
redact() {
  sed -E -e 's#(postgres(ql)?(\+[a-z]+)?://)[^[:space:]]+#\1<已打码>#g' \
         -e 's#(Bearer[[:space:]]+)[^[:space:]]+#\1<已打码>#g' \
         -e "s#([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd][[:space:]]+)[\"'][^\"']*[\"']#\\1'<已打码>'#g" \
         -e 's#([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Aa][Ss][Ss][Ww][Dd]|[Pp][Ww][Dd]|[Tt][Oo][Kk][Ee][Nn]S?|[Ss][Ee][Cc][Rr][Ee][Tt]S?|[Kk][Ee][Yy]S?)("?[[:space:]]*[=:][[:space:]]*"?)[^[:space:]"]+#\1\2<已打码>#g'
}

# ── 参数 ─────────────────────────────────────────────────────────
# prod_parse_flags "$@"：认 --apply / --dry-run / --help，其余参数放进 PROD_REST（由各脚本自己解释）。
# 遇到 --help 返回 2（调用方打印用法）。
PROD_REST=()
prod_parse_flags() {
  PROD_DRY_RUN=1
  PROD_REST=()
  local a
  for a in "$@"; do
    case "$a" in
      --apply) PROD_DRY_RUN=0 ;;
      --dry-run) PROD_DRY_RUN=1 ;;
      --help|-h) return 2 ;;
      *) PROD_REST+=("$a") ;;
    esac
  done
  return 0
}

prod_mode_line() {
  if [ "$PROD_DRY_RUN" = 1 ]; then
    log "模式：演练。下面带「[演练]」的行是将要执行的动作，现在什么都没有改动；确认无误后加 --apply 才会真正执行。"
  else
    log "模式：正式执行（--apply）。"
  fi
}

# prod_usage：把调用方脚本顶部的注释（第 2 行起，到第一行不是注释为止）当作用法打印。
prod_usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[1]}"
}

# prod_confirm_apply：正式模式下，如果是在终端里手工运行，要求输入 yes 再继续。
prod_confirm_apply() {
  local ans=""
  [ "$PROD_DRY_RUN" = 1 ] && return 0
  [ -t 0 ] || return 0
  read -r -p "将在生产上执行改动。输入 yes 继续：" ans || die "已取消"
  [ "$ans" = "yes" ] || die "已取消（没有改动任何东西）"
}

# run <命令…>：改动类命令的统一出口。演练模式只打印命令行（打码），正式模式执行并返回它的退出码。
run() {
  if [ "$PROD_DRY_RUN" = 1 ]; then
    printf '[演练] %s\n' "$*" | redact
    return 0
  fi
  "$@"
}

# ── 环境检查 ─────────────────────────────────────────────────────
need_root() { [ "$(id -u)" = 0 ] || die "要用 root 运行"; }
need_cmds() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || die "缺少命令 $c（先装好再运行）"; done
}

# is_x86_64_elf <文件>：是 64 位、小端、x86-64 的 ELF 才返回 0。只读文件头，不依赖 file 命令。
is_x86_64_elf() {
  local b
  b="$(head -c 20 -- "$1" 2>/dev/null | od -An -v -tx1 | tr -d ' \n')" || return 1
  [ "${#b}" = 40 ] || return 1
  [ "${b:0:8}" = "7f454c46" ] || return 1      # 魔数：ELF
  [ "${b:8:2}" = "02" ] || return 1           # 64 位
  [ "${b:10:2}" = "01" ] || return 1          # 小端
  [ "${b:36:4}" = "3e00" ] || return 1        # 目标机器：x86-64
  return 0
}

# check_binary <文件> [期望的 sha256] [期望的版本号]：存在、是 x86-64 ELF；（给了就核对）哈希与版本。
# 版本以「二进制自己报的版本」里包含期望的版本号为准。
check_binary() {
  local f="$1" want_sha="${2:-}" want_ver="${3:-}" got_sha got_ver
  [ -f "$f" ] || { warn "找不到二进制 $f"; return 1; }
  is_x86_64_elf "$f" || { warn "$f 不是 x86-64 的 ELF 文件（生产是 x86_64，二进制可能编错了平台）"; return 1; }
  note "二进制 $f：存在，x86-64 ELF"
  got_sha="$(sha256sum -- "$f" | cut -d' ' -f1)"
  if [ -n "$want_sha" ]; then
    [ "$got_sha" = "$want_sha" ] || { warn "$f 的 sha256 对不上（现在是 ${got_sha:0:16}…，应为 ${want_sha:0:16}…）"; return 1; }
    note "sha256 与给出的值一致（${got_sha:0:16}…）"
  else
    note "sha256：${got_sha:0:16}…（没有给出期望值，未核对）"
  fi
  got_ver="$(binary_version "$f")"
  if [ -n "$want_ver" ]; then
    printf '%s' "$got_ver" | grep -q -F -- " $want_ver " || { warn "$f 报的版本是「$got_ver」，与给出的版本号 $want_ver 不一致"; return 1; }
    note "版本：$want_ver"
  else
    note "版本：$got_ver（没有给出期望值，未核对）"
  fi
  return 0
}

# binary_version <二进制>：它自己报的版本（第一行；取不到给空串）。
binary_version() { "$1" version 2>/dev/null | head -n 1 || true; }

# port_in_use <端口>：这个端口上有人监听时返回 0。
port_in_use() {
  ss -ltnH 2>/dev/null | awk -v p="$1" '$4 ~ (":" p "$") { f = 1 } END { exit f ? 0 : 1 }'
}

# listener_name <端口>：这个端口上监听的进程名（取第一个；没有监听给空串）。需要 root。
# ss 的输出形如「… users:(("ohpcd-scheduler",pid=123,fd=3))」，取引号里的那个名字
# （「users:((" 是 8 个字符，所以名字从 RSTART + 9 开始）。
listener_name() {
  ss -ltnp 2>/dev/null | awk -v p="$1" '$4 ~ (":" p "$") { if (match($0, /users:\(\("[^"]+"/)) print substr($0, RSTART + 9, RLENGTH - 10) }' | head -n 1
}

unit_active() { systemctl is-active --quiet "$1" 2>/dev/null; }
unit_enabled() { systemctl is-enabled --quiet "$1" 2>/dev/null; }

# running_exe_sha <系统单元>：这个单元的主进程实际运行的程序文件的 sha256（读 /proc/<主进程号>/exe；磁盘上的程序文件
# 被换掉之后，这里取到的仍然是进程启动时运行的那一份）。单元没有在运行、读不到时返回 1。
running_exe_sha() {
  local pid
  pid="$(systemctl show -p MainPID --value "$1" 2>/dev/null || true)"
  case "$pid" in ''|*[!0-9]*|0) return 1 ;; esac
  sha256sum -- "/proc/$pid/exe" 2>/dev/null | cut -d' ' -f1
}

# check_running_exe <程序文件>：三个单元（装了的那些）的主进程实际运行的文件，是否都是 <程序文件> 这一份。
# 逐个打印结果；全部一致返回 0，有不一致或取不到的返回 1。只看磁盘上的文件不够：文件换回去了，进程可能还在跑
# 换之前的那一份。
check_running_exe() {
  local want="$1" u got t rc=0
  want="$(sha256sum -- "$want" | cut -d' ' -f1)" || return 1
  for u in "$PROD_CONTROL_UNIT" "$PROD_VERIFIER_UNIT" "$PROD_INGRESS_UNIT"; do
    [ -f "$PROD_UNIT_DIR/$u" ] || continue
    got=""
    for ((t = 0; t < 5; t++)); do
      if got="$(running_exe_sha "$u")" && [ "$got" = "$want" ]; then break; fi
      sleep 1
    done
    if [ -n "$got" ] && [ "$got" = "$want" ]; then
      note "[通过] $u 的进程实际运行的文件与指定的一致"
    else
      if [ -n "$got" ]; then warn "[未过] $u 的进程实际运行的文件与指定的不是同一份（${got:0:16}…）"
      else warn "[未过] 取不到 $u 的主进程实际运行的文件（它可能没有在运行）"; fi
      rc=1
    fi
  done
  return "$rc"
}

# free_mb <目录>：这个目录所在文件系统的可用空间（MB）。取不到（目录不存在，或 df 不认这些参数）时输出空串、返回 0。
# df 这里不能带 -P：GNU coreutils 里 -P 与 --output 互斥（coreutils 8.32 实测报「options -P and --output are mutually
# exclusive」），带上就每次都出错。
# 脚本又开着 pipefail：df 出错时如果不接住，`可用="$(free_mb …)"` 这条赋值会让脚本不报任何话直接退出
# （预检、两个安装脚本、升级脚本都有这样一条赋值）。调用处按空串当作取不到来处理。
free_mb() { { df -B1M --output=avail "$1" 2>/dev/null || true; } | awk 'NR == 2 { print $1 }'; }

# PostgreSQL 集群的探测。pg_lsclusters -h 的每一行是「版本 集群名 端口 状态 数据目录」（-h 是不打印表头；
# 生产上输出一行数据：16 main 5432 …）。取值时只认「第一个字段是纯数字」的那一行：
# 即使表头被打印出来（它的第一个字段是 VER），也会被跳过。查不到时用 Ubuntu 的缺省值。
PROD_PG_FALLBACK="16 main 5432"     # 版本 集群名 端口

# pg_cluster_info：输出「版本 集群名 端口」；查不到时输出空串。一行里连三个字段都凑不齐时只输出「版本 集群名」。
pg_cluster_info() {
  local out=""
  out="$(pg_lsclusters -h 2>/dev/null | awk '$1 ~ /^[0-9]+$/ { if (NF >= 3) print $1, $2, $3; else print $1, $2; exit }')" || true
  printf '%s' "$out"
}

# pg_unit_name：本机 PostgreSQL 集群对应的系统单元名（查不到时按缺省值 postgresql@16-main.service）。
pg_unit_name() {
  local c ver name port
  c="$(pg_cluster_info)"
  [ -n "$c" ] || c="$PROD_PG_FALLBACK"
  read -r ver name port <<< "$c"
  printf 'postgresql@%s-%s.service' "$ver" "$name"
}

# pg_cluster_port：本机 PostgreSQL 集群的端口（与 pg_unit_name 取自同一行；这一行里没有端口数字时用 5432）。
pg_cluster_port() {
  local c ver name port
  c="$(pg_cluster_info)"
  if [ -n "$c" ] && read -r ver name port <<< "$c" && [[ "$port" =~ ^[0-9]+$ ]]; then
    printf '%s' "$port"
  else
    printf '5432'
  fi
}

# ── HTTP ─────────────────────────────────────────────────────────
http_body() { curl -fsS --max-time 5 "$1" 2>/dev/null || true; }
# http_status [curl 的选项…] <地址>：只取应答的状态码（000 表示没有连上）。curl 的选项写在前，地址写在最后一个参数。
# prod_verify.sh 里有带 -X POST、-k 的调用，都是这种写法。改动前的版本把第一个参数当作地址，那几处调用里地址就被夹在
# 选项中间、-X 排到了最后：curl 直接报错，状态码取不到（「测试登录接口不存在」那一项于是永远不通过）。
http_status() {
  local url="${!#}"
  [ $# -ge 1 ] || return 0
  curl -s -o /dev/null -w '%{http_code}' --max-time 15 "${@:1:$#-1}" "$url" 2>/dev/null || true
}

# wait_body <地址> <期望正文> [最多试几次，每次 0.5 秒]：正文逐字相等才返回 0；否则把最后一次的正文打印出来并返回 1。
wait_body() {
  local url="$1" want="$2" tries="${3:-1}" body="" i
  for ((i = 0; i < tries; i++)); do
    body="$(http_body "$url")"
    [ "$body" = "$want" ] && return 0
    sleep 0.5
  done
  printf '%s' "${body:-（没有应答）}"
  return 1
}

# prod_report_pass / prod_report_fail <文字>：给 expect_body 一类的断言函数用。调用方（prod_verify.sh）定义了
# pass / fail 时交给它们打印并计数；没有定义时（升级、回退脚本）直接打印「通过」「未过」。
# 这样断言函数既可以直接调用，也可以由 prod_verify.sh 调用，结果只报告一次。
prod_report_pass() {
  if declare -F pass >/dev/null 2>&1; then pass "$@"; else note "[通过] $*"; fi
}
prod_report_fail() {
  if declare -F fail >/dev/null 2>&1; then fail "$@"; else warn "[未过] $*"; fi
}

# expect_body <名称> <地址> <期望正文> [最多试几次]：内容级断言——看正文，不看状态码。
expect_body() {
  local name="$1" url="$2" want="$3" tries="${4:-1}" got
  if got="$(wait_body "$url" "$want" "$tries")"; then
    prod_report_pass "$name"
    return 0
  fi
  prod_report_fail "$name：正文是「$got」，应为「$want」"
  return 1
}

# expect_body_prefix <名称> <地址> <期望的正文开头> [最多试几次]：正文以给定的字符串开头才算通过（正文里有会变的数字时用）。
expect_body_prefix() {
  local name="$1" url="$2" want="$3" tries="${4:-1}" body="" i ok=0
  for ((i = 0; i < tries; i++)); do
    body="$(http_body "$url")"
    if [[ "$body" == "$want"* ]]; then ok=1; break; fi
    sleep 0.5
  done
  if [ "$ok" = 1 ]; then
    prod_report_pass "$name：正文是「$body」"
    return 0
  fi
  prod_report_fail "$name：正文是「${body:-（没有应答）}」，应以「$want」开头"
  return 1
}

# webhook_probe <地址>：发一个不带验签头的 POST，打印「状态码 正文」。用来确认请求到了哪一层：
# 到了新链路的接入层应当是「403 {"detail":"invalid signature or token"}」。
# 正文只保留第一行的开头一小段：请求落到了别的服务（例如门户、nginx 自己的 404 页面）时，正文可能是整页网页，
# 不原样打印。
# 状态码直接取 curl 的 %{http_code}：它跟在正文后面另起一行，是 curl 输出的最后一行，与正文有几行无关
# （正文只有一行时与原来按「第 1 行是正文、第 2 行是状态码」取的结果逐字相同；正文是多行网页时原来的取法
# 把正文的第 2 行当成了状态码）。
webhook_probe() {
  local out
  out="$(curl -s --max-time 10 -X POST -H 'Content-Type: application/json' --data '{}' \
          -w '\n%{http_code}' "$1" 2>/dev/null || true)" || true
  printf '%s' "$out" | awk '{ code = $0 } NR == 1 { body = $0 }
    END { n = length(body); if (n > 120) body = substr(body, 1, 120) "…（正文共 " n " 个字符）"; printf "%s %s", code, body }'
}

# ── 备份与 md5 清单 ──────────────────────────────────────────────
# backup_begin：建立本次运行的备份目录（root 专属）。正式执行时从这里起把 umask 设成 077：之后脚本在备份目录里
# 自己生成的文件（库导出、md5 清单、记录文件等）都只有 root 能读。落到系统里的文件（环境文件、单元文件、规则文件等）
# 都由脚本显式指定权限，不受这个 umask 影响。演练模式只打印。
backup_begin() {
  run install -d -m 0700 -o root -g root "$PROD_BACKUP_ROOT" "$PROD_RUN_DIR" "$PROD_RUN_DIR/files"
  [ "$PROD_DRY_RUN" = 1 ] || umask 077
}

# backup_file <文件…>：按原路径结构复制进本次运行的备份目录，作为备份件。备份件只留内容：属主改成 root、权限 0600
# （只有 root 能读）；文件原来的属主与权限记进本次备份目录的 file-modes.txt，还原时由 restore_saved 恢复。
# 文件不存在时只提示、不算错。演练模式只打印。
backup_file() {
  local f
  for f in "$@"; do
    [ -e "$f" ] || { note "备份：$f 不存在，跳过"; continue; }
    if [ "$PROD_DRY_RUN" = 1 ]; then
      printf '[演练] 备份 %s（按原路径）到 %s/files/\n' "$f" "$PROD_RUN_DIR"
      continue
    fi
    [ -d "$PROD_RUN_DIR/files" ] || die "备份目录还没有建立，不能备份 $f（要先调用 backup_begin）"
    { stat -L --printf '%a\t%U\t%G\t' -- "$f" && printf '%s\n' "$f"; } >> "$PROD_RUN_DIR/file-modes.txt" \
      || die "记录 $f 原来的属主与权限失败"
    cp -aL --parents -- "$f" "$PROD_RUN_DIR/files/" || die "备份 $f 失败"
    chown root:root -- "$PROD_RUN_DIR/files$f" && chmod 0600 -- "$PROD_RUN_DIR/files$f" \
      || die "收紧备份件 $f 的属主与权限失败（备份目录 $PROD_RUN_DIR）"
  done
  if [ "$PROD_DRY_RUN" = 0 ] && [ -d "$PROD_RUN_DIR/files" ]; then
    # files/ 下面由 cp --parents 建出来的中间目录也只有 root 能进
    find "$PROD_RUN_DIR/files" -type d -exec chmod 0700 {} +
  fi
}

# restore_saved <备份目录> <文件原来的路径> [目标位置]：把 <备份目录>/files<原来的路径> 原子地换到目标位置
# （不给目标位置就是原来的路径），并恢复它原来的属主与权限（backup_file 记在 <备份目录>/file-modes.txt 里）。
# 成功返回 0；失败返回 1，此时目标位置不会被换成半截文件。备份目录里没有 file-modes.txt 时不改属主与权限：
# 备份件保留着原来的属主与权限，直接沿用。
restore_saved() {
  local dir="$1" orig="$2" dst="${3:-$2}" src tmp mode="" owner="" group="" m o g p
  src="$dir/files$orig"
  [ -f "$src" ] || { warn "备份里没有 $src，没有还原 $dst"; return 1; }
  tmp="$dst.ohpcd-restore.$$"
  rm -f -- "$tmp"
  if ! { cp -a -- "$src" "$tmp" && mv -f -- "$tmp" "$dst"; }; then
    rm -f -- "$tmp"
    return 1
  fi
  if [ -f "$dir/file-modes.txt" ]; then
    while IFS=$'\t' read -r m o g p; do
      if [ "$p" = "$orig" ]; then mode="$m" owner="$o" group="$g"; break; fi
    done < "$dir/file-modes.txt"
    if [ -n "$mode" ]; then
      chown "$owner:$group" -- "$dst" && chmod "$mode" -- "$dst" \
        || { warn "恢复 $dst 原来的属主与权限失败（应为 $owner:$group、$mode），需要人工处理"; return 1; }
    else
      warn "$dir/file-modes.txt 里没有 $orig 的记录：$dst 现在是备份件的属主与权限（root，0600），需要人工改回原来的属主与权限"
    fi
  fi
  return 0
}

# ── 接入层的小库 ─────────────────────────────────────────────────
# 接入层的小库（engine.db，SQLite 的 WAL 模式）不在升级、回退脚本的 audit_files 里：它随着接入层运行随时在变，
# 不能拿来参加「部署前后 md5 一致」的比对。升级与回退脚本在停掉接入层之后用 save_ingress_db 把它另外备份一份；
# 之后的自动回退用 restore_ingress_db 把它换回去（新二进制执行过 ingress --check 之后，表结构可能已经变了，
# 上一版二进制未必认得）。

# ingress_db_files：接入层的小库以及同目录的 -wal、-shm 文件里现在存在的那些（每行一个路径）。
ingress_db_files() {
  local f
  for f in "$PROD_INGRESS_DB" "$PROD_INGRESS_DB-wal" "$PROD_INGRESS_DB-shm"; do
    [ -f "$f" ] && printf '%s\n' "$f"
  done
  return 0
}

# save_ingress_db：接入层已经停掉之后调用。把它的小库文件复制进本次运行的备份目录（经 backup_file），
# 文件名单记在 ingress-db-files.txt，md5 清单写在 md5-ingress-db.txt。小库不存在时只提示。
save_ingress_db() {
  local -a files=()
  mapfile -t files < <(ingress_db_files)
  if [ "${#files[@]}" -eq 0 ]; then
    note "接入层的小库 $PROD_INGRESS_DB 不存在，没有需要备份的"
    return 0
  fi
  printf '%s\n' "${files[@]}" > "$PROD_RUN_DIR/ingress-db-files.txt"
  backup_file "${files[@]}"
  manifest_write "$PROD_RUN_DIR/md5-ingress-db.txt" "${files[@]}"
  note "接入层的小库已备份（${#files[@]} 个文件：${files[*]}）；文件名单 $PROD_RUN_DIR/ingress-db-files.txt，md5 清单 $PROD_RUN_DIR/md5-ingress-db.txt"
}

# restore_ingress_db：接入层停着的时候调用（调用它的路径都先停了服务）。把小库文件换成本次运行备份的那一份
# （停服务之后、动它之前的样子）。换之前先把现在的那几个文件挪进 <备份目录>/ingress-db-replaced/，不丢弃数据；
# 现在有、备份里没有的 -wal、-shm 文件只挪走、不放回（旧的小库配上新的 WAL 会出问题）。
# 本次运行没有备份过小库时什么也不做（返回 0）。
restore_ingress_db() {
  local list="$PROD_RUN_DIR/ingress-db-files.txt" keep="$PROD_RUN_DIR/ingress-db-replaced" f rc=0 pid
  [ -s "$list" ] || return 0
  pid="$(systemctl show -p MainPID --value "$PROD_INGRESS_UNIT" 2>/dev/null || true)"
  case "$pid" in
    ''|0) ;;
    *) warn "接入层还在运行（主进程号 $pid），没有换回它的小库文件"; return 1 ;;
  esac
  install -d -m 0700 "$keep" || { warn "建目录 $keep 失败：接入层的小库文件没有换回"; return 1; }
  [ -d "$PROD_INGRESS_STATE" ] || install -d -m 0750 -o "$PROD_INGRESS_USER" -g "$PROD_INGRESS_USER" "$PROD_INGRESS_STATE"
  for f in "$PROD_INGRESS_DB" "$PROD_INGRESS_DB-wal" "$PROD_INGRESS_DB-shm"; do
    if [ -f "$f" ] && ! mv -f -- "$f" "$keep/"; then
      warn "挪不开现在的 $f：接入层的小库文件没有换回"
      return 1
    fi
  done
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    restore_saved "$PROD_RUN_DIR" "$f" || { warn "换回接入层的小库文件失败：$f（备份在 $PROD_RUN_DIR/files$f）"; rc=1; }
  done < "$list"
  [ "$rc" = 0 ] && note "接入层的小库文件已换回停服务之后备份的那一份（换下来的留在 $keep）"
  return "$rc"
}

# manifest_lines <文件…>：md5 清单的内容，写到标准输出（不落盘）。逐个文件记一行 md5，不存在的文件记 MISSING。
manifest_lines() {
  local f
  for f in "$@"; do
    if [ -f "$f" ]; then md5sum -- "$f"; else printf 'MISSING  %s\n' "$f"; fi
  done
}

# manifest_write <输出文件> <文件…>：把清单写进文件（格式同 manifest_lines）。
manifest_write() {
  local out="$1"; shift
  : > "$out"
  manifest_lines "$@" >> "$out"
}

# manifest_report <部署前> <部署后> <差异文件> <说明>：比对两份 md5 清单；有差异就逐行打印（- 部署前，+ 部署后）。
# 返回 0 表示一致，1 表示有差异（是否允许差异由调用方决定）。
manifest_report() {
  local before="$1" after="$2" dif="$3" what="$4"
  if diff -u -- "$before" "$after" > "$dif"; then
    note "md5 清单（$what）：前后一致"
    return 0
  fi
  note "md5 清单（$what）：前后有差异（- 部署前，+ 部署后）"
  sed 's/^/      /' "$dif"
  return 1
}

# report_backups：备份目录里有多少次运行、占用多少（只报告，不删除任何东西）。
report_backups() {
  local n bytes
  # 备份根目录可能还不存在（这台机器上还没有正式运行过任何脚本）：find、du 出错时接住，按 0 计。
  # 脚本开着 pipefail，不接住的话几乎每个脚本结尾的这几行汇报都会让脚本不报任何话退出。
  n="$({ find "$PROD_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null || true; } | wc -l)"
  bytes="$({ du -sb "$PROD_BACKUP_ROOT" 2>/dev/null || true; } | cut -f1)"
  note "备份目录 $PROD_BACKUP_ROOT：共 $n 次运行，合计 ${bytes:-0} 字节（不自动删除，磁盘由人管理）"
}

# ── 环境文件 ─────────────────────────────────────────────────────
# env_keys <环境文件>：只列出键名（值不输出）。
env_keys() { grep -o -E '^[A-Za-z_][A-Za-z0-9_]*=' -- "$1" 2>/dev/null | tr -d '=' | sort; }

# env_get <环境文件> <键名>：把某个键的值写到标准输出；没有这个键时输出空串，同样返回 0。
# 只能用在命令替换里，结果不得回显、不得放进命令行参数。
# 必须返回 0：脚本开着 pipefail，grep 找不到这个键时整条管道返回非 0，`值="$(env_get …)"` 这条赋值就会让脚本
# 不报任何话直接退出（填值文件里没给选填的键时，安装脚本原本就是这样退出的）。
env_get() { { grep -E -e "^$2=" -- "$1" 2>/dev/null || true; } | head -n 1 | cut -d= -f2-; }

# gen_secret：生成一枚 64 个十六进制字符的随机值（32 字节）。只能用在命令替换里，结果不得回显。
# 用十六进制是为了在 SQL、连接地址、环境文件里都不需要转义。
gen_secret() { openssl rand -hex 32; }

# check_secret_generator：确认服务器上能生成随机值（否则后面会写出空的密钥）。
check_secret_generator() {
  [ "$(gen_secret 2>/dev/null | wc -c)" = 65 ] || die "用 openssl 生成随机值失败：不能继续（否则环境文件里会出现空的密钥）"
}

# db_dsn <角色> <口令>：连库用的地址，由几部分拼成。只能用在命令替换里，结果只进环境文件，不得回显、不得放进命令行参数。
# 端口取自 pg_lsclusters（见 pg_cluster_port；取不到时是 5432）。口令是十六进制字符，不需要转义。
db_dsn() {
  local scheme=postgresql host=127.0.0.1 port
  port="$(pg_cluster_port)"
  printf '%s://%s:%s@%s:%s/%s?sslmode=disable' "$scheme" "$1" "$2" "$host" "$port" "$PROD_DB"
}

# value_is_plain <值>：值里没有空白、双引号、单引号时返回 0。环境文件与填值文件的值都不加引号，
# 这样的值才能被 systemd 与 shell 按同样的意思理解。
value_is_plain() {
  ! [[ "$1" =~ [[:space:]"'"'"'] ]]
}

# env_empty_keys <环境文件内容> [允许为空的键…]：内容里值为空的键名（只输出键名，不输出值）。
env_empty_keys() {
  local content="$1"; shift
  local allowed=" $* " line key
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    key="${line%%=*}"
    [ -z "${line#*=}" ] || continue
    case "$allowed" in *" $key "*) continue ;; esac
    printf '%s\n' "$key"
  done <<< "$content"
  return 0
}

# control_service_token <名字>：控制面环境文件的服务令牌表（OHPCD_CONTROL_SERVICE_TOKENS）里这一枚的值。
# 只能用在命令替换或赋值里，不得回显、不得放进命令行参数。
control_service_token() {
  local raw
  raw="$(env_get "$PROD_CONTROL_ENV" OHPCD_CONTROL_SERVICE_TOKENS)"
  [ -n "$raw" ] || return 1
  printf '%s' "$raw" | tr ',' '\n' | awk -F: -v n="$1" 'tolower($1) == n { sub(/^[^:]*:/, ""); print; exit }'
}

# svc_exec <服务用户> <环境文件> <子命令与参数…>：以服务用户的身份、带着该服务的环境文件运行正式的二进制，
# 输出打码后返回（调用方决定要不要打印）。退出码是二进制的退出码。
svc_exec() {
  local user="$1" envf="$2"; shift 2
  svc_exec_as "$PROD_BIN" "$user" "$envf" "$@"
}

# load_env_raw <环境文件>：按 systemd 读环境文件的规矩，把「键=值」逐行导出给当前 shell——值原样使用，
# 不做变量替换、不处理转义、不当作 shell 代码。以服务用户的身份做自检时必须用它，不能用 `.` 读：
# `.` 会让 shell 解释值里的 $、反斜杠、;、&、| 之类字符，自检看到的配置就与服务实际读到的不是同一份。
# （环境文件由 write_env_file 写出：每行一个键=值，值不带引号、不含换行。）
load_env_raw() {
  local line
  [ -r "$1" ] || { printf '读不到环境文件 %s\n' "$1"; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    [[ "${line%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    export -- "$line"
  done < "$1"
}

# svc_exec_as <二进制> <服务用户> <环境文件> <子命令与参数…>：同上，但可以指定另一份二进制（升级前的自检用新二进制）。
# 环境文件读不到时不运行二进制，以 78 退出：不带配置运行自检，二进制会按缺省的路径去打开库文件。
svc_exec_as() {
  local bin="$1" user="$2" envf="$3"; shift 3
  ( umask 077; load_env_raw "$envf" || exit 78; cd "$PROD_APP_DIR" && exec runuser -u "$user" -- "$bin" "$@" ) 2>&1 | redact
}

# write_env_file <目标环境文件> <属组>：内容从标准输入读（每行一个 KEY=value，值不带引号）。原子地放好环境文件
# （root 所有、属组可读，0640）。演练模式不生成内容文件、不落盘，只打印将写入的键名。
write_env_file() {
  local dst="$1" grp="$2" content tmp
  content="$(cat)"
  if [ "$PROD_DRY_RUN" = 1 ]; then
    printf '[演练] 写入 %s（root:%s，0640）；键名：%s\n' "$dst" "$grp" \
      "$(printf '%s\n' "$content" | grep -o -E '^[A-Za-z_][A-Za-z0-9_]*=' | tr -d '=' | sort | tr '\n' ' ')"
    return 0
  fi
  tmp="$(umask 077; mktemp "$PROD_ETC_DIR/.env.tmp.XXXXXX")" || die "在 $PROD_ETC_DIR 下建临时文件失败"
  printf '%s\n' "$content" > "$tmp" && chown "root:$grp" "$tmp" && chmod 0640 "$tmp" && mv -f -- "$tmp" "$dst" \
    || { rm -f -- "$tmp"; die "写入 $dst 失败"; }
  note "已写入 $dst（root:$grp，0640）；键名：$(env_keys "$dst" | tr '\n' ' ')"
}

# write_unit <单元名.service>：单元内容从标准输入读。先放到单元目录下，用 systemd-analyze verify 验一遍键名，
# 再换成正式文件名。验出「unknown key / failed / error」就撤掉临时文件并以非 0 退出。演练模式只打印。
# 检查的做法：把内容写进一个私有的临时目录（mktemp -d），用正式的单元文件名去验，验完删除。不能用 .tmp 这类
# 文件名去验——systemd 不把它当单元文件：systemd 255 上，对 .x.service.tmp 执行 verify
# 直接得到「Failed to prepare filename …: Invalid argument」，会被当成单元有问题。
write_unit() {
  local name="$1" dst="$PROD_UNIT_DIR/$1" tmp="$PROD_UNIT_DIR/.$1.tmp" content problems="" vdir=""
  content="$(cat)"
  if [ "$PROD_DRY_RUN" = 1 ]; then
    printf '[演练] 安装系统单元 %s，并做 systemd-analyze verify；单元内容：\n' "$dst"
    printf '%s\n' "$content" | sed 's/^/      /'
    return 0
  fi
  install -d -m 0755 -o root -g root -- "$PROD_UNIT_DIR"
  printf '%s\n' "$content" > "$tmp" && chmod 0644 "$tmp" || { rm -f -- "$tmp"; die "放置单元文件失败（$name）"; }
  if command -v systemd-analyze >/dev/null 2>&1; then
    vdir="$(mktemp -d)" && [ -n "$vdir" ] && printf '%s\n' "$content" > "$vdir/$name" || {
      [ -n "$vdir" ] && rm -rf -- "$vdir"
      rm -f -- "$tmp"
      die "建临时目录失败，没能检查单元 $name（没有安装）"
    }
    # verify 会顺着依赖把别的单元也加载进来：只看本单元自己的告警
    problems="$(systemd-analyze verify "$vdir/$name" 2>&1 | grep -F -- "$name" | grep -i -E 'unknown key|failed|error' || true)"
    rm -rf -- "$vdir"
    if [ -n "$problems" ]; then
      rm -f -- "$tmp"
      warn "单元 $name 没有通过 systemd-analyze verify："
      printf '%s\n' "$problems" | sed 's/^/      /' >&2
      exit 1
    fi
  fi
  mv -f -- "$tmp" "$dst" || die "安装单元文件失败（$name）"
  note "已安装系统单元 $dst"
}

# ── nginx ────────────────────────────────────────────────────────
# nginx_webhook_pass <nginx 站点文件>：「location = /webhook」这一块里现在的 proxy_pass 指令
# （去掉了行首空白与分号）。找不到这一块或块里没有 proxy_pass 时给空串。只读。
nginx_webhook_pass() {
  [ -r "$1" ] || return 0   # 站点文件读不到：什么都不打印（调用方按「找不到」处理），不让 shell 报错
  awk '
    {
      l = $0
      if (!in_blk && l ~ /^[[:space:]]*location[[:space:]]*=[[:space:]]*\/webhook[[:space:]]*\{/) { in_blk = 1; depth = 0 }
      if (in_blk) {
        t = l; o = gsub(/\{/, "{", t); c = gsub(/\}/, "}", t)
        if (depth + o > 0 && match(l, /proxy_pass[[:space:]]+[^;[:space:]]+/)) {
          s = substr(l, RSTART, RLENGTH)
          sub(/[[:space:]]+$/, "", s)
          print s
          exit
        }
        depth += o - c
        if (depth <= 0) in_blk = 0
      }
    }' < "$1"
}

# ── PostgreSQL ───────────────────────────────────────────────────
# 以下都走本机 peer 认证、以 postgres 的身份执行，不需要任何口令；输出一律打码。
# 演练模式下，pg_admin 与 pg_sql 拒绝执行不是纯查询的语句（演练只能打印、不能真的改库）：会改动数据库的语句，
# 调用处要写成 pg_admin -w / pg_sql -w，表示调用处知道这是写操作、已经判断过演练模式。
# 「纯查询」的判断：语句里每一条都以 SELECT、WITH、SHOW、TABLE、VALUES、EXPLAIN 之一开头（先去掉单引号里的字符串）。
pg_sql_is_readonly() {
  printf '%s\n' "$1" | awk -v q="'" '
    { s = s $0 "\n" }
    END {
      gsub(q "[^" q "]*" q, "", s)          # 先去掉单引号里的字符串，里面的分号不算语句的分隔符
      n = split(s, st, ";")
      ok = 1
      for (i = 1; i <= n; i++) {
        t = st[i]
        sub(/^[[:space:]]+/, "", t)
        if (t == "") continue
        split(t, w, /[^A-Za-z_]+/)
        k = tolower(w[1])
        if (k != "select" && k != "with" && k != "show" && k != "table" && k != "values" && k != "explain") ok = 0
      }
      exit ok ? 0 : 1
    }'
}

# pg_refuses <w 或空> <SQL>：演练模式下拒绝执行这条语句时返回 0（并说明原因），否则返回 1。
pg_refuses() {
  [ "$PROD_DRY_RUN" = 1 ] || return 1
  [ "$1" = w ] && return 1
  pg_sql_is_readonly "$2" && return 1
  warn "演练模式：拒绝执行会改动数据库的语句（调用处没有用 -w 写明已经判断过演练模式）"
  return 0
}

pg_admin() {   # pg_admin [-w] <SQL>：在 postgres 库上执行管理语句（建角色、建库）；-w 的含义见本节开头
  local w=""
  if [ "${1:-}" = -w ]; then w=w; shift; fi
  pg_refuses "$w" "$1" && return 1
  printf '%s\n' "$1" | runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -q -At -d postgres -f - 2>&1 | redact
}
pg_sql() {     # pg_sql [-w] <SQL>：在控制面的库上执行
  local w=""
  if [ "${1:-}" = -w ]; then w=w; shift; fi
  pg_refuses "$w" "$1" && return 1
  printf '%s\n' "$1" | runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -q -At -d "$PROD_DB" -f - 2>&1 | redact
}
pg_role_exists() {   # 角色存在返回 0
  [ "$(runuser -u postgres -- psql -X -At -d postgres -c "select 1 from pg_roles where rolname = '$1'" 2>/dev/null)" = "1" ]
}
pg_db_exists() {     # 库存在返回 0
  [ "$(runuser -u postgres -- psql -X -At -d postgres -c "select 1 from pg_database where datname = '$1'" 2>/dev/null)" = "1" ]
}
pg_latest_migration() {   # 最新迁移的登记（版本号 文件名）
  pg_sql "select version || ' ' || filename from schema_migrations order by version desc limit 1"
}
pg_migration_count() {     # 已登记的迁移数
  pg_sql "select count(*) from schema_migrations"
}
# new_states_clear：还有没有任务处在「比 022 早的二进制不认识」的三个状态。只查、只报告：
# 没有 → 0；有，或查不出来 → 1（打印各状态的数量，不含别的内容）。
new_states_clear() {
  local out="" total=0 st n
  out="$(pg_sql "SELECT status::text, count(*) FROM tasks WHERE status::text IN ('waiting_children','waiting_answer','ready_to_resume') GROUP BY 1 ORDER BY 1")" \
    || { warn "查不出处在这三个新状态的任务数：$out"; return 1; }
  while read -r st n; do
    [ -n "$st" ] || continue
    case "$n" in ''|*[!0-9]*) warn "认不出查询结果的这一行：$st $n"; return 1 ;; esac
    total=$((total + n))
    note "处在上一版二进制不认识的状态的任务：$st $n"
  done <<< "$out"
  [ "$total" -eq 0 ] || { warn "还有 $total 个任务处在上一版二进制不认识的状态，不能回退（收尾办法见上线方案第 6 节）"; return 1; }
  return 0
}
