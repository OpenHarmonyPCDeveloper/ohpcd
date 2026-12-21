#!/usr/bin/env bash
# prod_verify.sh —— 核对：持续集成新链路在生产上的状态是不是与预期一致。看的是应答的正文与实际的监听进程，
# 不只看状态码。脚本自己不写文件、不修改配置（它会运行二进制做配置自检，见下面「风险」一段）。
#
# 用法（在生产服务器上以 root 运行）：
#   bash prod_verify.sh                        本机核对（默认）：三个服务的探针正文、端口上的监听进程、系统单元状态、
#                                              配置自检、迁移登记、环境文件的属主与权限（只列键名，不读出任何值）
#   bash prod_verify.sh --via-nginx            另加：经 nginx（本机 80 端口）访问各个入口，确认请求到了哪一层
#   bash prod_verify.sh --portal <门户地址>     另加：门户的测试登录已关闭、/control-api/ 转给了控制面
#                                              （门户地址形如 https://门户域名 ；证书是自签的，再加环境变量 PROD_CURL_INSECURE=1）
#   bash prod_verify.sh --baseline <备份目录>   另加：受保护文件与 prod_preflight.sh --apply 登记的 md5 基线逐个比对
#   以上各项可以叠加，例如：bash prod_verify.sh --via-nginx --portal https://门户域名 --baseline /var/backups/ohpcd-scheduler/<时间戳>-<进程号>
#
#   bash prod_verify.sh --apply --label <说明>  同上，另外把核对时的 md5 清单存进本次运行的备份目录
#                                              （md5-after-<说明>.txt，以及与基线的差异 md5-vs-<说明>.diff）。
#                                              不带 --apply 时本脚本不写任何文件，也不修改配置、系统单元与业务数据。
#
# 各项结果的含义：[通过] 符合预期；[未过] 不符合预期，要先弄清原因；[记录] 只是现状，由人判断。
# 有任何一项「未过」时以非 0 退出。
#
# 核对时会向新链路发几个不带凭据的请求（例如不带验签头的 POST /webhook/atomgit，应当被拒绝）。
# 只要站点文件里 POST /webhook 还没有指向新链路，就不会向 /webhook 发请求，所以不会碰到还在服务的旧链路。
#
# 风险：本脚本不修改配置、系统单元与业务数据（--apply 只新建备份目录里的两个文本文件），但它会运行二进制：
#       以 root 的身份运行 version 子命令取版本号；以服务用户的身份运行三个配置自检（control --check、ingress --check、
#       verifier --dry-run）。其中的 ingress --check 会打开接入层自己的库文件（/var/lib/ohpcd-webhook/engine.db），
#       必要时改写它（例如补上缺的表、列）；control --check 会连接数据库做检查。
#       「应答应当是什么」取自代码与测试机上的结果；如果有「未过」，先看打印出来的正文再下结论。

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prod_common.sh"

VIA_NGINX=0 PORTAL="" BASELINE="" LABEL="after"
if ! prod_parse_flags "$@"; then prod_usage; exit 0; fi
i=0
while [ "$i" -lt "${#PROD_REST[@]}" ]; do
  a="${PROD_REST[$i]}"
  case "$a" in
    --via-nginx) VIA_NGINX=1; i=$((i + 1)) ;;
    --portal|--baseline|--label)
      val="${PROD_REST[$((i + 1))]:?$a 后面要跟一个值}"
      case "$a" in
        --portal) PORTAL="$val" ;;
        --baseline) BASELINE="$val" ;;
        --label) LABEL="$val" ;;
      esac
      i=$((i + 2)) ;;
    *) die "不认识的参数：$a（--help 看用法）" ;;
  esac
done

set -euo pipefail
NPASS=0 NINFO=0 NFAIL=0
WANT_DENIED="403 $PROD_WANT_WEBHOOK_DENIED"
WANT_INGRESS_HEALTH='{"ok":true,"forge":"atomgit","pending_deliveries":'
PORTAL_BUILD_MARKERS="/opt/ohpcd-web/.next/BUILD_ID /opt/ohpcd-web/.deploy-info"   # 门户换了构建之后，只有这两个文件的 md5 会变

