#!/usr/bin/env bash
# prod_install_control.sh —— 在生产上首次安装持续集成新链路的控制面（ohpcd-scheduler control，监听 127.0.0.1:8091）。
#
# 用法（在生产服务器上以 root 运行；先把二进制上传到服务器上的某个位置）：
#   bash prod_install_control.sh --bin <上传好的二进制> --sha256 <它的 sha256> --version <版本号> --answers <填值文件>
#       不带 --apply：只做执行前检查，并打印将要执行的动作（演练；这是默认行为）。
#       加 --apply：真正安装。
#
# --apply 依次做：
#   1. 执行前检查：二进制存在、是 x86-64 ELF、sha256 与版本号对得上；磁盘余量够；8091 端口空闲；
#      新链路确实还没有装过（系统单元、环境文件、二进制、数据库角色、数据库都不存在，服务用户 ohpcdctl 也不存在）；
#      填值文件里的必填项齐全。这些检查没有通过时不改动任何东西。
#   2. 建服务用户 ohpcdctl 与目录；把二进制放到 /opt/ohpcd-scheduler/bin/（放好后先核对哈希，再原子替换）。
#   3. 建数据库角色 ohpcd_control 与数据库 ohpcd_control。口令在服务器上随机生成：建角色的语句里不带口令，
#      口令用单独的一条语句设置，经标准输入交给 psql，不进命令行、不进输出。
#   4. 写环境文件 /etc/ohpcd-scheduler/control.env（root:ohpcdctl，0640）。与别的系统无关的密钥在服务器上生成；
#      与外部系统有关的值（门户登录密钥、管理员名单）来自 --answers 指定的填值文件。
#   5. 装系统单元 ohpcd-scheduler-control.service，并用 systemd-analyze 核对键名。
#   6. 以服务用户的身份跑迁移（control --migrate），再做启动自检（control --check）。
#   7. 启动服务并设为开机自启。这时 nginx 里还没有转发规则，从外部访问不到它。
#   8. 内容级核对：/healthz 与 /readyz 的正文、8091 上监听的是 ohpcd-scheduler、迁移的登记、接口文档页是关闭的、
#      不带凭据的请求被拒绝；最后保存这几个文件的 md5 清单。
#   第 2 步之后任何一步没有通过：自动停掉并撤下本次装的系统单元与环境文件（移进本次运行的备份目录）和二进制，
#   以非 0 退出。服务用户与目录、数据库角色、数据库会保留，脚本不自动删除它们；结尾会打印再次安装之前要做的事。
#
# 填值文件：root 专属的文本文件（权限 600 或 640），每行一个 KEY=value，值不加引号、不含空格，# 开头是注释。
# 本脚本只认下面这些键：
#   必填  OHPCD_CONTROL_PORTAL_JWT_SECRET             门户签发登录凭据用的密钥，要与生产网关用的一致（不少于 32 字节）
#         OHPCD_CONTROL_ADMIN_USERNAMES               管理员的登录名清单，逗号分隔
#         OHPCD_CONTROL_APPROVER_USERNAMES            审批人的登录名清单，逗号分隔
#         OHPCD_CONTROL_WEBHOOK_BASE_URL              对外的 webhook 地址前缀（https://…），仓库接入页用它拼出各仓库的地址
#         （后两个在程序里可以不设；这里要求给出，因为生产的环境文件不能让它们空着，第 4 步会核对）
#   选填  OHPCD_CONTROL_DEFAULT_TENANT_ID             默认租户的编号；不给就在服务器上生成一个
#         OHPCD_CONTROL_WORKER_TOKEN_MAX_LINEAGE_DAYS 工位令牌续期链的上限（天）；不给用 30
# 脚本不打印填值文件与环境文件里的任何值。
# 演练时可以不带 --answers：这时跳过对填值文件的检查，必填的几项用占位值把后面的步骤走完（演练不写出任何文件），
# 正式执行时必须提供。
#
# 风险：会在生产上新建系统用户、目录、数据库角色、数据库、环境文件和系统服务。
#       环境文件里的 OHPCD_CONTROL_CREDENTIAL_ENCRYPTION_KEY 是凭证库的主密钥：丢了它，已经加密的凭证就解不开。
#       请把 /etc/ohpcd-scheduler 整个目录另行保管一份；以后升级时不要重新生成它。
#       第一次用于生产之前先不带 --apply 演练一次。
#       带 --apply 的演练只能在一次性的虚拟机里做：测试机上的库名、数据库角色、服务用户与状态目录和生产同名。

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prod_common.sh"

