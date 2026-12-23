#!/usr/bin/env bash
# prod_install_ingress.sh —— 在生产上首次安装持续集成新链路的接入层（ohpcd-scheduler ingress，监听 127.0.0.1:8093）。
# 接入层就是 webhook 引擎：接收代码平台的 webhook、验签、把事件翻译成统一格式，再交给控制面。
#
# 用法（以 root 运行；先装好控制面）：
#   bash prod_install_ingress.sh --sha256 <二进制的 sha256> --version <版本号> --answers <填值文件>
#       默认演练（只检查、只打印）；加 --apply 才真正安装。
#   bash prod_install_ingress.sh --cleanup-incomplete [--apply]
#       清理「上一次没有完成的安装」留下的东西：服务用户 ohpcdwh 与状态目录 /var/lib/ohpcd-webhook。
#       不带 --apply 只打印将要删除的内容，什么都不动；带 --apply 才删除（删除之前把库文件 engine.db 等复制进
#       本次运行的备份目录，库里的数据不会丢）。清理之后就可以重新安装。
#
# 接入层与控制面共用同一个二进制文件（/opt/ohpcd-scheduler/bin/ohpcd-scheduler，装控制面时已经放好），
# 所以这里不上传文件。--sha256 与 --version 用来确认服务器上这份就是要装的那一份，对不上就拒绝安装。
#
# --apply 依次做：
#   1. 执行前检查：控制面在运行且探针正文正确；8093 端口空闲；二进制的哈希与版本对得上；接入层确实还没有装过
#      （系统单元、环境文件、服务用户都不存在）；填值文件齐全。没有通过时不改动任何东西。
#   2. 建服务用户 ohpcdwh 与状态目录 /var/lib/ohpcd-webhook。
#   3. 写环境文件 /etc/ohpcd-scheduler/ingress.env（root:ohpcdwh，0640）。接入层调用控制面用的令牌，取的是控制面
#      环境文件里服务令牌表中名为 ingress 的那一枚；与代码平台有关的值来自填值文件。
#   4. 装系统单元 ohpcd-scheduler-ingress.service。
#   5. 以服务用户的身份做启动自检（ingress --check），再启动服务并设为开机自启。这时 nginx 里还没有转发规则，
#      代码平台的 webhook 到不了它。
#   6. 内容级核对：/healthz 的正文、8093 上监听的是 ohpcd-scheduler、不带验签头的 webhook 被拒绝（403）、
#      带令牌能读到接入层的管理接口（只看正文的开头）。最后保存 md5 清单。
#   第 2 步之后任何一步没有通过：自动停掉并撤下系统单元与环境文件，以非 0 退出。服务用户与状态目录保留
#      （状态目录里可能有库文件，不由脚本自动丢弃）：弄清原因后用 --cleanup-incomplete 清理，再重新运行。
#
# 填值文件：root 专属的文本文件（权限 600 或 640），每行一个 KEY=value，值不加引号、不含空格，# 开头是注释。
# 本脚本只认下面这些键：
#   必填  OHPCD_WEBHOOK_WEBHOOK_SECRET        代码平台回调时用来验签的密钥，要与仓库 webhook 设置里填的一致
#                                            （可以有多枚，逗号分隔，每枚不少于 16 字节）
#   选填  OHPCD_WEBHOOK_ATOMGIT_TOKEN         AtomGit 平台的访问令牌（取工作流文件、取源码包时用；不少于 16 字节）
#         OHPCD_WEBHOOK_GITHUB_TOKEN          GitHub 的平台级访问令牌，只是兜底（不少于 16 字节）：接入层先用仓库自己的令牌。
#                                            设置了它，或者在 OHPCD_WEBHOOK_SOURCES 里写了 github，GitHub 这个来源才启用
#         OHPCD_WEBHOOK_SOURCES               启用哪些来源，逗号分隔，只能是 atomgit、github；不给就按有没有令牌决定
#         OHPCD_WEBHOOK_PUBLIC_BASE_URL       对外的接入层地址（https://…）
#         OHPCD_WEBHOOK_ARCHIVE_CACHE_MAX_MB  源码包缓存的上限（MB）；不给用 1024（程序的缺省值是 2048）
# 脚本不打印填值文件与环境文件里的任何值。
# 演练时可以不带 --answers：这时跳过对填值文件的检查，必填的验签密钥用占位值把后面的步骤走完（演练不写出任何文件），
# 正式执行时必须提供。
#
# 风险：会在生产上新建系统用户、目录、环境文件和系统服务。
#       第一次用于生产之前先不带 --apply 演练一次。
#       带 --apply 的演练只能在一次性的虚拟机里做：测试机上的数据库角色、服务用户与状态目录和生产同名。

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prod_common.sh"