log()  { printf '%s\n' "$*"; }
pass() { note "[通过] $*"; NPASS=$((NPASS + 1)); }
info() { note "[记录] $*"; NINFO=$((NINFO + 1)); }
fail() { warn "[未过] $*"; NFAIL=$((NFAIL + 1)); }

# sec <标题>：打印带序号的小节标题。序号按实际打印的顺序递增（经 nginx、门户、md5 基线三节按参数决定是否打印）。
NSEC=0
sec() { NSEC=$((NSEC + 1)); log "$NSEC. $*"; }

# chk <名称> <期望正文> <地址>：正文逐字相等才算通过（最多试 3 次，每次间隔 0.5 秒）。
chk() {
  local got
  if got="$(wait_body "$3" "$2" 3)"; then
    pass "$1"
  else
    fail "$1：正文是「${got:-（没有应答）}」，应为「$2」"
  fi
}

# chk_unit <系统单元>：装了、在运行、开机自启。
chk_unit() {
  local a e
  if [ ! -f "$PROD_UNIT_DIR/$1" ]; then fail "系统单元 $1 没有安装"; return 0; fi
  a="$(systemctl is-active "$1" 2>/dev/null || true)"
  e="$(systemctl is-enabled "$1" 2>/dev/null || true)"
  if [ "$a" = active ] && [ "$e" = enabled ]; then
    pass "$1 在运行，已设为开机自启"
  else
    fail "$1 的状态是「${a:-未知}」、开机自启是「${e:-未知}」（应为 active、enabled）"
  fi
}

# chk_listener <端口> <说明>：端口上监听的是 ohpcd-scheduler。
chk_listener() {
  local who
  who="$(listener_name "$1")"
  case "$who" in
    ohpcd-scheduler*) pass "$1 端口上监听的是 $who（$2）" ;;
    *) fail "$1 端口（$2）上监听的是「${who:-（没有进程）}」，应为 ohpcd-scheduler" ;;
  esac
}

# chk_env <环境文件> <属组> [允许为空的键…]：属主与权限、有没有值为空的键。只输出键名，不输出值。
chk_env() {
  local f="$1" grp="$2" p o g empty
  shift 2
  if [ ! -f "$f" ]; then fail "环境文件 $f 不存在"; return 0; fi
  p="$(stat -c %a -- "$f")"; o="$(stat -c %U -- "$f")"; g="$(stat -c %G -- "$f")"
  if [ "$p" = 640 ] && [ "$o" = root ] && [ "$g" = "$grp" ]; then
    pass "$f：属主 root:$grp，权限 640"
  else
    fail "$f 的属主与权限是 $o:$g、$p（应为 root:$grp、640）"
  fi
  empty="$(env_empty_keys "$(cat -- "$f")" "$@")"
  if [ -z "$empty" ]; then pass "$f：没有值为空的键"; else fail "$f 里有值为空的键：$(printf '%s' "$empty" | tr '\n' ' ')"; fi
  info "$f 的键名：$(env_keys "$f" | tr '\n' ' ')"
}

# env_is <环境文件> <键名> <期望值>：某个不含密钥的键，值应当等于期望值。
env_is() {
  local got
  got="$(env_get "$1" "$2")"
  if [ -n "$3" ] && [ "$got" = "$3" ]; then pass "$1 里 $2 的值正确"; else fail "$1 里 $2 的值不对（应为 $3）"; fi
}

# selfcheck <名称> <服务用户> <环境文件> <结果里应当包含的片段（空串表示只看退出码）> <子命令与参数…>：
# 以服务用户的身份运行二进制的配置自检（值不回显）。退出码为 0、结果里含有给定的片段，才算通过。
selfcheck() {
  local name="$1" user="$2" envf="$3" want="$4" out rc=0
  shift 4
  out="$(svc_exec "$user" "$envf" "$@")" || rc=$?
  if [ "$rc" -eq 0 ] && { [ -z "$want" ] || printf '%s' "$out" | grep -q -F -- "$want"; }; then
    pass "$name：$(printf '%s' "$out" | head -n 1)"
  else
    printf '%s\n' "$out" >&2
    if [ -z "$want" ]; then fail "$name 没有通过（见上面打码后的输出）"; else fail "$name 没有通过，或者结果里没有「$want」（见上面打码后的输出）"; fi
  fi
}