BIN_IN="" SHA="" VER="" ANSWERS=""
if ! prod_parse_flags "$@"; then prod_usage; exit 0; fi
i=0
while [ "$i" -lt "${#PROD_REST[@]}" ]; do
  a="${PROD_REST[$i]}"
  case "$a" in
    --bin|--sha256|--version|--answers)
      val="${PROD_REST[$((i + 1))]:?$a 后面要跟一个值}"
      case "$a" in
        --bin) BIN_IN="$val" ;;
        --sha256) SHA="$val" ;;
        --version) VER="$val" ;;
        --answers) ANSWERS="$val" ;;
      esac
      i=$((i + 2)) ;;
    *) die "不认识的参数：$a（--help 看用法）" ;;
  esac
done

set -euo pipefail

ANSWER_KEYS="OHPCD_CONTROL_PORTAL_JWT_SECRET OHPCD_CONTROL_ADMIN_USERNAMES OHPCD_CONTROL_APPROVER_USERNAMES OHPCD_CONTROL_WEBHOOK_BASE_URL OHPCD_CONTROL_DEFAULT_TENANT_ID OHPCD_CONTROL_WORKER_TOKEN_MAX_LINEAGE_DAYS"
ANSWER_REQUIRED="OHPCD_CONTROL_PORTAL_JWT_SECRET OHPCD_CONTROL_ADMIN_USERNAMES"
ANSWER_NONEMPTY="OHPCD_CONTROL_APPROVER_USERNAMES OHPCD_CONTROL_WEBHOOK_BASE_URL"   # 程序里可以不设；但第 4 步要求环境文件里它们非空，所以在动手之前就检查
DB_PW=""                 # 角色的口令：只在内存与环境文件里，不输出
# 这次运行已经做成的事（回退与结尾的提示按它们决定做什么、说什么）
DONE_USER=0 DONE_BIN=0 DONE_ROLE=0 DONE_DB=0 DONE_ENV=0 DONE_UNIT=0
PG_UNIT="$(pg_unit_name)"

# answer <键名>：填值文件里这个键的值。只能用在命令替换或赋值里，不得回显。
# 演练且没有给填值文件时，必填的几项给一个占位值：演练要用它把后面的步骤走完。占位值不会落盘（演练不写文件）。
answer() {
  if [ -z "$ANSWERS" ]; then
    if [ "$PROD_DRY_RUN" = 1 ]; then
      case " $ANSWER_REQUIRED $ANSWER_NONEMPTY " in
        *" $1 "*) printf '<演练占位值>' ;;
      esac
    fi
    return 0
  fi
  env_get "$ANSWERS" "$1"
}

# load_answers：填值文件的权限、键名、必填项与取值形状。只报键名，不报值。
load_answers() {
  local k v perms bad=""
  if [ -z "$ANSWERS" ]; then
    [ "$PROD_DRY_RUN" = 1 ] || die "没有给 --answers：门户登录密钥与管理员名单必须由人提供，脚本不替人决定（--help 看填值文件的写法）"
    note "演练：没有给 --answers，跳过对填值文件的检查；必填的几项（$(printf '%s ' $ANSWER_REQUIRED $ANSWER_NONEMPTY | sed 's/ $//')）用占位值把后面的步骤走完。正式执行时必须提供"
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
  for k in $ANSWER_REQUIRED; do
    v="$(answer "$k")"
    [ -n "$v" ] || die "填值文件里缺少必填项 $k"
  done
  # 这两项在这里就核对：发现问题时还什么都没有改动（不在这里核对的话，要到第 4 步、建过库之后才发现是空的）
  for k in $ANSWER_NONEMPTY; do
    v="$(answer "$k")"
    [ -n "$v" ] || die "填值文件里没有给 $k：环境文件要求它有值（见文件头），请补上再运行"
  done
  v="$(answer OHPCD_CONTROL_PORTAL_JWT_SECRET)"
  [ "${#v}" -ge 32 ] || die "填值文件里 OHPCD_CONTROL_PORTAL_JWT_SECRET 少于 32 字节（与生产网关实际使用的那一把不一致才会这样，请核对来源）"
  note "填值文件：必填项齐全；给出的键：$(env_keys "$ANSWERS" | tr '\n' ' ')"
}