SHA="" VER="" ANSWERS="" CLEANUP=0
if ! prod_parse_flags "$@"; then prod_usage; exit 0; fi
i=0
while [ "$i" -lt "${#PROD_REST[@]}" ]; do
  a="${PROD_REST[$i]}"
  case "$a" in
    --cleanup-incomplete) CLEANUP=1; i=$((i + 1)) ;;
    --sha256|--version|--answers)
      val="${PROD_REST[$((i + 1))]:?$a 后面要跟一个值}"
      case "$a" in
        --sha256) SHA="$val" ;;
        --version) VER="$val" ;;
        --answers) ANSWERS="$val" ;;
      esac
      i=$((i + 2)) ;;
    *) die "不认识的参数：$a（--help 看用法）" ;;
  esac
done

set -euo pipefail

ANSWER_KEYS="OHPCD_WEBHOOK_WEBHOOK_SECRET OHPCD_WEBHOOK_ATOMGIT_TOKEN OHPCD_WEBHOOK_GITHUB_TOKEN OHPCD_WEBHOOK_SOURCES OHPCD_WEBHOOK_PUBLIC_BASE_URL OHPCD_WEBHOOK_ARCHIVE_CACHE_MAX_MB"
ANSWER_REQUIRED="OHPCD_WEBHOOK_WEBHOOK_SECRET"
WANT_HEALTH='{"ok":true,"forge":"atomgit","pending_deliveries":0}'
WANT_RUNS_PREFIX='{"items":['   # 带令牌读 /v1/runs：只看正文的开头（与 prod_verify.sh 一致）。库里已经有运行记录时正文会多出内容
INGRESS_TOKEN=""        # 接入层调用控制面的令牌：只在内存与环境文件里，不输出
DONE_USER=0 DONE_ENV=0 DONE_UNIT=0   # 这次运行已经做成的事（回退与结尾的提示按它们决定做什么、说什么）

# answer <键名>：填值文件里这个键的值。只能用在命令替换或赋值里，不得回显。
# 演练且没有给填值文件时，必填项给一个占位值：演练要用它把后面的步骤走完。占位值不会落盘（演练不写文件）。
answer() {
  if [ -z "$ANSWERS" ]; then
    if [ "$PROD_DRY_RUN" = 1 ] && [ "$1" = "$ANSWER_REQUIRED" ]; then printf '<演练占位值>'; fi
    return 0
  fi
  env_get "$ANSWERS" "$1"
}