# authed_runs <令牌>：带着接入层调用控制面用的令牌读接入层的管理接口 GET /v1/runs，输出「状态码 正文」。
# 令牌经标准输入交给 curl，不进命令行，也不输出。
authed_runs() {
  local out
  out="$(printf 'Authorization: Bearer %s\n' "$1" | curl -s --max-time 10 -H @- -w '\n%{http_code}' \
          "http://127.0.0.1:$PROD_INGRESS_PORT/v1/runs" 2>/dev/null || true)" || true
  printf '%s' "$out" | awk 'NR == 1 { body = $0 } NR == 2 { code = $0 } END { printf "%s %s", code, body }'
}

# ── 1. 控制面 ────────────────────────────────────────────────────
control_checks() {
  local base="http://127.0.0.1:$PROD_CONTROL_PORT" code
  sec "控制面（$base）"
  chk_unit "$PROD_CONTROL_UNIT"
  chk_listener "$PROD_CONTROL_PORT" "控制面"
  chk "控制面 /healthz 的正文" "$PROD_WANT_HEALTH" "$base/healthz"
  chk "控制面 /readyz 的正文" "$PROD_WANT_READY" "$base/readyz"
  chk "控制面 /v1/healthz 的正文" "$PROD_WANT_HEALTH" "$base/v1/healthz"
  code="$(http_status "$base/v1/workers")"
  case "$code" in
    401|403) pass "不带凭据读控制面的 /v1/workers 被拒绝：$code" ;;
    *) fail "不带凭据读控制面的 /v1/workers 得到 $code（应为 401 或 403）" ;;
  esac
  code="$(http_status "$base/docs")"
  case "$code" in
    404) pass "控制面的接口文档 /docs 没有开启：404" ;;
    *) fail "控制面的接口文档 /docs 得到 $code：生产上不应开启接口文档（不要设置进程环境变量 OHPCD_DOCS_ENABLED）" ;;
  esac
  if [ -e "$PROD_APP_DIR/.env" ]; then
    fail "$PROD_APP_DIR/.env 存在：它会盖过环境文件里的设置，先确认它的来历并移走"
  else
    pass "$PROD_APP_DIR/.env 不存在（配置只来自环境文件）"
  fi
  selfcheck "控制面配置自检" "$PROD_CONTROL_USER" "$PROD_CONTROL_ENV" "配置可用：env=prod listen=127.0.0.1:$PROD_CONTROL_PORT db=ok" control --check --port "$PROD_CONTROL_PORT"
  info "二进制：$PROD_BIN，版本 $(binary_version "$PROD_BIN")，sha256 $(sha256sum -- "$PROD_BIN" | cut -c1-16)…"
  if pg_db_exists "$PROD_DB"; then
    info "数据库 $PROD_DB：已登记的迁移 $(pg_migration_count) 个，最新 $(pg_latest_migration)"
  else
    fail "数据库 $PROD_DB 不存在"
  fi
}

