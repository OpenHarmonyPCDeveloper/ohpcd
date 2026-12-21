#!/usr/bin/env bash
# prod_preflight.sh —— 持续集成新链路上生产之前的前置检查（只读），以及「受保护文件」md5 基线的登记。
#
# 用法（在生产服务器上以 root 运行）：
#   bash prod_preflight.sh                 只检查并打印结果，不写任何文件
#   bash prod_preflight.sh --dry-run       同上
#   bash prod_preflight.sh --apply         检查，并把受保护文件的 md5 基线写进
#                                          /var/backups/ohpcd-scheduler/<时间戳>-<进程号>/md5-before.txt
#   bash prod_preflight.sh --apply --deep  基线里再加上旧网关的源码文件（/opt/ohpcd-backend-v2 下的
#                                          py / yaml / toml / html / css / js）
#
# 检查项（任何一项「未过」都以非 0 退出）：
#   1. 系统与工具：x86_64、systemd、部署要用的命令；PostgreSQL 集群的版本、名字与端口
#   2. 磁盘余量：/opt、/var、/var/backups 所在的文件系统各不少于 2048 MB
#   3. 新链路要用的端口（8091、8093）上现在有没有人监听
#   4. 新链路现在的状态：服务、环境文件、二进制、数据库角色与库、两个服务用户是否已经存在（判断这次是「首次安装」还是「升级」）
#   5. 旧链路的现状只记录、不判断：几个端口上是谁在听，nginx 站点文件里与 webhook 有关的规则
#   6. nginx 的 80 端口上有几个 server 块（切换 webhook 时，确认请求从本机发往这个端口）
#
# 部署完成之后用 prod_verify.sh --baseline <这次运行的备份目录> 比对基线。
#
# 风险：--apply 只新建备份目录和三个文本文件（md5 清单、文件名单、口令文件的大小与修改时间），不改任何现有文件。
#       基线里不含任何文件内容。--deep 会多读一批源码文件来算 md5（只读），文件多时要几秒。

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prod_common.sh"

DEEP=0
if ! prod_parse_flags "$@"; then prod_usage; exit 0; fi
for a in "${PROD_REST[@]}"; do
  case "$a" in
    --deep) DEEP=1 ;;
    *) die "不认识的参数：$a（--help 看用法）" ;;
  esac
done

set -euo pipefail
FAIL=0

pass() { note "[通过] $*"; }
info() { note "[记录] $*"; }
fail() { warn "[未过] $*"; FAIL=$((FAIL + 1)); }