# load_answers：填值文件的权限、键名、必填项与取值形状。只报键名，不报值。
load_answers() {
  local k v p s perms bad=""
  if [ -z "$ANSWERS" ]; then
    [ "$PROD_DRY_RUN" = 1 ] || die "没有给 --answers：webhook 验签密钥必须由人提供（--help 看填值文件的写法）"
    note "演练：没有给 --answers，跳过对填值文件的检查；必填的 $ANSWER_REQUIRED 用占位值把后面的步骤走完。正式执行时必须提供"
    return 0
  fi
  [ -f "$ANSWERS" ] || die "找不到填值文件 $ANSWERS"
  perms="$(stat -c %a -- "$ANSWERS")"
  case "$perms" in
    600|640|400) ;;
    *) die "填值文件 $ANSWERS 的权限是 $perms。里面有密钥，要求是 600 或 640" ;;
  esac
  for k in $(env_keys "$ANSWERS"); do
    case " $ANSWER_KEYS " in
      *" $k "*) ;;
      *) bad="$bad $k" ;;
    esac
  done
  [ -z "$bad" ] || die "填值文件里有本脚本不认识的键：$bad（认的键见文件头）"
  for k in $ANSWER_KEYS; do
    v="$(answer "$k")"
    [ -z "$v" ] && continue
    value_is_plain "$v" || die "填值文件里 $k 的值不能含空格或引号"
  done
  v="$(answer OHPCD_WEBHOOK_WEBHOOK_SECRET)"
  [ -n "$v" ] || die "填值文件里缺少必填项 OHPCD_WEBHOOK_WEBHOOK_SECRET"
  IFS=',' read -r -a parts <<< "$v"
  for p in "${parts[@]}"; do
    [ "${#p}" -ge 16 ] || die "OHPCD_WEBHOOK_WEBHOOK_SECRET 里有一枚少于 16 字节"
  done
  for k in OHPCD_WEBHOOK_ATOMGIT_TOKEN OHPCD_WEBHOOK_GITHUB_TOKEN; do
    v="$(answer "$k")"
    [ -z "$v" ] || [ "${#v}" -ge 16 ] || die "填值文件里 $k 少于 16 字节"
  done
  v="$(answer OHPCD_WEBHOOK_SOURCES)"
  if [ -n "$v" ]; then
    for s in $(printf '%s' "$v" | tr ',' ' '); do
      case "$s" in
        atomgit|github) ;;
        *) die "OHPCD_WEBHOOK_SOURCES 里只能写 atomgit、github" ;;
      esac
    done
  fi
  v="$(answer OHPCD_WEBHOOK_ARCHIVE_CACHE_MAX_MB)"
  [ -z "$v" ] || [[ "$v" =~ ^[0-9]+$ ]] || die "OHPCD_WEBHOOK_ARCHIVE_CACHE_MAX_MB 要是整数"
  note "填值文件：必填项齐全；给出的键：$(env_keys "$ANSWERS" | tr '\n' ' ')"
}