# ── 2. 接入层 ────────────────────────────────────────────────────
ingress_checks() {
  local base="http://127.0.0.1:$PROD_INGRESS_PORT" probe code body tok got mb out
  sec "接入层（$base）"
  chk_unit "$PROD_INGRESS_UNIT"
  chk_listener "$PROD_INGRESS_PORT" "接入层"
  # 直接调用：通过与否由 expect_body_prefix 报告并计数（接入层 /healthz 正文最后的数字是排队中的事件数，会变，所以只比开头）。
  expect_body_prefix "接入层 /healthz 的正文（应以 $WANT_INGRESS_HEALTH 开头，最后的数字会变）" \
    "$base/healthz" "$WANT_INGRESS_HEALTH" 3 || true
  probe="$(webhook_probe "$base/webhook/atomgit")"
  if [ "$probe" = "$WANT_DENIED" ]; then
    pass "不带验签头的 POST /webhook/atomgit 被接入层拒绝：$WANT_DENIED"
  else
    fail "不带验签头的 POST /webhook/atomgit 得到「$probe」，应为「$WANT_DENIED」"
  fi
  probe="$(webhook_probe "$base/webhook/github")"
  case "$probe" in
    403*) info "不带验签头的 POST /webhook/github 得到 403：GitHub 来源已启用" ;;
    404*) info "不带验签头的 POST /webhook/github 得到 404：GitHub 来源没有启用" ;;
    *) fail "不带验签头的 POST /webhook/github 得到「$probe」，应为 403 或 404" ;;
  esac
  code="$(http_status "$base/v1/runs")"
  if [ "$code" = 401 ]; then pass "不带令牌读接入层的管理接口 /v1/runs 被拒绝：401"; else fail "不带令牌读接入层的 /v1/runs 得到 $code（应为 401）"; fi
  tok="$(control_service_token ingress)" || tok=""
  if [ -z "$tok" ]; then
    fail "控制面环境文件里没有名为 ingress 的服务令牌，接入层调用控制面会失败"
  else
    got="$(authed_runs "$tok")"
    code="${got%% *}"; body="${got#* }"
    if [ "$code" = 200 ] && [[ "$body" == '{"items":['* ]]; then
      pass "用接入层的令牌读接入层的 /v1/runs：200，正文以 {\"items\":[ 开头"
    else
      fail "用接入层的令牌读接入层的 /v1/runs 得到状态码 $code、正文「$body」（应为 200，正文以 {\"items\":[ 开头）"
    fi
  fi
  selfcheck "接入层配置自检" "$PROD_INGRESS_USER" "$PROD_INGRESS_ENV" "配置可用：env=prod forge=atomgit listen=127.0.0.1:$PROD_INGRESS_PORT" ingress --check
  if [ -d "$PROD_INGRESS_STATE" ]; then
    mb="$(du -sm -- "$PROD_INGRESS_STATE" 2>/dev/null | cut -f1)"
    info "接入层状态目录 $PROD_INGRESS_STATE 占用 ${mb:-?} MB（其中有源码包缓存，上限见环境文件里的 OHPCD_WEBHOOK_ARCHIVE_CACHE_MAX_MB）"
  fi
}

# ── 3. 验收器 ────────────────────────────────────────────────────
verifier_checks() {
  local priv
  sec "验收器"
  chk_unit "$PROD_VERIFIER_UNIT"
  selfcheck "验收器配置自检" "$PROD_CONTROL_USER" "$PROD_VERIFIER_ENV" "" verifier --dry-run
  priv="$(pg_sql "select has_table_privilege('$PROD_VERIFIER_DB_ROLE', 'tasks', 'SELECT'), has_table_privilege('$PROD_VERIFIER_DB_ROLE', 'tasks', 'UPDATE'), has_table_privilege('$PROD_VERIFIER_DB_ROLE', 'verifications', 'INSERT')" 2>/dev/null || true)"
  if [ "$priv" = "t|f|t" ]; then
    pass "验收器连库用的角色 $PROD_VERIFIER_DB_ROLE：能读 tasks，不能改 tasks，能写 verifications"
  else
    fail "角色 $PROD_VERIFIER_DB_ROLE 的权限不对：读 tasks、改 tasks、写 verifications = ${priv:-查不出来}（应为 t|f|t）"
  fi
  # 连库地址的写法见 prod_common.sh 的 db_dsn：<方案>://<角色>:<口令>@<主机>:<端口>/<库>…。角色前面是「方案://」，
  # 所以要从中间匹配
  case "$(env_get "$PROD_VERIFIER_ENV" OHPCD_CONTROL_DB_URL)" in
    *'://'$PROD_VERIFIER_DB_ROLE':'*) pass "验收器环境文件里的连接地址用的是 $PROD_VERIFIER_DB_ROLE 角色" ;;
    *) fail "验收器环境文件里的 OHPCD_CONTROL_DB_URL 用的不是 $PROD_VERIFIER_DB_ROLE 角色" ;;
  esac
}