# check_first_install：新链路的一部分已经在这台机器上时拒绝安装。服务用户重名也拒绝：这个用户可能不是本脚本建的
# （属组、家目录、登录 shell 都没有核对过），之后状态目录、环境文件的属组都要交给它，不能拿来就用。
check_first_install() {
  local bad=0
  [ ! -e "$PROD_UNIT_DIR/$PROD_CONTROL_UNIT" ] || { warn "系统单元 $PROD_CONTROL_UNIT 已经存在"; bad=1; }
  [ ! -e "$PROD_CONTROL_ENV" ] || { warn "环境文件 $PROD_CONTROL_ENV 已经存在"; bad=1; }
  [ ! -e "$PROD_BIN" ] || { warn "二进制 $PROD_BIN 已经存在"; bad=1; }
  if id "$PROD_CONTROL_USER" >/dev/null 2>&1; then warn "系统用户 $PROD_CONTROL_USER 已经存在"; bad=1; fi
  pg_role_exists "$PROD_DB_ROLE" && { warn "数据库角色 $PROD_DB_ROLE 已经存在"; bad=1; } || true
  pg_db_exists "$PROD_DB" && { warn "数据库 $PROD_DB 已经存在"; bad=1; } || true
  [ "$bad" = 0 ] || die "新链路已经装过一部分，这不是首次安装：升级请用 prod_upgrade_control.sh。如果是上一次安装没有完成留下的：按那次脚本结尾的提示处理（数据库角色与库要先删除或改名；服务用户 $PROD_CONTROL_USER 确认是那次安装建的之后用 userdel 删除），再重新运行本脚本"
}

# ensure_user <用户名>：建服务用户（不能登录，没有家目录）。执行前检查已经确认过没有同名的用户。
ensure_user() {
  run useradd --system --home-dir /nonexistent --shell /usr/sbin/nologin "$1"
  [ "$PROD_DRY_RUN" = 1 ] || DONE_USER=1
}

# install_binary：把上传的二进制放成临时文件，核对哈希后原子地换成正式文件。
install_binary() {
  local got
  run install -m 0755 -o root -g root -- "$BIN_IN" "$PROD_BIN.new"
  if [ "$PROD_DRY_RUN" = 1 ]; then
    printf '[演练] 核对 %s 的 sha256，再把它换成 %s\n' "$PROD_BIN.new" "$PROD_BIN"
    return 0
  fi
  got="$(sha256sum -- "$PROD_BIN.new" | cut -d' ' -f1)"
  if [ "$got" != "$SHA" ]; then
    rm -f -- "$PROD_BIN.new"
    die "放到 $PROD_BIN.new 的二进制哈希对不上，已删掉临时文件（上传的文件可能损坏，请重新上传）"
  fi
  mv -f -- "$PROD_BIN.new" "$PROD_BIN"
  DONE_BIN=1
  note "已安装 $PROD_BIN（sha256 ${got:0:16}…）"
}

# create_database：建角色与库。口令只在服务器上生成，经标准输入交给 psql。
# 分成三条语句：建角色的语句里不带口令（它出错时——例如角色已经存在——出错的语句里没有口令；PostgreSQL 的服务端日志
# 默认会记下出错的语句），口令用单独的 ALTER ROLE 设置。每做成一步记一个标志，回退时的提示按标志给出对应的处理办法。
create_database() {
  local pw
  if [ "$PROD_DRY_RUN" = 1 ]; then
    printf '[演练] 以 postgres 的身份建角色 %s（语句里不带口令）、给它设口令（随机生成，不输出）、建数据库 %s（属主 %s）\n' "$PROD_DB_ROLE" "$PROD_DB" "$PROD_DB_ROLE"
    DB_PW="演练"
    return 0
  fi
  pw="$(gen_secret)"
  pg_admin -w "CREATE ROLE $PROD_DB_ROLE LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;" \
    || die "建角色没有成功（见上面打码后的输出）"
  DONE_ROLE=1
  pg_admin -w "ALTER ROLE $PROD_DB_ROLE PASSWORD '$pw';" || die "给角色 $PROD_DB_ROLE 设口令没有成功（角色已经建成，见上面打码后的输出）"
  pg_admin -w "CREATE DATABASE $PROD_DB OWNER $PROD_DB_ROLE;" || die "建库没有成功（角色 $PROD_DB_ROLE 已经建成，见上面打码后的输出）"
  DONE_DB=1
  DB_PW="$pw"
  note "已建角色 $PROD_DB_ROLE 与数据库 $PROD_DB（属主 $PROD_DB_ROLE；口令没有输出）"
}