# check_prerequisites：控制面、端口、二进制、是否已装过。
check_prerequisites() {
  if [ "$(http_body "http://127.0.0.1:$PROD_CONTROL_PORT/healthz")" != "$PROD_WANT_HEALTH" ]; then
    die "控制面没有在运行，或者它的 /healthz 正文不对。先用 prod_install_control.sh 装好（或修好）控制面"
  fi
  note "[通过] 控制面在运行（/healthz 正文正确）"
  if port_in_use "$PROD_INGRESS_PORT"; then
    die "端口 $PROD_INGRESS_PORT 已经被占用（进程：$(listener_name "$PROD_INGRESS_PORT")）。接入层要用这个端口，先查清是谁"
  fi
  note "[通过] 端口 $PROD_INGRESS_PORT 空闲"
  local bad=0
  [ ! -e "$PROD_UNIT_DIR/$PROD_INGRESS_UNIT" ] || { warn "系统单元 $PROD_INGRESS_UNIT 已经存在"; bad=1; }
  [ ! -e "$PROD_INGRESS_ENV" ] || { warn "环境文件 $PROD_INGRESS_ENV 已经存在"; bad=1; }
  id "$PROD_INGRESS_USER" >/dev/null 2>&1 && { warn "系统用户 $PROD_INGRESS_USER 已经存在"; bad=1; } || true
  [ "$bad" = 0 ] || die "接入层已经装过（或上次安装没有完成），这不是首次安装。升级用 prod_upgrade_control.sh。如果是上次安装没有完成：先运行 bash prod_install_ingress.sh --cleanup-incomplete 看一遍将要删除的内容，确认后加 --apply 清理，再重新运行本脚本"
  [ -r "$PROD_CONTROL_ENV" ] || die "读不到控制面的环境文件 $PROD_CONTROL_ENV"
  INGRESS_TOKEN="$(control_service_token ingress)" || true
  [ "${#INGRESS_TOKEN}" -ge 32 ] || die "控制面环境文件里没有名为 ingress 的服务令牌，或者它短于 32 字节。先用 prod_install_control.sh 重新核对控制面的配置"
  note "[通过] 控制面环境文件里有接入层用的服务令牌（不输出）"
  local avail
  avail="$(free_mb /var)"
  [ "$avail" -ge "$PROD_MIN_FREE_MB" ] || die "/var 所在文件系统可用 ${avail} MB，不足 ${PROD_MIN_FREE_MB} MB"
}

# render_env：环境文件的内容，写到标准输出。里面有密钥，只能交给 write_env_file，不能打印。
render_env() {
  local secret atomgit_tok github_tok sources public cache
  secret="$(answer OHPCD_WEBHOOK_WEBHOOK_SECRET)"
  atomgit_tok="$(answer OHPCD_WEBHOOK_ATOMGIT_TOKEN)"
  github_tok="$(answer OHPCD_WEBHOOK_GITHUB_TOKEN)"
  sources="$(answer OHPCD_WEBHOOK_SOURCES)"
  public="$(answer OHPCD_WEBHOOK_PUBLIC_BASE_URL)"
  cache="$(answer OHPCD_WEBHOOK_ARCHIVE_CACHE_MAX_MB)"
  [ -n "$cache" ] || cache=1024
  cat <<EOF
OHPCD_WEBHOOK_ENV=prod
OHPCD_WEBHOOK_HOST=127.0.0.1
OHPCD_WEBHOOK_PORT=$PROD_INGRESS_PORT
OHPCD_WEBHOOK_DB_PATH=$PROD_INGRESS_STATE/engine.db
OHPCD_WEBHOOK_LOG_LEVEL=INFO
OHPCD_WEBHOOK_CONTROL_BASE_URL=http://127.0.0.1:$PROD_CONTROL_PORT
OHPCD_WEBHOOK_CONTROL_TOKEN=$INGRESS_TOKEN
OHPCD_WEBHOOK_REPO_PROVIDER=atomgit
OHPCD_WEBHOOK_FORGE_MODE=atomgit
OHPCD_WEBHOOK_WEBHOOK_SECRET=$secret
OHPCD_WEBHOOK_ARCHIVE_CACHE_MAX_MB=$cache
EOF
  [ -z "$atomgit_tok" ] || printf 'OHPCD_WEBHOOK_ATOMGIT_TOKEN=%s\n' "$atomgit_tok"
  [ -z "$github_tok" ] || printf 'OHPCD_WEBHOOK_GITHUB_TOKEN=%s\n' "$github_tok"
  [ -z "$sources" ] || printf 'OHPCD_WEBHOOK_SOURCES=%s\n' "$sources"
  [ -z "$public" ] || printf 'OHPCD_WEBHOOK_PUBLIC_BASE_URL=%s\n' "$public"
  return 0
}

render_unit() {
  cat <<EOF
[Unit]
Description=OHPCD CI webhook ingress (ohpcd-scheduler ingress)
After=network-online.target $PROD_CONTROL_UNIT
Wants=network-online.target $PROD_CONTROL_UNIT

[Service]
Type=exec
User=$PROD_INGRESS_USER
Group=$PROD_INGRESS_USER
WorkingDirectory=$PROD_APP_DIR
EnvironmentFile=$PROD_INGRESS_ENV
ExecStart=$PROD_BIN ingress
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=true
LockPersonality=true
MemoryDenyWriteExecute=true
ReadOnlyPaths=$PROD_APP_DIR
StateDirectory=ohpcd-webhook
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
}

self_check() {
  local out
  out="$(svc_exec "$PROD_INGRESS_USER" "$PROD_INGRESS_ENV" ingress --check)" \
    || { printf '%s\n' "$out" >&2; return 1; }
  printf '%s' "$out" | grep -q -F -- "配置可用：env=prod forge=atomgit listen=127.0.0.1:$PROD_INGRESS_PORT db=$PROD_INGRESS_STATE/engine.db" \
    || { printf '%s\n' "$out" >&2; return 1; }
  note "启动自检：$out"
}

# authed_runs <令牌>：带令牌读接入层的管理接口 GET /v1/runs，输出「状态码 正文」。令牌经标准输入交给 curl，不进命令行。
authed_runs() {
  local out
  out="$(printf 'Authorization: Bearer %s\n' "$1" | curl -s --max-time 10 -H @- -w '\n%{http_code}' \
          "http://127.0.0.1:$PROD_INGRESS_PORT/v1/runs" 2>/dev/null || true)" || true
  printf '%s' "$out" | awk 'NR == 1 { body = $0 } NR == 2 { code = $0 } END { printf "%s %s", code, body }'
}

verify_running() {
  local base="http://127.0.0.1:$PROD_INGRESS_PORT" who probe got code body rc=0
  expect_body "接入层 /healthz 正文" "$base/healthz" "$WANT_HEALTH" 40 || rc=1
  who="$(listener_name "$PROD_INGRESS_PORT")"
  case "$who" in
    ohpcd-scheduler*) note "[通过] $PROD_INGRESS_PORT 端口上监听的是 ohpcd-scheduler" ;;
    *) warn "[未过] $PROD_INGRESS_PORT 端口上监听的是「${who:-（没有进程）}」，应为 ohpcd-scheduler"; rc=1 ;;
  esac
  if unit_active "$PROD_INGRESS_UNIT" && unit_enabled "$PROD_INGRESS_UNIT"; then
    note "[通过] $PROD_INGRESS_UNIT 在运行，已设为开机自启"
  else
    warn "[未过] $PROD_INGRESS_UNIT 没有在运行或没有设为开机自启"; rc=1
  fi
  probe="$(webhook_probe "$base/webhook/atomgit")"
  if [ "$probe" = "403 $PROD_WANT_WEBHOOK_DENIED" ]; then
    note "[通过] 不带验签头的 POST /webhook/atomgit 被拒绝：403"
  else
    warn "[未过] 不带验签头的 POST /webhook/atomgit 得到「$probe」，应为「403 $PROD_WANT_WEBHOOK_DENIED」"; rc=1
  fi
  probe="$(webhook_probe "$base/webhook/github")"
  case "$probe" in
    403*) note "[记录] 不带验签头的 POST /webhook/github 得到 403：GitHub 来源已启用" ;;
    404*) note "[记录] 不带验签头的 POST /webhook/github 得到 404：GitHub 来源没有启用（没有给 GitHub 令牌）" ;;
    *) warn "[未过] 不带验签头的 POST /webhook/github 得到「$probe」，应为 403 或 404"; rc=1 ;;
  esac
  # 只看正文的开头，不要求恰好是空表：状态目录如果是沿用的，库里有运行记录，正文会在 [ 后面多出内容
  got="$(authed_runs "$INGRESS_TOKEN")"
  code="${got%% *}"; body="${got#* }"
  if [ "$code" = 200 ] && [[ "$body" == "$WANT_RUNS_PREFIX"* ]]; then
    note "[通过] 带令牌读接入层的 /v1/runs：200，正文以 $WANT_RUNS_PREFIX 开头"
  else
    warn "[未过] 带令牌读接入层的 /v1/runs 得到状态码 $code、正文「$body」（应为 200，正文以 $WANT_RUNS_PREFIX 开头）"
    rc=1
  fi
  if [ "$(http_status "$base/v1/runs")" = 401 ]; then
    note "[通过] 不带令牌读接入层的 /v1/runs 被拒绝：401"
  else
    warn "[未过] 不带令牌读接入层的 /v1/runs 得到 $(http_status "$base/v1/runs")，应为 401"; rc=1
  fi
  return "$rc"
}