# ── 4. 环境文件 ──────────────────────────────────────────────────
env_checks() {
  sec "环境文件（只列键名）"
  chk_env "$PROD_CONTROL_ENV" "$PROD_CONTROL_USER" OHPCD_CONTROL_APPROVER_USERNAMES OHPCD_CONTROL_WEBHOOK_BASE_URL
  chk_env "$PROD_INGRESS_ENV" "$PROD_INGRESS_USER" OHPCD_WEBHOOK_ATOMGIT_TOKEN OHPCD_WEBHOOK_GITHUB_TOKEN OHPCD_WEBHOOK_SOURCES OHPCD_WEBHOOK_PUBLIC_BASE_URL
  chk_env "$PROD_VERIFIER_ENV" "$PROD_CONTROL_USER" OHPCD_CONTROL_APPROVER_USERNAMES OHPCD_CONTROL_WEBHOOK_BASE_URL
  env_is "$PROD_CONTROL_ENV" OHPCD_CONTROL_ENV prod
  env_is "$PROD_CONTROL_ENV" OHPCD_CONTROL_PORT "$PROD_CONTROL_PORT"
  env_is "$PROD_CONTROL_ENV" OHPCD_CONTROL_LOOPS_ENABLED true
  env_is "$PROD_INGRESS_ENV" OHPCD_WEBHOOK_ENV prod
  env_is "$PROD_INGRESS_ENV" OHPCD_WEBHOOK_FORGE_MODE atomgit
  env_is "$PROD_INGRESS_ENV" OHPCD_WEBHOOK_HOST 127.0.0.1
  env_is "$PROD_INGRESS_ENV" OHPCD_WEBHOOK_PORT "$PROD_INGRESS_PORT"
  if grep -q -E -e '^OHPCD_DOCS_ENABLED=' -- "$PROD_CONTROL_ENV" 2>/dev/null; then
    fail "$PROD_CONTROL_ENV 里设置了 OHPCD_DOCS_ENABLED：生产上不应开启接口文档"
  else
    pass "$PROD_CONTROL_ENV 里没有设置 OHPCD_DOCS_ENABLED"
  fi
}