# render_env：环境文件的内容，写到标准输出。里面有密钥，只能交给 write_env_file，不能打印。
render_env() {
  local portal admins approvers base_url tenant days
  portal="$(answer OHPCD_CONTROL_PORTAL_JWT_SECRET)"
  admins="$(answer OHPCD_CONTROL_ADMIN_USERNAMES)"
  approvers="$(answer OHPCD_CONTROL_APPROVER_USERNAMES)"
  base_url="$(answer OHPCD_CONTROL_WEBHOOK_BASE_URL)"
  tenant="$(answer OHPCD_CONTROL_DEFAULT_TENANT_ID)"
  days="$(answer OHPCD_CONTROL_WORKER_TOKEN_MAX_LINEAGE_DAYS)"
  [ -n "$tenant" ] || tenant="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)"
  [ -n "$days" ] || days=30
  cat <<EOF
OHPCD_CONTROL_ENV=prod
OHPCD_CONTROL_PORT=$PROD_CONTROL_PORT
OHPCD_CONTROL_DB_URL=$(db_dsn "$PROD_DB_ROLE" "$DB_PW")
OHPCD_CONTROL_LOG_LEVEL=INFO
OHPCD_CONTROL_JWT_SECRET=$(gen_secret)
OHPCD_CONTROL_CREDENTIAL_ENCRYPTION_KEY=$(gen_secret)
OHPCD_CONTROL_INTERNAL_TOKEN=$(gen_secret)
OHPCD_CONTROL_PORTAL_JWT_SECRET=$portal
OHPCD_CONTROL_ADMIN_USERNAMES=$admins
OHPCD_CONTROL_APPROVER_USERNAMES=$approvers
OHPCD_CONTROL_SERVICE_TOKENS=ingress:$(gen_secret)
OHPCD_CONTROL_DEFAULT_TENANT_ID=$tenant
OHPCD_CONTROL_WEBHOOK_BASE_URL=$base_url
OHPCD_CONTROL_INGRESS_URL=http://127.0.0.1:$PROD_INGRESS_PORT
OHPCD_CONTROL_INGRESS_SERVICE_NAME=ingress
OHPCD_CONTROL_ARTIFACT_DIR=$PROD_CONTROL_STATE/artifacts
OHPCD_CONTROL_LOOPS_ENABLED=true
OHPCD_CONTROL_WORKER_TOKEN_MAX_LINEAGE_DAYS=$days
EOF
}

# render_unit：系统单元的内容，写到标准输出。
render_unit() {
  cat <<EOF
[Unit]
Description=OHPCD CI control plane (ohpcd-scheduler control)
After=network-online.target $PG_UNIT
Wants=network-online.target $PG_UNIT

[Service]
Type=exec
User=$PROD_CONTROL_USER
Group=$PROD_CONTROL_USER
WorkingDirectory=$PROD_APP_DIR
EnvironmentFile=$PROD_CONTROL_ENV
ExecStart=$PROD_BIN control --host 127.0.0.1 --port $PROD_CONTROL_PORT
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
StateDirectory=ohpcd-control
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
}