# withdraw_unit_env <目标目录>：把接入层的系统单元与环境文件撤走（停掉服务、取消开机自启，文件移进目标目录）。
# 自动回退与 --cleanup-incomplete 共用这一段。文件不在就跳过。
withdraw_unit_env() {
  local d="$1"
  if [ -e "$PROD_UNIT_DIR/$PROD_INGRESS_UNIT" ]; then
    systemctl disable --now "$PROD_INGRESS_UNIT" 2>/dev/null
    mv -f -- "$PROD_UNIT_DIR/$PROD_INGRESS_UNIT" "$d/"
    systemctl daemon-reload 2>/dev/null
    echo "   已停止并撤下系统单元 $PROD_INGRESS_UNIT（文件移到 $d）" >&2
  fi
  if [ -e "$PROD_INGRESS_ENV" ]; then
    mv -f -- "$PROD_INGRESS_ENV" "$d/"
    echo "   已把环境文件移到 $d（root 专属，里面是密钥）" >&2
  fi
}

# rollback_install：失败后的自动回退。只撤这次装的东西；服务用户与状态目录保留——状态目录里可能有库文件，
# 接入层可能已经收到过真实的事件，库里的数据不能由脚本自动丢弃。重新安装之前怎么做，见结尾的提示。
rollback_install() {
  set +e
  trap - EXIT
  local d="$PROD_RUN_DIR/undo"
  install -d -m 0700 -o root -g root "$PROD_BACKUP_ROOT" "$PROD_RUN_DIR"
  install -d -m 0700 "$d"
  echo "!! 安装没有完成，正在回退……" >&2
  withdraw_unit_env "$d"
  if [ "$DONE_USER" = 1 ]; then
    echo "   保留、没有自动删除的东西：服务用户 $PROD_INGRESS_USER、目录 $PROD_INGRESS_STATE（里面可能有库文件）。" >&2
    echo "   弄清这次失败的原因之后，重新安装之前先清理它们：" >&2
    echo "     bash prod_install_ingress.sh --cleanup-incomplete            只看将要删除的内容" >&2
    echo "     bash prod_install_ingress.sh --cleanup-incomplete --apply    删除（库文件先复制进备份目录）" >&2
    echo "   然后用同样的参数重新运行本脚本。" >&2
  fi
  echo "   这次的备份目录：$PROD_RUN_DIR" >&2
  exit 1
}