# ── 5. 经 nginx 的入口 ───────────────────────────────────────────
nginx_checks() {
  local base="http://127.0.0.1" probe code body now
  sec "经 nginx 的入口（$base）"
  if port_in_use 80; then pass "80 端口上有监听：$(listener_name 80)"; else fail "80 端口上没有监听：nginx 没有在运行"; return 0; fi
  if [ -f "$PROD_NGINX_SITE" ] && grep -q -F -- "$PROD_NGINX_INCLUDE" "$PROD_NGINX_SITE"; then
    pass "站点文件里有新链路的转发规则（include $PROD_NGINX_SNIPPET）"
  else
    fail "站点文件里没有新链路的转发规则（要加入：bash prod_cutover_nginx.sh add-routes）"
  fi
  if [ -f "$PROD_NGINX_SNIPPET" ]; then pass "规则文件 $PROD_NGINX_SNIPPET 存在"; else fail "规则文件 $PROD_NGINX_SNIPPET 不存在"; fi
  probe="$(webhook_probe "$base/webhook/atomgit")"
  if [ "$probe" = "$WANT_DENIED" ]; then
    pass "经 nginx 的 POST /webhook/atomgit 到了新链路的接入层：$WANT_DENIED"
  else
    fail "经 nginx 的 POST /webhook/atomgit 得到「$probe」，应为「$WANT_DENIED」（没有到接入层，或者被别的规则拦下了）"
  fi
  probe="$(webhook_probe "$base/webhook/github")"
  case "$probe" in
    403*) pass "经 nginx 的 POST /webhook/github 到了新链路的接入层：403" ;;
    404*) info "经 nginx 的 POST /webhook/github 得到 404：GitHub 来源没有启用" ;;
    *) fail "经 nginx 的 POST /webhook/github 得到「$probe」，应为 403 或 404" ;;
  esac
  code="$(http_status "$base/runner-api/v1/healthz")"
  body="$(http_body "$base/runner-api/v1/healthz")"
  if [ "$code" = 200 ] && [ "$body" = "$PROD_WANT_HEALTH" ]; then
    pass "经 nginx 的 GET /runner-api/v1/healthz 到了新链路的控制面（正文 $PROD_WANT_HEALTH）"
  else
    fail "经 nginx 的 GET /runner-api/v1/healthz 得到 $code、正文「${body:-（空）}」（应为 200 与控制面的探针正文）"
  fi
  code="$(http_status -X POST -H 'Content-Type: application/json' --data '{}' "$base/runner-api/v1/runners/register")"
  case "$code" in
    404|502|503|504|000) fail "经 nginx 的 POST /runner-api/v1/runners/register 得到 $code：没有到控制面" ;;
    *) pass "经 nginx 的 POST /runner-api/v1/runners/register（不带凭据）得到 $code：到了控制面，并被拒绝" ;;
  esac
  now="$(nginx_webhook_pass "$PROD_NGINX_SITE")"
  case "$now" in
    proxy_pass\ http://127.0.0.1:$PROD_INGRESS_PORT/webhook/atomgit)
      probe="$(webhook_probe "$base/webhook")"
      if [ "$probe" = "$WANT_DENIED" ]; then pass "POST /webhook（旧链路原来的入口）现在到了新链路的接入层：切换已完成"; else fail "站点文件里 POST /webhook 已指向新链路，但请求得到「$probe」"; fi ;;
    '') info "POST /webhook：站点文件里找不到「location = /webhook」里的 proxy_pass，需要人工确认" ;;
    *) info "POST /webhook 仍转给：$now（不是新链路；webhook 入口还没有切换）" ;;
  esac
}

# ── 6. 门户 ──────────────────────────────────────────────────────
portal_checks() {
  local u="${PORTAL%/}" body code cnt
  local insecure=()
  [ "${PROD_CURL_INSECURE:-0}" = 1 ] && insecure=(-k)
  sec "门户（$u）"
  body="$(curl -s --max-time 30 "${insecure[@]}" "$u/login" 2>/dev/null || true)"
  case "$body" in
    *'<html'*|*'<!DOCTYPE'*|*'<!doctype'*) ;;
    *) fail "读取 $u/login 没有得到网页（得到 ${#body} 字节）"; return 0 ;;
  esac
  cnt="$(printf '%s' "$body" | grep -c -F -- '测试环境身份' || true)"
  if [ "$cnt" = 0 ]; then
    pass "门户的 /login 页面里没有「测试环境身份」入口"
  else
    fail "门户的 /login 页面里有「测试环境身份」入口（$cnt 处）：这是带测试登录的构建，不能用于生产"
  fi
  code="$(http_status -X POST -H 'Content-Type: application/json' --data '{}' "${insecure[@]}" "$u/api/auth/dev-login")"
  if [ "$code" = 404 ]; then
    pass "门户的 POST /api/auth/dev-login 得到 404：测试登录接口不存在"
  else
    fail "门户的 POST /api/auth/dev-login 得到 $code（应为 404）"
  fi
  code="$(http_status "${insecure[@]}" "$u/control-api/healthz")"
  body="$(curl -s --max-time 30 "${insecure[@]}" "$u/control-api/healthz" 2>/dev/null || true)"
  if [ "$code" = 200 ] && [ "$body" = "$PROD_WANT_HEALTH" ]; then
    pass "门户把 /control-api/healthz 转给了控制面（正文 $PROD_WANT_HEALTH）"
  else
    fail "门户的 /control-api/healthz 得到 $code、正文「${body:-（空）}」（应为 200 与控制面的探针正文）"
  fi
  code="$(http_status -X POST -H 'Content-Type: application/json' --data '{}' "${insecure[@]}" "$u/control-api/runners/register")"
  if [ "$code" = 404 ]; then
    info "门户的 POST /control-api/runners/register 得到 404：这个门户构建里有 /control-api 的转发白名单"
  else
    info "门户的 POST /control-api/runners/register 得到 $code：这个门户构建里可能没有 /control-api 的转发白名单（上线方案第 9 节的未决事项）"
  fi
}