# migrate：以服务用户的身份应用迁移，并核对登记结果。
migrate() {
  local out
  out="$(svc_exec "$PROD_CONTROL_USER" "$PROD_CONTROL_ENV" control --migrate)" \
    || { printf '%s\n' "$out" >&2; return 1; }
  printf '%s' "$out" | grep -q -F -- '迁移完成：' || { printf '%s\n' "$out" >&2; return 1; }
  note "$out"
  [ -n "$(pg_latest_migration)" ] || { warn "迁移之后 schema_migrations 里没有记录"; return 1; }
  note "已登记的迁移：$(pg_migration_count) 个，版本号最大的是 $(pg_latest_migration)（按版本号排序，各功能包的迁移一起算；上一行的「已登记到第几版」只数内核的迁移）"
}

# self_check：新装的二进制带着环境文件做启动自检（不监听端口）。
self_check() {
  local out
  out="$(svc_exec "$PROD_CONTROL_USER" "$PROD_CONTROL_ENV" control --check --port "$PROD_CONTROL_PORT")" \
    || { printf '%s\n' "$out" >&2; return 1; }
  printf '%s' "$out" | grep -q -F -- "配置可用：env=prod listen=127.0.0.1:$PROD_CONTROL_PORT db=ok" \
    || { printf '%s\n' "$out" >&2; return 1; }
  note "启动自检：$out"
}

# verify_running：启动之后的内容级核对。
verify_running() {
  local base="http://127.0.0.1:$PROD_CONTROL_PORT" who rc=0
  expect_body "/healthz 正文" "$base/healthz" "$PROD_WANT_HEALTH" 40 || rc=1
  expect_body "/readyz 正文" "$base/readyz" "$PROD_WANT_READY" || rc=1
  who="$(listener_name "$PROD_CONTROL_PORT")"
  case "$who" in
    ohpcd-scheduler*) note "[通过] $PROD_CONTROL_PORT 端口上监听的是 ohpcd-scheduler" ;;
    *) warn "[未过] $PROD_CONTROL_PORT 端口上监听的是「${who:-（没有进程）}」，应为 ohpcd-scheduler"; rc=1 ;;
  esac
  if unit_active "$PROD_CONTROL_UNIT" && unit_enabled "$PROD_CONTROL_UNIT"; then
    note "[通过] $PROD_CONTROL_UNIT 在运行，已设为开机自启"
  else
    warn "[未过] $PROD_CONTROL_UNIT 没有在运行或没有设为开机自启"; rc=1
  fi
  if [ "$(http_status "$base/docs")" = 404 ]; then
    note "[通过] 接口文档页 /docs 没有开放"
  else
    warn "[未过] 接口文档页 /docs 可以访问（应为 404）"; rc=1
  fi
  case "$(http_status "$base/v1/workers")" in
    401|403) note "[通过] 不带凭据访问 /v1/workers 被拒绝" ;;
    *) warn "[未过] 不带凭据访问 /v1/workers 得到 $(http_status "$base/v1/workers")（应为 401 或 403）"; rc=1 ;;
  esac
  return "$rc"
}