# on_exit：正式执行中出了错，并且这次已经建了服务用户、写了环境文件或单元文件时，自动回退。
on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$PROD_DRY_RUN" = 0 ] && [ "$DONE_USER$DONE_ENV$DONE_UNIT" != "000" ]; then
    rollback_install
  fi
  return "$rc"
}

# ensure_user：建服务用户（不能登录，没有家目录）。执行前检查已经确认过没有同名的用户。
ensure_user() {
  run useradd --system --home-dir /nonexistent --shell /usr/sbin/nologin "$PROD_INGRESS_USER"
  [ "$PROD_DRY_RUN" = 1 ] || DONE_USER=1
}

# ── --cleanup-incomplete：清理上一次没有完成的安装 ─────────────────
# 清理的是「安装没有完成」留下的两样东西：服务用户 ohpcdwh 与状态目录 /var/lib/ohpcd-webhook。自动回退不删它们
# （见 rollback_install），由人看过将要删除的内容之后，带 --apply 来删。
# 删除之前把库文件（engine.db 与同目录的 -wal、-shm，如果有的话）复制进本次运行的备份目录，库里的数据不会丢。
# 不清理的情况：接入层服务在运行；有进程正以服务用户的身份运行；状态目录在、服务用户却不在
# （安装脚本是先建用户再建目录的，这样的目录不是安装脚本留下的）。
# 系统单元文件或环境文件还在（上次运行被强行中断，自动回退没有跑到）时，按自动回退的做法把它们移进备份目录。
cleanup_incomplete() {
  local pids="" have_user=0 have_dir=0 n=0 f d
  local -a dbfiles=()
  need_cmds install stat systemctl userdel ps find
  [ "$PROD_INGRESS_STATE" = /var/lib/ohpcd-webhook ] || die "内部错误：状态目录的路径不是预期的 /var/lib/ohpcd-webhook，不做清理"
  log "清理上一次没有完成的安装留下的东西（服务用户 $PROD_INGRESS_USER、状态目录 $PROD_INGRESS_STATE）"
  if unit_active "$PROD_INGRESS_UNIT"; then
    die "接入层服务 $PROD_INGRESS_UNIT 还在运行：这不是「安装没有完成」，不清理。先弄清它为什么在运行"
  fi
  pids="$(ps -eo user:32=,pid= 2>/dev/null | awk -v u="$PROD_INGRESS_USER" '$1 == u { print $2 }' | tr '\n' ' ')"
  pids="${pids% }"
  [ -z "$pids" ] || die "有进程正以 $PROD_INGRESS_USER 的身份运行（进程号：$pids）：先弄清是什么进程，不清理"
  if id "$PROD_INGRESS_USER" >/dev/null 2>&1; then have_user=1; fi
  if [ -e "$PROD_INGRESS_STATE" ]; then have_dir=1; fi
  if [ "$have_user$have_dir" = 00 ]; then
    log "没有需要清理的东西：系统用户 $PROD_INGRESS_USER 与目录 $PROD_INGRESS_STATE 都不存在，可以直接重新安装。"
    return 0
  fi
  if [ "$have_dir" = 1 ] && [ "$have_user" = 0 ]; then
    die "目录 $PROD_INGRESS_STATE 存在，但系统用户 $PROD_INGRESS_USER 不存在：安装脚本是先建用户再建目录的，这个目录不是安装脚本留下的，不清理。请人工确认它的来历"
  fi
  echo "将要处理的内容："
  echo "   删除系统用户 $PROD_INGRESS_USER：$(id "$PROD_INGRESS_USER" 2>/dev/null || true)"
  if [ "$have_dir" = 1 ]; then
    n="$(find "$PROD_INGRESS_STATE" -mindepth 1 2>/dev/null | wc -l)"
    echo "   删除目录 $PROD_INGRESS_STATE（$n 个条目，$(du -sh -- "$PROD_INGRESS_STATE" 2>/dev/null | cut -f1)），里面的内容："
    find "$PROD_INGRESS_STATE" -mindepth 1 -printf '      %M %u:%g %10s  %p\n' 2>/dev/null | head -n 50
    [ "$n" -le 50 ] || echo "      ……（共 $n 个条目，上面只列出前 50 个）"
  fi
  mapfile -t dbfiles < <(ingress_db_files)
  if [ "${#dbfiles[@]}" -gt 0 ]; then
    echo "   其中的库文件，删除之前先复制进备份目录（按原路径，root 专属）："
    for f in "${dbfiles[@]}"; do echo "      $f（$(stat -c %s -- "$f") 字节）"; done
  else
    echo "   状态目录里没有接入层的库文件（$PROD_INGRESS_DB）。"
  fi
  if [ -e "$PROD_UNIT_DIR/$PROD_INGRESS_UNIT" ] || [ -e "$PROD_INGRESS_ENV" ]; then
    echo "   系统单元文件或环境文件还在（上次运行的自动回退没有完成）：把它们移进本次运行的备份目录。"
  fi
  if [ "$PROD_DRY_RUN" = 1 ]; then
    log "演练结束：现在什么都没有删除。确认上面的内容无误后，用同样的参数加上 --apply 执行。"
    return 0
  fi

  prod_confirm_apply
  backup_begin
  d="$PROD_RUN_DIR/undo"
  install -d -m 0700 "$d"
  withdraw_unit_env "$d"
  if [ "${#dbfiles[@]}" -gt 0 ]; then
    backup_file "${dbfiles[@]}"
    for f in "${dbfiles[@]}"; do
      [ -f "$PROD_RUN_DIR/files$f" ] || die "库文件 $f 没有复制成功，停止清理（什么都没有删除；备份目录 $PROD_RUN_DIR）"
    done
    manifest_write "$PROD_RUN_DIR/md5-cleanup-ingress-db.txt" "${dbfiles[@]}"
    note "库文件已复制到 $PROD_RUN_DIR/files/ 下（按原路径）；md5 清单：$PROD_RUN_DIR/md5-cleanup-ingress-db.txt"
  fi
  rm -rf -- "$PROD_INGRESS_STATE"
  echo "   已删除目录 $PROD_INGRESS_STATE"
  userdel "$PROD_INGRESS_USER" || die "删除系统用户 $PROD_INGRESS_USER 没有成功（目录已经删除；可以手工执行 userdel $PROD_INGRESS_USER）"
  echo "   已删除系统用户 $PROD_INGRESS_USER"
  log "清理完成。现在可以重新安装接入层。"
  report_backups
}
trap on_exit EXIT