# ── 7. 受保护文件与 md5 基线 ─────────────────────────────────────
baseline_checks() {
  local dir="$BASELINE" list="$BASELINE/baseline-files.txt" before="$BASELINE/md5-before.txt" cur d other f
  local -a files=()
  sec "受保护文件与 md5 基线比对（$dir）"
  if [ ! -f "$list" ] || [ ! -f "$before" ]; then
    fail "备份目录 $dir 里没有 md5 基线（应有 baseline-files.txt 与 md5-before.txt；它们由 prod_preflight.sh --apply 生成）"
    return 0
  fi
  mapfile -t files < "$list"   # 名单读进数组再逐个展开：路径里即使有空格也不会被拆开
  cur="$(manifest_lines "${files[@]}")"
  if [ "$cur" = "$(cat -- "$before")" ]; then
    pass "受保护文件与基线一致（$(wc -l < "$list") 个文件）"
  else
    d="$(diff -u -- "$before" <(printf '%s\n' "$cur") || true)"
    other=""
    for f in $(printf '%s\n' "$d" | grep -E -e '^[-+][0-9a-f]{32}' | cut -d' ' -f3-); do
      case " $PORTAL_BUILD_MARKERS " in *" $f "*) ;; *) other="$other $f" ;; esac
    done
    if [ -z "$other" ]; then
      info "受保护文件里只有门户构建的标记文件变了（门户换了构建，属预期）：$PORTAL_BUILD_MARKERS"
    else
      fail "受保护文件里有的文件与基线不一致（- 基线，+ 现在）：$other"
    fi
    printf '%s\n' "$d" | sed 's/^/      /'
  fi
  if [ "$PROD_DRY_RUN" = 0 ]; then
    backup_begin
    printf '%s\n' "$cur" > "$PROD_RUN_DIR/md5-after-$LABEL.txt"
    printf '%s\n' "${d:-与基线一致}" > "$PROD_RUN_DIR/md5-vs-$LABEL.diff"
    info "已保存：$PROD_RUN_DIR/md5-after-$LABEL.txt、$PROD_RUN_DIR/md5-vs-$LABEL.diff"
  fi
}

# ── 主流程 ───────────────────────────────────────────────────────
if [ "$PROD_DRY_RUN" = 1 ]; then
  log "模式：核对（脚本自己不写任何文件；会运行三个配置自检，见文件头的说明）。要把核对时的 md5 清单存档，加 --apply --label <说明>。"
else
  log "模式：核对，并在备份目录里存一份 md5 清单（--apply）。"
fi
case "$LABEL" in
  *[!A-Za-z0-9_-]*) die "--label 只能用字母、数字、下划线、连字符" ;;
esac
need_root
need_cmds ss curl sha256sum md5sum systemctl runuser psql stat
[ -x "$PROD_BIN" ] || die "找不到 $PROD_BIN：新链路还没有安装，没有可核对的东西"

control_checks
ingress_checks
verifier_checks
env_checks
if [ "$VIA_NGINX" = 1 ]; then nginx_checks; fi
if [ -n "$PORTAL" ]; then portal_checks; fi
if [ -n "$BASELINE" ]; then baseline_checks; fi

sec "旧链路的端口（只记录）"
for p in 8098 8095 8010 3000 9988; do
  if port_in_use "$p"; then info "端口 $p：$(listener_name "$p")"; else info "端口 $p：空闲"; fi
done

if [ "$NFAIL" = 0 ]; then
  log "核对结果：通过 $NPASS 项，没有未通过的项，记录 $NINFO 项。"
  exit 0
fi
log "核对结果：通过 $NPASS 项，未过 $NFAIL 项，记录 $NINFO 项。"
die "有 $NFAIL 项没有通过：先弄清原因，再继续下一步。"