# rollback_install：失败后的自动回退。只撤这次装的东西；服务用户、目录、库、角色保留（不由脚本替人决定丢弃）。
# 结尾按「这次已经做成了哪些」打印再次安装之前要做的事：每一步都给出能照着做的命令。
rollback_install() {
  set +e
  trap - EXIT
  local d="$PROD_RUN_DIR/undo" stamp kept
  stamp="$(date +%Y%m%d%H%M%S)"
  install -d -m 0700 -o root -g root "$PROD_BACKUP_ROOT" "$PROD_RUN_DIR"
  install -d -m 0700 "$d"
  echo "!! 安装没有完成，正在回退……" >&2
  if [ "$DONE_UNIT" = 1 ]; then
    systemctl disable --now "$PROD_CONTROL_UNIT" 2>/dev/null
    mv -f -- "$PROD_UNIT_DIR/$PROD_CONTROL_UNIT" "$d/"
    systemctl daemon-reload 2>/dev/null
    echo "   已停止并撤下系统单元 $PROD_CONTROL_UNIT（文件移到 $d）" >&2
  fi
  if [ "$DONE_ENV" = 1 ]; then
    mv -f -- "$PROD_CONTROL_ENV" "$d/"
    echo "   已把环境文件移到 $d（root 专属，里面是本次生成的密钥）" >&2
  fi
  if [ "$DONE_BIN" = 1 ]; then
    rm -f -- "$PROD_BIN" "$PROD_BIN.new"
    echo "   已移走二进制" >&2
  fi
  kept="目录 $PROD_CONTROL_STATE、$PROD_APP_DIR、$PROD_ETC_DIR"
  [ "$DONE_USER" = 0 ] || kept="服务用户 $PROD_CONTROL_USER、$kept"
  [ "$DONE_ROLE" = 0 ] || kept="$kept、数据库角色 $PROD_DB_ROLE"
  [ "$DONE_DB" = 0 ] || kept="$kept、数据库 $PROD_DB"
  echo "   保留、没有自动删除的东西：$kept。" >&2
  if [ "$DONE_ROLE" = 1 ] || [ "$DONE_DB" = 1 ]; then
    echo "   再次安装之前要先处理数据库角色与库，否则重新运行本脚本会在执行前检查被拒绝。二选一，处理完再重新运行本脚本：" >&2
    echo "   (1) 不要了：手工执行下面的命令（删除这次建的库与角色，删了不能恢复）：" >&2
    [ "$DONE_DB" = 0 ] || echo "         runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -d postgres -c 'DROP DATABASE $PROD_DB;'" >&2
    echo "         runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -d postgres -c 'DROP ROLE $PROD_DB_ROLE;'" >&2
    echo "   (2) 留着备查：给它们改名，再重新运行本脚本（脚本会新建角色与库；改名后的那一套不再有服务使用，以后不用了可以删除）：" >&2
    [ "$DONE_DB" = 0 ] || echo "         runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -d postgres -c 'ALTER DATABASE $PROD_DB RENAME TO ${PROD_DB}_kept_$stamp;'" >&2
    echo "         runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -d postgres -c 'ALTER ROLE $PROD_DB_ROLE RENAME TO ${PROD_DB_ROLE}_kept_$stamp;'" >&2
    [ "$DONE_ENV" = 0 ] || echo "         这套库的连库口令在 $d/$(basename -- "$PROD_CONTROL_ENV") 里。" >&2
  fi
  if [ "$DONE_USER" = 1 ]; then
    echo "   服务用户 $PROD_CONTROL_USER 也保留着：重新运行本脚本会因为它已经存在而被拒绝。确认它是这次安装建的（不是别的用途）之后执行：" >&2
    echo "         userdel $PROD_CONTROL_USER" >&2
    echo "   目录不用删：重新运行时会沿用。" >&2
  fi
  echo "   这次的备份目录：$PROD_RUN_DIR" >&2
  exit 1
}

# on_exit：正式执行中出了错，并且这次已经建了服务用户、放了二进制、写了环境文件或单元文件之一时，自动回退。
# 还什么都没做成时直接退出（这时只可能留下几个空目录）。
on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$PROD_DRY_RUN" = 0 ] && [ "$DONE_USER$DONE_BIN$DONE_ENV$DONE_UNIT" != "0000" ]; then
    rollback_install
  fi
  return "$rc"
}
trap on_exit EXIT

prod_mode_line
need_root
need_cmds install ss curl sha256sum md5sum openssl runuser psql systemctl useradd stat
[ -n "$BIN_IN" ] && [ -n "$SHA" ] && [ -n "$VER" ] || die "要用 --bin、--sha256、--version 给出二进制、它的哈希与版本号（--help 看用法）"
[[ "$SHA" =~ ^[0-9a-f]{64}$ ]] || die "--sha256 要是 64 位十六进制字符"
load_answers

log "1. 执行前检查（没有通过时不改动任何东西）"
check_binary "$BIN_IN" "$SHA" "$VER" || die "二进制的检查没有通过"
avail="$(free_mb /opt)"
[ "$avail" -ge "$PROD_MIN_FREE_MB" ] || die "/opt 所在文件系统可用 ${avail} MB，不足 ${PROD_MIN_FREE_MB} MB"
if port_in_use "$PROD_CONTROL_PORT"; then
  die "端口 $PROD_CONTROL_PORT 已经被占用（进程：$(listener_name "$PROD_CONTROL_PORT")）。新链路的控制面要用这个端口，先查清是谁"
fi
check_first_install
[ ! -e "$PROD_APP_DIR/.env" ] || die "$PROD_APP_DIR/.env 存在：它会在启动时被读取、盖过环境文件里的设置。先确认来历并移走"
check_secret_generator
note "PostgreSQL 单元：$PG_UNIT"
log "执行前检查通过。"