prod_mode_line
need_root
if [ "$CLEANUP" = 1 ]; then
  if [ -n "$SHA$VER$ANSWERS" ]; then note "清理模式不安装接入层：同时给出的 --sha256、--version、--answers 不起作用。"; fi
  cleanup_incomplete
  exit 0
fi
need_cmds ss curl sha256sum install stat systemctl useradd
[ -n "$SHA" ] && [ -n "$VER" ] || die "要用 --sha256、--version 指明服务器上应安装的那份二进制（--help 看用法）"
[[ "$SHA" =~ ^[0-9a-f]{64}$ ]] || die "--sha256 要是 64 位十六进制字符"
load_answers

log "1. 执行前检查（没有通过时不改动任何东西）"
check_prerequisites
check_binary "$PROD_BIN" "$SHA" "$VER" || die "服务器上的二进制与给出的哈希、版本不一致：先让控制面装上正确的那一份"
log "执行前检查通过。"
if [ "$PROD_DRY_RUN" = 1 ]; then INGRESS_TOKEN="演练占位"; fi

log "2. 用户与目录"
ensure_user
run install -d -m 0750 -o "$PROD_INGRESS_USER" -g "$PROD_INGRESS_USER" "$PROD_INGRESS_STATE"

log "3. 环境文件"
ENV_CONTENT="$(render_env)"
empty="$(env_empty_keys "$ENV_CONTENT" OHPCD_WEBHOOK_ATOMGIT_TOKEN OHPCD_WEBHOOK_GITHUB_TOKEN OHPCD_WEBHOOK_SOURCES OHPCD_WEBHOOK_PUBLIC_BASE_URL)"
[ -z "$empty" ] || die "拼出来的环境文件里有空的键：$empty"
if [ "$PROD_DRY_RUN" = 0 ]; then backup_begin; fi
printf '%s\n' "$ENV_CONTENT" | write_env_file "$PROD_INGRESS_ENV" "$PROD_INGRESS_USER"
DONE_ENV=1