# count_port80_servers <nginx 配置文件…>：这些文件里监听 80 端口的 server 块一共几个。只数直接写在文件里的（不展开
# include）；同一个块里 IPv4、IPv6 两行 listen 只算一个；行内注释不算。
count_port80_servers() {
  local -a files=()
  local f
  for f in "$@"; do
    if [ -f "$f" ]; then files+=("$f"); fi
  done
  if [ "${#files[@]}" -eq 0 ]; then printf '0\n'; return 0; fi
  awk '
    {
      line = $0
      sub(/#.*/, "", line)
      if (line ~ /(^|[^A-Za-z0-9_])server[[:space:]]*\{/) { in_server = 1; counted = 0 }
      if (in_server && !counted && line ~ /listen[[:space:]]+([^;]*[:[:space:]])?80([[:space:];]|$)/) { n++; counted = 1 }
    }
    END { print n + 0 }' "${files[@]}" || true
}

prod_mode_line
need_root
need_cmds ss curl sha256sum md5sum openssl runuser psql systemctl install df awk sed diff id   # id：下面查两个服务用户是否存在

log "1. 系统与工具"
if [ "$(uname -m)" = x86_64 ]; then pass "系统架构 x86_64"; else fail "系统架构是 $(uname -m)，新链路的二进制是 x86-64 的"; fi
if [ -d /run/systemd/system ]; then pass "系统由 systemd 管理"; else fail "没有在运行 systemd，脚本里的 systemctl 用不了"; fi
# 取「第一个字段是纯数字」的那一行（pg_lsclusters -h 不打印表头；即使打印了，表头的第一列不是数字，会被跳过）。
# 部署脚本生成的系统单元名、连库用的端口都取自这一行，所以这里把两样都算出来给人看。
if command -v pg_lsclusters >/dev/null 2>&1; then
  pg_info="$(pg_cluster_info || true)"
  if [ -n "$pg_info" ]; then
    read -r pg_ver pg_name _ <<< "$pg_info"
    info "PostgreSQL 集群：版本 $pg_ver，名字 $pg_name，端口 $(pg_cluster_port)，状态 $(pg_lsclusters -h 2>/dev/null | awk '$1 ~ /^[0-9]+$/ { print $4; exit }' || true)；系统单元按 postgresql@$pg_ver-$pg_name.service 生成，连库用这个端口"
  else
    info "pg_lsclusters 没有列出集群：部署脚本会按缺省值（postgresql@16-main.service，端口 5432）生成，要人工确认"
  fi
else
  info "没有 pg_lsclusters 命令：部署脚本会按缺省值（postgresql@16-main.service，端口 5432）生成，要人工确认"
fi

log "2. 磁盘余量（要求各不少于 ${PROD_MIN_FREE_MB} MB）"
for d in /opt /var /var/backups; do
  avail="$(free_mb "$d")"
  if [ -n "$avail" ] && [ "$avail" -ge "$PROD_MIN_FREE_MB" ]; then
    pass "$d 所在文件系统可用 ${avail} MB"
  else
    fail "$d 所在文件系统可用 ${avail:-?} MB，不足 ${PROD_MIN_FREE_MB} MB"
  fi
done

log "3. 新链路要用的端口"
for p in "$PROD_CONTROL_PORT" "$PROD_INGRESS_PORT"; do
  if port_in_use "$p"; then
    info "端口 $p 已有监听，进程：$(listener_name "$p")"
  else
    info "端口 $p 空闲"
  fi
done

log "4. 新链路现在的状态"
INSTALLED=0
for u in "$PROD_CONTROL_UNIT" "$PROD_INGRESS_UNIT" "$PROD_VERIFIER_UNIT"; do
  if [ -f "$PROD_UNIT_DIR/$u" ]; then
    INSTALLED=1
    info "系统单元 $u：已安装，$(systemctl is-active "$u" 2>/dev/null || true)"
  else
    info "系统单元 $u：未安装"
  fi
done
for f in "$PROD_CONTROL_ENV" "$PROD_INGRESS_ENV" "$PROD_VERIFIER_ENV"; do
  if [ -f "$f" ]; then INSTALLED=1; info "环境文件 $f：已存在"; else info "环境文件 $f：不存在"; fi
done
if [ -x "$PROD_BIN" ]; then
  INSTALLED=1
  info "二进制 $PROD_BIN：已存在，版本 $(binary_version "$PROD_BIN")"
else
  info "二进制 $PROD_BIN：不存在"
fi
if pg_role_exists "$PROD_DB_ROLE"; then INSTALLED=1; info "数据库角色 $PROD_DB_ROLE：已存在"; else info "数据库角色 $PROD_DB_ROLE：不存在"; fi
if pg_role_exists "$PROD_VERIFIER_DB_ROLE"; then INSTALLED=1; info "数据库角色 $PROD_VERIFIER_DB_ROLE：已存在"; else info "数据库角色 $PROD_VERIFIER_DB_ROLE：不存在"; fi
if pg_db_exists "$PROD_DB"; then
  INSTALLED=1
  info "数据库 $PROD_DB：已存在，已登记的迁移 $(pg_migration_count) 个，最新 $(pg_latest_migration)"
else
  info "数据库 $PROD_DB：不存在"
fi
if [ "$INSTALLED" = 0 ]; then
  log "结论：新链路还没有安装。这次是「首次安装」，依次用 prod_install_control.sh、prod_install_ingress.sh、prod_install_verifier.sh。"
else
  log "结论：新链路（或它的一部分）已经在这台机器上。首次安装脚本会拒绝运行；升级用 prod_upgrade_control.sh，回退用 prod_rollback_control.sh。"
  if ! port_in_use "$PROD_CONTROL_PORT"; then
    fail "新链路装过一部分，但 $PROD_CONTROL_PORT 端口上没有监听：先弄清现状（是没有启动，还是上次安装没有完成）"
  fi
fi
# 两个服务用户：控制面与接入层的安装脚本遇到同名用户会拒绝安装。用户在、单元文件也在，是装好之后的正常情况；
# 用户在、单元文件不在，多半是上一次安装没有完成留下的，重新安装之前要先处理。
for pair in "$PROD_CONTROL_USER:$PROD_CONTROL_UNIT" "$PROD_INGRESS_USER:$PROD_INGRESS_UNIT"; do
  svc_user="${pair%%:*}"; svc_unit="${pair#*:}"
  if ! id "$svc_user" >/dev/null 2>&1; then
    info "系统用户 $svc_user：不存在"
  elif [ -f "$PROD_UNIT_DIR/$svc_unit" ]; then
    info "系统用户 $svc_user：已存在（$svc_unit 已安装）"
  else
    fail "系统用户 $svc_user 已经存在，但 $svc_unit 没有安装：安装脚本会因为同名用户拒绝安装。如果是上一次安装没有完成留下的，按那次脚本结尾的提示处理后再运行"
  fi
done
if [ -e "$PROD_APP_DIR/.env" ]; then
  fail "$PROD_APP_DIR/.env 存在：二进制启动时会读工作目录下的 .env，可能盖过环境文件里的设置。先确认它的来历并移走"
fi

log "5. 旧链路的现状（只记录）"
for p in 8098 8095 8010 3000 9988; do
  if port_in_use "$p"; then info "端口 $p：$(listener_name "$p")"; else info "端口 $p：空闲"; fi
done
if [ -f "$PROD_NGINX_SITE" ]; then
  info "nginx 站点文件 $PROD_NGINX_SITE 里与 webhook、runner-api、control-api 有关的行（行号: 内容）："
  grep -n -E -e 'location[^{]*(webhook|runner-api|control-api)|proxy_pass' -- "$PROD_NGINX_SITE" | sed 's/^/      /' || true
  if grep -q -F -- "$PROD_NGINX_SNIPPET" "$PROD_NGINX_SITE"; then
    info "站点文件里已经有新链路的转发规则（$PROD_NGINX_SNIPPET）"
  else
    info "站点文件里还没有新链路的转发规则"
  fi
else
  info "找不到 nginx 站点文件 $PROD_NGINX_SITE（路径可能与盘点时不同，切换 webhook 之前要人工确认）"
fi
# 站点文件所在的目录可能不存在（这台机器上的 nginx 不是按这个路径装的）：find 出错时接住，按 0 个条目处理。
# 脚本开着 pipefail，不接住的话预检会在这里不报任何话退出，后面的第 6 项与结论都打印不出来。
SITE_DIR_ENTRIES="$({ find "$(dirname "$PROD_NGINX_SITE")" -maxdepth 1 2>/dev/null || true; } | wc -l)"
if [ "$SITE_DIR_ENTRIES" -gt 2 ]; then
  info "$(dirname "$PROD_NGINX_SITE") 下有 $((SITE_DIR_ENTRIES - 1)) 个条目：nginx 缺省会加载这个目录下的所有文件，备份不要放在这里"
fi

# 切换 webhook 时的确认请求从本机发往 http://127.0.0.1（Host 是 127.0.0.1）。nginx 按 Host 选 server 块：选不到
# server_name 匹配的，就用这个端口上的默认块（default_server）。生产上 sites-enabled 里只有 buildbot 一个站点，
# 80 端口上只有它一个 server 块（listen 80 default_server、server_name _），确认请求能到达本站点。
# 这里再从结构上核对一遍：站点文件里监听 80 端口的块应当恰好是一个；别处如果还有，提醒一句，由人判断。
log "6. nginx 的 80 端口上的 server 块（切换 webhook 时要用）"
if [ ! -f "$PROD_NGINX_SITE" ]; then
  info "找不到站点文件 $PROD_NGINX_SITE：这一项没有检查"
else
  n80="$(count_port80_servers "$PROD_NGINX_SITE")"
  case "$n80" in
    1) pass "站点文件 $PROD_NGINX_SITE 里监听 80 端口的 server 块有 1 个" ;;
    0) fail "站点文件 $PROD_NGINX_SITE 里没有监听 80 端口的 server 块：prod_cutover_nginx.sh 会拒绝改写，先人工确认站点文件" ;;
    *) info "站点文件 $PROD_NGINX_SITE 里监听 80 端口的 server 块有 $n80 个（多于一个）：确认请求用的是 Host 127.0.0.1，它落到哪个块，取决于哪个块标着 default_server。切换之前用 nginx -T 看清楚" ;;
  esac
  other80=""
  for f in "$(dirname "$PROD_NGINX_SITE")"/* /etc/nginx/conf.d/*.conf; do
    [ -f "$f" ] || continue
    [ "$f" != "$PROD_NGINX_SITE" ] || continue
    if [ "$(count_port80_servers "$f")" -gt 0 ]; then other80="$other80 $f"; fi
  done
  if [ -n "$other80" ]; then
    info "sites-enabled 与 conf.d 下的其他文件里也有监听 80 端口的 server 块：$other80。确认请求（Host 127.0.0.1）会不会落到别的块，取决于哪个块标着 default_server；切换之前用 nginx -T 看清楚"
  fi
fi

# ── md5 基线 ─────────────────────────────────────────────────────
# 受保护文件：这次部署不应该改动它们。不含任何文件内容；口令文件只记大小与修改时间。
baseline_files() {
  local f
  for f in "$PROD_NGINX_SITE" /etc/nginx/conf.d/00-geo-block.conf /etc/ohpcd/config.yaml /opt/deploy-web.sh \
           /opt/ohpcd-web/.next/BUILD_ID /opt/ohpcd-web/.deploy-info \
           "$(systemctl show -p FragmentPath --value ohpcd-gateway.service 2>/dev/null || true)" \
           "$(systemctl show -p FragmentPath --value ohpcd-dispatcher.service 2>/dev/null || true)" \
           "$(systemctl show -p FragmentPath --value buildbot-master.service 2>/dev/null || true)"; do
    [ -n "$f" ] && [ -f "$f" ] && printf '%s\n' "$f"
  done
  if [ "$DEEP" = 1 ]; then
    find /opt/ohpcd-backend-v2 -type f \( -name '*.py' -o -name '*.yaml' -o -name '*.yml' -o -name '*.toml' \
           -o -name '*.html' -o -name '*.css' -o -name '*.js' \) \
         -not -path '*/.venv/*' -not -path '*/__pycache__/*' -not -path '*/node_modules/*' 2>/dev/null | LC_ALL=C sort
  fi
  return 0
}

if [ "$PROD_DRY_RUN" = 1 ]; then
  log "受保护文件的 md5 基线：这次没有登记（要登记请带 --apply）。将登记的文件数：$(baseline_files | wc -l)"
else
  backup_begin
  baseline_files > "$PROD_RUN_DIR/baseline-files.txt"
  mapfile -t BASELINE_FILES < "$PROD_RUN_DIR/baseline-files.txt"   # 从名单文件读进数组再逐个展开：路径里即使有空格也不会被拆开
  manifest_write "$PROD_RUN_DIR/md5-before.txt" "${BASELINE_FILES[@]}"
  { [ -f /etc/ohpcd/secrets.env ] && stat -c '%n 大小 %s 字节 修改时间 %y' /etc/ohpcd/secrets.env || true; } > "$PROD_RUN_DIR/secrets-file-stat-before.txt"
  log "已登记 md5 基线：$PROD_RUN_DIR/md5-before.txt（$(wc -l < "$PROD_RUN_DIR/md5-before.txt") 个文件）"
  log "部署之后运行：bash prod_verify.sh --baseline $PROD_RUN_DIR"
fi

report_backups
if [ "$FAIL" = 0 ]; then
  log "前置检查全部通过。"
  exit 0
fi
die "前置检查有 $FAIL 项没有通过，先处理再继续。"