log "2. 用户、目录与二进制"
run install -d -m 0755 -o root -g root "$PROD_APP_DIR" "$PROD_BIN_DIR" "$PROD_ETC_DIR"
ensure_user "$PROD_CONTROL_USER"
run install -d -m 0750 -o "$PROD_CONTROL_USER" -g "$PROD_CONTROL_USER" "$PROD_CONTROL_STATE"
install_binary

log "3. 数据库角色与数据库"
create_database

log "4. 环境文件"
# 内容先在内存里拼完整（任何一步出错都不会写出半份文件），再交给 write_env_file 落盘
ENV_CONTENT="$(render_env)"
empty="$(env_empty_keys "$ENV_CONTENT" OHPCD_CONTROL_APPROVER_USERNAMES OHPCD_CONTROL_WEBHOOK_BASE_URL)"
[ -z "$empty" ] || die "拼出来的环境文件里有空的键：$empty"
if [ "$PROD_DRY_RUN" = 0 ]; then backup_begin; fi
printf '%s\n' "$ENV_CONTENT" | write_env_file "$PROD_CONTROL_ENV" "$PROD_CONTROL_USER"
DONE_ENV=1

log "5. 系统单元"
UNIT_CONTENT="$(render_unit)"
printf '%s\n' "$UNIT_CONTENT" | write_unit "$PROD_CONTROL_UNIT"
DONE_UNIT=1

if [ "$PROD_DRY_RUN" = 1 ]; then
  log "6. 迁移与启动自检"
  printf '[演练] 以 %s 的身份运行 ohpcd-scheduler control --migrate（首次安装会应用全部迁移）\n' "$PROD_CONTROL_USER"
  printf '[演练] 以 %s 的身份运行 ohpcd-scheduler control --check（配置、连库、接线）\n' "$PROD_CONTROL_USER"
  log "7. 启动"
  printf '[演练] systemctl daemon-reload && systemctl enable --now %s\n' "$PROD_CONTROL_UNIT"
  log "8. 核对（正式执行时逐项做）"
  note "/healthz 正文应为 $PROD_WANT_HEALTH"
  note "/readyz 正文应为 $PROD_WANT_READY"
  note "$PROD_CONTROL_PORT 端口上监听的应是 ohpcd-scheduler；$PROD_CONTROL_UNIT 在运行并已设为开机自启"
  note "/docs 应为 404；不带凭据访问 /v1/workers 应为 401 或 403"
  log "演练结束：没有改动任何东西。确认上面的动作无误后，用同样的参数加上 --apply 执行。"
  exit 0
fi

[ "$DONE_ENV" = 1 ] || die "环境文件没有写成"
log "6. 迁移与启动自检"
migrate || die "迁移没有完成"
self_check || die "启动自检没有通过"

log "7. 启动"
run systemctl daemon-reload
run systemctl enable --now "$PROD_CONTROL_UNIT"
sleep 1

log "8. 内容级核对"
verify_running || die "启动之后的核对没有全部通过"

manifest_write "$PROD_RUN_DIR/md5-after.txt" "$PROD_BIN" "$PROD_UNIT_DIR/$PROD_CONTROL_UNIT" "$PROD_CONTROL_ENV"
sha256sum -- "$PROD_BIN" > "$PROD_RUN_DIR/sha256-after.txt"
log "控制面安装完成。"
note "服务：$PROD_CONTROL_UNIT（127.0.0.1:$PROD_CONTROL_PORT，用户 $PROD_CONTROL_USER，开机自启）"
note "环境文件：$PROD_CONTROL_ENV（root:$PROD_CONTROL_USER，0640）；键名：$(env_keys "$PROD_CONTROL_ENV" | tr '\n' ' ')"
note "数据库：$PROD_DB（属主 $PROD_DB_ROLE）；已登记的迁移 $(pg_migration_count) 个，最新 $(pg_latest_migration)"
note "md5 清单：$PROD_RUN_DIR/md5-after.txt"
note "下一步：bash prod_install_ingress.sh（接入层），然后 bash prod_install_verifier.sh（验收器）。"
report_backups