log "4. 系统单元"
UNIT_CONTENT="$(render_unit)"
printf '%s\n' "$UNIT_CONTENT" | write_unit "$PROD_INGRESS_UNIT"
DONE_UNIT=1

if [ "$PROD_DRY_RUN" = 1 ]; then
  log "5. 自检与启动"
  printf '[演练] 以 %s 的身份运行 ohpcd-scheduler ingress --check\n' "$PROD_INGRESS_USER"
  printf '[演练] systemctl daemon-reload && systemctl enable --now %s\n' "$PROD_INGRESS_UNIT"
  log "6. 核对（正式执行时逐项做）"
  note "/healthz 正文应为 $WANT_HEALTH"
  note "$PROD_INGRESS_PORT 端口上监听的应是 ohpcd-scheduler；不带验签头的 POST /webhook/atomgit 应为 403"
  note "带令牌读 /v1/runs 应为 200，正文以 {\"items\":[ 开头；不带令牌读它应为 401"
  log "演练结束：没有改动任何东西。确认无误后，用同样的参数加上 --apply 执行。"
  exit 0
fi

log "5. 自检与启动"
self_check || die "启动自检没有通过"
run systemctl daemon-reload
run systemctl enable --now "$PROD_INGRESS_UNIT"
sleep 1

log "6. 内容级核对"
verify_running || die "启动之后的核对没有全部通过"

manifest_write "$PROD_RUN_DIR/md5-after.txt" "$PROD_BIN" "$PROD_UNIT_DIR/$PROD_INGRESS_UNIT" "$PROD_INGRESS_ENV"
log "接入层安装完成。"
note "服务：$PROD_INGRESS_UNIT（127.0.0.1:$PROD_INGRESS_PORT，用户 $PROD_INGRESS_USER，开机自启）"
note "环境文件：$PROD_INGRESS_ENV（root:$PROD_INGRESS_USER，0640）；键名：$(env_keys "$PROD_INGRESS_ENV" | tr '\n' ' ')"
note "md5 清单：$PROD_RUN_DIR/md5-after.txt"
note "下一步：bash prod_install_verifier.sh（验收器）。"
report_backups
