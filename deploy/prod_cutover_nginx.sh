#!/usr/bin/env bash
# prod_cutover_nginx.sh —— 管理 nginx 里与持续集成有关的转发规则：为新链路加入口、把 webhook 入口从旧链路切到新链路、切回去。
#
# 用法（在生产服务器上以 root 运行）：
#   bash prod_cutover_nginx.sh status                        只读：显示现在各条规则处在哪一步
#   bash prod_cutover_nginx.sh add-routes [--apply]          预热阶段用：加入新链路的入口（见下）。旧链路的入口不动
#   bash prod_cutover_nginx.sh switch-webhook [--apply]      切换阶段用：POST /webhook（旧链路的入口）改为转给新链路的接入层
#   bash prod_cutover_nginx.sh restore-webhook [--apply]     切回：POST /webhook 恢复成切换之前的转发目标
#   bash prod_cutover_nginx.sh remove-routes [--apply]       下线新链路时用：撤掉 add-routes 加的入口
#   bash prod_cutover_nginx.sh restore-site --from <备份目录> [--apply]
#                                                           整份站点文件还原成某一次备份时的样子
#   不带 --apply 只打印将要做的改动（演练，默认行为）；加 --apply 才真正改 nginx 配置。
#
# add-routes 加入的规则（放在 /etc/nginx/snippets/ohpcd-ci.conf，站点文件里只加一行 include）：
#   /webhook/atomgit（后面可以带密钥编号）  → 127.0.0.1:8093（新链路接入层）。对外暴露。
#       GitHub 仓库不经过这里（工位直接登记到 GitHub），所以不开 /webhook/github。
#       请求体上限 1 MB（与接入层自己的上限一致），连接 5 秒、读写各 30 秒。
#   /runner-api/v1/…（runners、credentials、healthz 三类路径）→ 127.0.0.1:8091（新链路控制面）。对外暴露，
#       工位要用它。读写各 120 秒，请求体上限 128 MB，不缓冲请求体（上传日志、产物时直接流过去）。
#       这组参数与测试机上 3100 端口预览入口的写法相同。
#   接入层自己的管理接口（/v1/...）不转发。
#
# 每一步的做法都是：先把站点文件整份备份到 /var/backups/ohpcd-scheduler/<时间戳>-<进程号>/，再改，然后 nginx -t，通过后重新加载。
# nginx -t 没有通过，或者重新加载 nginx 失败，脚本都会用本次备份把站点文件换回去，再检查一次 nginx -t，然后报错退出
# （磁盘上的配置与 nginx 正在使用的配置保持一致）；换不回去时给出手工处理的命令。
# 切换之后还会发一个不带验签头的请求做内容级确认；确认不了也自动换回备份。switch-webhook 发现站点文件已经指向
# 新链路时不再改文件，但同样做内容级确认：到不了新链路就重新加载 nginx 再确认一次，还到不了就把 POST /webhook
# 换回最近一次切换记录的目标。备份只增不删。
#
# 风险：改的是生产上正在使用的 nginx 站点文件。配置写错时 nginx -t 能拦住；重新加载失败时 nginx 继续按原配置运行，
#       脚本会把站点文件换回改动之前的样子。
#       第一次使用之前先看一遍不带 --apply 的演练输出，并在执行前让人看一遍演练输出的差异。
#       测试机上没有生产的那份站点文件（文件名不同），不带 --apply 的演练在测试机上会停在「找不到站点文件」，
#       所以这项演练要在生产上做。
#       脚本只改「location = /webhook」这一块里的 proxy_pass 一行，
#       并在监听 80 端口的 server 块开头加两行；结构与预期不符时脚本会拒绝执行，不会硬改。

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/prod_common.sh"

ACTION="" FROM=""
if ! prod_parse_flags "$@"; then prod_usage; exit 0; fi
[ "${#PROD_REST[@]}" -ge 1 ] || { prod_usage; die "要指定一个动作"; }
ACTION="${PROD_REST[0]}"
i=1
while [ "$i" -lt "${#PROD_REST[@]}" ]; do
  a="${PROD_REST[$i]}"
  case "$a" in
    --from)
      FROM="${PROD_REST[$((i + 1))]:?--from 后面要跟备份目录}"
      i=$((i + 2)) ;;
    *) die "不认识的参数：$a（--help 看用法）" ;;
  esac
done
case "$ACTION" in
  status|add-routes|switch-webhook|restore-webhook|remove-routes|restore-site) ;;
  *) die "不认识的动作：$ACTION（--help 看用法）" ;;
esac

set -euo pipefail
WEBHOOK_PROBE_WANT="403 $PROD_WANT_WEBHOOK_DENIED"

[ -f "$PROD_NGINX_SITE" ] || die "找不到 nginx 站点文件 $PROD_NGINX_SITE"
SITE_REAL="$(readlink -f -- "$PROD_NGINX_SITE")"
SITE_DIR="$(dirname "$SITE_REAL")"
NEW_TARGET="proxy_pass http://127.0.0.1:$PROD_INGRESS_PORT/webhook/atomgit"
SAVED_NAME=webhook-proxy-pass-before.txt

# site_add_routes：站点文件新内容（在监听 80 端口的 server 块开头加入 include），写到标准输出。
# 找不到这样的 server 块，或者已经加过，以非 0 退出。
site_add_routes() {
  awk -v mark="$PROD_NGINX_MARK" -v inc="$PROD_NGINX_INCLUDE" '
    {
      line[NR] = $0
      if (!in_server && $0 ~ /^[[:space:]]*server[[:space:]]*\{/) { in_server = 1; start = NR; depth = 0; has80 = 0 }
      if (in_server) {
        t = $0; o = gsub(/\{/, "{", t); c = gsub(/\}/, "}", t); depth += o - c
        if ($0 ~ /listen[[:space:]]+([^;]*:)?80([[:space:];]|$)/) has80 = 1
        if (depth == 0) {
          in_server = 0
          if (has80 && at == 0) at = start
        }
      }
    }
    END {
      if (at == 0) exit 3
      for (i = 1; i <= NR; i++) {
        print line[i]
        if (i == at) { print mark; print inc }
      }
    }' < "$SITE_REAL"
}

# site_remove_routes：站点文件新内容（去掉标记行与 include 行），写到标准输出。没有这两行以非 0 退出。
site_remove_routes() {
  awk -v mark="$PROD_NGINX_MARK" -v inc="$PROD_NGINX_INCLUDE" '
    $0 == mark { removed++; next }
    $0 == inc { removed++; next }
    { print }
    END { if (removed != 2) exit 3 }' < "$SITE_REAL"
}

# site_with_webhook_pass <proxy_pass 指令（不含分号）>：站点文件新内容（把 location = /webhook 那一块里的
# proxy_pass 换成给定的指令），写到标准输出。这样的块不是恰好一个，或者块里没有恰好一行 proxy_pass，以非 0 退出。
site_with_webhook_pass() {
  # 参数是完整的指令（proxy_pass http://…）；这里只取它后面的地址部分
  awk -v pass="${1#proxy_pass }" '
    {
      l = $0
      if (!in_blk && l ~ /^[[:space:]]*location[[:space:]]*=[[:space:]]*\/webhook[[:space:]]*\{/) { in_blk = 1; depth = 0; blocks++ }
      if (in_blk) {
        t = l; o = gsub(/\{/, "{", t); c = gsub(/\}/, "}", t)
        # 这一行上还处在块里面（本行新开的花括号也算）：把 proxy_pass 后面的地址换掉，行里的其余部分与缩进不动
        if (depth + o > 0 && l ~ /proxy_pass[[:space:]]+/) {
          sub(/proxy_pass[[:space:]]+[^;[:space:]]+/, "proxy_pass " pass, l)
          replaced++
        }
        depth += o - c
        if (depth <= 0) in_blk = 0
      }
      print l
    }
    END { if (blocks != 1 || replaced != 1) exit 3 }' < "$SITE_REAL"
}

# webhook_pass_now：location = /webhook 那一块里现在的 proxy_pass 指令（去掉了行首空白与分号）。找不到给空串。
webhook_pass_now() { nginx_webhook_pass "$SITE_REAL"; }

# snippet_content：新链路转发规则文件的内容，写到标准输出。
snippet_content() {
  sed -e "s#__INGRESS_PORT__#$PROD_INGRESS_PORT#g" -e "s#__CONTROL_PORT__#$PROD_CONTROL_PORT#g" <<'EOF'
# ohpcd-ci:prod_cutover_nginx.sh —— 持续集成新链路的转发规则。本文件由脚本管理，请勿手改。
# 对外只开两类入口：代码平台的 webhook（/webhook/atomgit，后面可以带密钥编号）与工位用的 /runner-api/。
# 不开 /webhook/github：GitHub 仓库由工位直接登记到 GitHub（Runner 的 GitHub 任务来源），不经过这里；
# 接入层里的 GitHub webhook 来源是备用的，生产上没有启用。
# 接入层自己的管理接口（/v1/...）不在这里转发。

location ^~ /webhook/atomgit {
    proxy_pass http://127.0.0.1:__INGRESS_PORT__;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    client_max_body_size 1m;
    proxy_connect_timeout 5s;
    proxy_read_timeout 30s;
    proxy_send_timeout 30s;
}

location ~ ^/runner-api/(v1/(?:runners|credentials|healthz)(?:/|$).*)$ {
    proxy_pass http://127.0.0.1:__CONTROL_PORT__/$1$is_args$args;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_read_timeout 120s;
    proxy_send_timeout 120s;
    client_max_body_size 128m;
    proxy_request_buffering off;
}
EOF
}

# show_change <标题> <新内容>：演练时打印将要发生的差异（只读）。
show_change() {
  note "$1（- 现在的内容，+ 改动后的内容）："
  diff -u -- "$SITE_REAL" <(printf '%s\n' "$2") | sed -e '1,2d' -e 's/^/      /' || true
}

# new_file <内容>：把新内容写成站点文件所在目录下的一个临时文件（root，0644），打印它的路径。
# apply_site 用完就把它删掉；没有走到 apply_site 就退出时，由 on_exit 清理（见 cleanup_site_temps）。
new_file() {
  local f="$SITE_DIR/.ohpcd-ci-new.$$"
  printf '%s\n' "$1" > "$f" && chmod 0644 "$f" && chown root:root "$f" || { rm -f -- "$f"; die "写临时文件失败（站点文件没有改动）"; }
  printf '%s' "$f"
}

# drop_new_file <文件>：它如果是 new_file 生成的临时文件，就删掉（备份文件等别的来源不动）。
drop_new_file() {
  if [ "$(dirname -- "$1")" = "$SITE_DIR" ] && [[ "$(basename -- "$1")" == .ohpcd-ci-new.* ]]; then rm -f -- "$1"; fi
}

# cleanup_site_temps：清掉本次运行可能在站点文件所在目录留下的临时文件（正式执行时才会有）。
cleanup_site_temps() {
  [ "$PROD_DRY_RUN" = 0 ] || return 0
  [ -n "${SITE_DIR:-}" ] || return 0
  rm -f -- "$SITE_DIR/.ohpcd-ci-new.$$" "$SITE_DIR/.ohpcd-ci-site.tmp.$$"
}

# put_site_back：用本次运行的备份把站点文件换回改动之前的样子（连同它原来的属主与权限）。成功返回 0，失败返回 1。
put_site_back() { restore_saved "$PROD_RUN_DIR" "$SITE_REAL"; }

# site_manual_hint：站点文件换不回去（或换回去之后 nginx -t 不通过）时，给出手工处理的命令。
site_manual_hint() {
  warn "需要人工处理。手工把站点文件换回改动之前的样子（备份在 $PROD_RUN_DIR/files$SITE_REAL）：" >&2
  warn "  cp -a -- $PROD_RUN_DIR/files$SITE_REAL $SITE_REAL.ohpcd-restore" >&2
  warn "  chown root:root -- $SITE_REAL.ohpcd-restore && chmod 0644 -- $SITE_REAL.ohpcd-restore" >&2
  warn "  mv -f -- $SITE_REAL.ohpcd-restore $SITE_REAL" >&2
  warn "  nginx -t" >&2
  warn "（站点文件原来的属主与权限记在 $PROD_RUN_DIR/file-modes.txt 里；没有这个文件时按 root、0644 处理。）" >&2
}

# put_site_back_and_test <是哪一步没有通过>：用本次备份换回站点文件，再检查一次 nginx -t。
# 任何一步没有成功，都给出手工处理的命令并退出，不会说成「已还原」。
put_site_back_and_test() {
  local what="$1"
  if ! put_site_back; then
    site_manual_hint
    die "$what：用备份换回站点文件没有成功。磁盘上的站点文件不是改动之前的样子，nginx 仍在使用原来的配置——人工换回去之前不要重新加载或重启 nginx。"
  fi
  if ! nginx -t 2>&1 | sed 's/^/      /'; then
    site_manual_hint
    die "$what：站点文件已经换成备份里的那一份，但 nginx -t 没有通过。人工处理之前不要重新加载或重启 nginx。"
  fi
  note "已用本次备份换回站点文件（$SITE_REAL），nginx -t 通过"
}

# apply_site <新内容的文件> [keep]：备份 → 原子替换站点文件 → nginx -t → 重新加载。
#   nginx -t 没有通过：用本次备份把站点文件换回去，再检查一次 nginx -t，然后报错退出（见 put_site_back_and_test）。
#   重新加载没有成功：默认也用本次备份把站点文件换回去、再检查 nginx -t，然后报错退出。否则磁盘上是新配置、
#     nginx 里是旧配置，之后任何人重新加载或重启 nginx，新配置都会在不经内容级确认的情况下生效。
#     带 keep 时不换回去（调用处要的就是让新文件留在磁盘上），只返回 1，由调用处说明现状。
# 源文件如果是 new_file 生成的临时文件，用完就删掉。
apply_site() {
  local src="$1" keep="${2:-}" tmp
  backup_begin
  backup_file "$SITE_REAL"
  if [ "$PROD_DRY_RUN" = 1 ]; then
    printf '[演练] 用上面的新内容替换 %s，然后 nginx -t，通过后 systemctl reload nginx\n' "$SITE_REAL"
    return 0
  fi
  tmp="$SITE_DIR/.ohpcd-ci-site.tmp.$$"
  install -m 0644 -o root -g root -- "$src" "$tmp" || { drop_new_file "$src"; die "写临时文件失败（站点文件没有改动）"; }
  drop_new_file "$src"
  mv -f -- "$tmp" "$SITE_REAL" || { rm -f -- "$tmp"; die "替换站点文件失败（站点文件没有改动）"; }
  if ! nginx -t 2>&1 | sed 's/^/      /'; then
    warn "nginx -t 没有通过：用本次备份把站点文件换回改动之前的样子"
    put_site_back_and_test "nginx -t 没有通过"
    die "没有改动生效：站点文件已换回改动之前的样子，nginx -t 通过，nginx 仍在使用原来的配置。"
  fi
  note "nginx -t 通过"
  if ! systemctl reload nginx; then
    if [ "$keep" = keep ]; then
      warn "nginx 重新加载失败：磁盘上的站点文件是新的（nginx -t 通过），nginx 还在按原配置运行"
      return 1
    fi
    warn "nginx 重新加载失败：用本次备份把站点文件换回去，让磁盘上的配置与 nginx 正在使用的配置一致"
    put_site_back_and_test "nginx 重新加载失败"
    die "没有改动生效：nginx 重新加载失败，站点文件已换回改动之前的样子，nginx -t 通过，nginx 仍在使用原来的配置。查明 nginx 重新加载失败的原因之后可以重新运行本脚本。"
  fi
  sleep 1
}

# revert_site <原因>：改动已经加载、但内容级确认没有通过时，把站点文件换回备份并重新加载。
# 换回、nginx -t、重新加载三步逐个检查，哪一步没有成功就给出手工处理的命令。
revert_site() {
  set +e
  trap - EXIT
  cleanup_site_temps
  warn "!! $1：把站点文件换回备份并重新加载 nginx"
  if ! put_site_back; then
    site_manual_hint
    warn "!! 用备份换回站点文件没有成功，需要人工处理（命令见上）。备份目录：$PROD_RUN_DIR"
  elif ! nginx -t 2>/dev/null; then
    site_manual_hint
    warn "!! 站点文件已换成备份里的那一份，但 nginx -t 没有通过，需要人工处理（命令见上）。备份目录：$PROD_RUN_DIR"
  elif ! systemctl reload nginx; then
    warn "!! 站点文件已换回备份、nginx -t 通过，但 nginx 重新加载失败：nginx 还在按改动后的配置运行，磁盘上已是改动之前的配置。" >&2
    warn "   运行 systemctl reload nginx；不行时先看 nginx -t 与 systemctl status nginx 的输出。" >&2
    warn "   备份目录：$PROD_RUN_DIR" >&2
  else
    warn "已换回改动之前的站点文件，并重新加载了 nginx。备份目录：$PROD_RUN_DIR"
    warn "如果是 add-routes 这一步：规则文件 $PROD_NGINX_SNIPPET 可能已经写入，现在没有任何地方引用它，可以删除。"
  fi
  exit 1
}

# latest_run_with <文件名>：备份根目录下最近一次带着这个文件的运行目录。
latest_run_with() {
  local d latest=""
  for d in "$PROD_BACKUP_ROOT"/*/; do
    [ -f "${d}$1" ] && latest="${d%/}"
  done
  printf '%s' "$latest"
}

# confirm_webhook_live：站点文件里 POST /webhook 已经指向新链路时（正式执行）用它确认请求真的到了新链路。
#   到了 → 返回 0。
#   到不了 → 磁盘上的站点文件可能比 nginx 正在使用的配置新：先重新加载 nginx，再确认一次。
#   还是到不了 → 按回退处理：用最近一次切换留下的记录（webhook-proxy-pass-before.txt）把 POST /webhook 换回切换之前
#   的目标并重新加载 nginx，返回 1。找不到可用的记录时不改站点文件，给出人工处理的办法，以非 0 退出。
confirm_webhook_live() {
  local got rec old new_loaded=0
  got="$(webhook_probe 'http://127.0.0.1/webhook')"
  if [ "$got" = "$WEBHOOK_PROBE_WANT" ]; then
    note "[通过] POST /webhook 到了新链路的接入层：$got"
    return 0
  fi
  warn "POST /webhook 得到「$got」，没有到新链路的接入层。站点文件已经指向新链路，nginx 正在使用的可能还是旧的配置：重新加载 nginx 后再确认一次"
  backup_begin
  backup_file "$SITE_REAL"
  if systemctl reload nginx; then
    new_loaded=1
    sleep 1
    got="$(webhook_probe 'http://127.0.0.1/webhook')"
    if [ "$got" = "$WEBHOOK_PROBE_WANT" ]; then
      note "[通过] 重新加载 nginx 之后，POST /webhook 到了新链路的接入层：$got"
      log "nginx 已重新加载，正在使用磁盘上的站点文件（POST /webhook 转给新链路的接入层）。"
      report_backups
      return 0
    fi
    warn "重新加载 nginx 之后，POST /webhook 仍然得到「$got」，没有到新链路的接入层"
  else
    warn "nginx 重新加载失败（磁盘上的站点文件指向新链路，nginx 还在按原配置运行）"
  fi
  rec="$(latest_run_with "$SAVED_NAME")"
  if [ -z "$rec" ] || [ ! -f "$rec/$SAVED_NAME" ]; then
    die "找不到切换记录（$SAVED_NAME），脚本不能自动把 POST /webhook 换回去，站点文件没有改动。需要人工处理：运行 nginx -t、systemctl status nginx 查明 nginx 为什么到不了新链路的接入层，处理之后运行 bash prod_cutover_nginx.sh status 确认；也可以用 restore-site --from <备份目录> 整份还原站点文件。"
  fi
  old="$(cat -- "$rec/$SAVED_NAME")"
  case "$old" in
    proxy_pass\ *) ;;
    *) die "切换记录 $rec/$SAVED_NAME 的内容不是一条 proxy_pass 指令，脚本不能用它换回，站点文件没有改动。需要人工处理：用 restore-site --from <备份目录> 整份还原站点文件" ;;
  esac
  log "按回退处理：把 POST /webhook 换回切换之前的目标（$old，来自 $rec/$SAVED_NAME）"
  NEW_SITE="$(site_with_webhook_pass "$old")" \
    || die "改写没有成功（站点文件结构与预期不符），站点文件没有改动。需要人工处理：用 restore-site --from <备份目录> 整份还原站点文件"
  show_change "站点文件 $SITE_REAL" "$NEW_SITE"
  if apply_site "$(new_file "$NEW_SITE")" keep; then
    warn "!! POST /webhook 到不了新链路的接入层：已把它换回切换之前的目标并重新加载 nginx（$old）。webhook 入口没有切过去；查明原因之后重新运行 switch-webhook。"
  elif [ "$new_loaded" = 1 ]; then
    warn "!! POST /webhook 到不了新链路的接入层：磁盘上的站点文件已换回切换之前的目标（$old），但 nginx 重新加载失败，nginx 还在按指向新链路的配置运行。请运行 systemctl reload nginx，然后运行 bash prod_cutover_nginx.sh status 核对。"
  else
    warn "!! POST /webhook 到不了新链路的接入层：磁盘上的站点文件已换回切换之前的目标（$old），与 nginx 正在使用的配置一致。nginx 重新加载失败的原因需要人工查明，之后运行 bash prod_cutover_nginx.sh status 核对。"
  fi
  report_backups
  return 1
}

# upstream_ready：新链路要转发到的服务在监听。
upstream_ready() {
  local p="$1" who
  who="$(listener_name "$p")"
  [ -n "$who" ] || { warn "端口 $p 上没有监听：新链路还没有启动，现在改 nginx 会得到 502"; return 1; }
  note "端口 $p 上监听的进程：$who"
}

do_status() {
  log "nginx 站点文件：$PROD_NGINX_SITE（实际文件 $SITE_REAL）"
  if grep -q -F -- "$PROD_NGINX_INCLUDE" "$SITE_REAL"; then
    note "新链路的转发规则：已加入（$PROD_NGINX_INCLUDE）"
  else
    note "新链路的转发规则：未加入"
  fi
  if [ -f "$PROD_NGINX_SNIPPET" ]; then note "规则文件 $PROD_NGINX_SNIPPET：存在"; else note "规则文件 $PROD_NGINX_SNIPPET：不存在"; fi
  local now
  now="$(webhook_pass_now)"
  case "$now" in
    "$NEW_TARGET") note "POST /webhook：转给新链路的接入层（$now）" ;;
    '') note "POST /webhook：站点文件里找不到「location = /webhook」里的 proxy_pass，需要人工确认" ;;
    *) note "POST /webhook：$now（不是新链路的接入层）" ;;
  esac
  for p in "$PROD_CONTROL_PORT" "$PROD_INGRESS_PORT" 8098; do
    if port_in_use "$p"; then note "端口 $p：$(listener_name "$p")"; else note "端口 $p：空闲"; fi
  done
  if port_in_use 80; then
    # status 只读：/webhook 没有指向新链路时，不向它发请求（它通向还在服务的旧链路）
    if [ "$now" = "$NEW_TARGET" ]; then
      note "从本机经 nginx 发一个不带验签头的 POST /webhook，得到：$(webhook_probe 'http://127.0.0.1/webhook')"
    fi
    if grep -q -F -- "$PROD_NGINX_INCLUDE" "$SITE_REAL"; then
      note "同样地 POST /webhook/atomgit，得到：$(webhook_probe "http://127.0.0.1/webhook/atomgit")"
      note "GET /runner-api/v1/healthz，得到：$(http_status 'http://127.0.0.1/runner-api/v1/healthz') $(http_body 'http://127.0.0.1/runner-api/v1/healthz')"
    fi
  fi
  note "不带验签头的 POST 到新链路的接入层时，应答是「$WEBHOOK_PROBE_WANT」"
}

# ── 各个动作 ─────────────────────────────────────────────────────
case "$ACTION" in
  status)
    need_root
    do_status
    exit 0
    ;;
esac

prod_mode_line
need_root
need_cmds nginx systemctl ss curl install diff
prod_confirm_apply

# 以非 0 退出时提醒一句：规则文件可能已经写入、但站点文件里没有引用它的那一行。退出前清掉本次运行的临时文件。
on_exit() {
  local rc=$?
  cleanup_site_temps
  if [ "$rc" -ne 0 ] && [ "$PROD_DRY_RUN" = 0 ] && [ -f "$PROD_NGINX_SNIPPET" ] && [ -f "$SITE_REAL" ] \
     && ! grep -q -F -- "$PROD_NGINX_INCLUDE" "$SITE_REAL"; then
    warn "规则文件 $PROD_NGINX_SNIPPET 还在，但站点文件里没有引用它的那一行：留着不影响运行（下次 add-routes 会重写它），也可以删除"
  fi
  return "$rc"
}
trap on_exit EXIT

check_webhook_shape() {   # 「location = /webhook」这一块必须恰好有一个、里面恰好一行 proxy_pass
  local now
  now="$(webhook_pass_now)"
  [ -n "$now" ] || die "站点文件里找不到「location = /webhook」里的 proxy_pass。它的结构与预期不符，请人工处理，脚本不硬改"
  if ! site_with_webhook_pass "$now" > /dev/null; then
    die "站点文件里「location = /webhook」不是恰好一个，或者里面的 proxy_pass 不是恰好一行。请人工处理，脚本不硬改"
  fi
}

case "$ACTION" in
  add-routes)
    if grep -q -F -- "$PROD_NGINX_INCLUDE" "$SITE_REAL"; then
      log "新链路的转发规则已经加入，不重复加入。现在的状态："
      do_status
      exit 0
    fi
    upstream_ready "$PROD_INGRESS_PORT" || die "接入层没有在监听，先装好新链路（prod_install_ingress.sh）"
    upstream_ready "$PROD_CONTROL_PORT" || die "控制面没有在监听，先装好新链路（prod_install_control.sh）"
    NEW_SITE="$(site_add_routes)" || die "在站点文件里找不到监听 80 端口的 server 块。请人工确认站点文件的结构后手工加入：$PROD_NGINX_INCLUDE"
    log "将要做的改动"
    note "写入规则文件 $PROD_NGINX_SNIPPET："
    snippet_content | sed 's/^/      /'
    show_change "站点文件 $SITE_REAL" "$NEW_SITE"
    if [ "$PROD_DRY_RUN" = 1 ]; then
      log "演练结束：没有改动任何东西。确认无误后加 --apply 执行。"
      exit 0
    fi
    backup_begin
    [ -d "$(dirname "$PROD_NGINX_SNIPPET")" ] || run install -d -m 0755 -o root -g root "$(dirname "$PROD_NGINX_SNIPPET")"
    backup_file "$PROD_NGINX_SNIPPET"
    snippet_content > "$PROD_NGINX_SNIPPET.ohpcd-tmp" && chmod 0644 "$PROD_NGINX_SNIPPET.ohpcd-tmp" \
      && mv -f -- "$PROD_NGINX_SNIPPET.ohpcd-tmp" "$PROD_NGINX_SNIPPET" || die "写规则文件 $PROD_NGINX_SNIPPET 失败"
    apply_site "$(new_file "$NEW_SITE")"
    got="$(webhook_probe 'http://127.0.0.1/webhook/atomgit')"
    if [ "$got" != "$WEBHOOK_PROBE_WANT" ]; then revert_site "POST /webhook/atomgit 得到「$got」，没有到新链路的接入层"; fi
    note "[通过] POST /webhook/atomgit 到了新链路的接入层：$got"
    got="$(http_status 'http://127.0.0.1/runner-api/v1/healthz')"
    if [ "$got" != 200 ] || [ "$(http_body 'http://127.0.0.1/runner-api/v1/healthz')" != "$PROD_WANT_HEALTH" ]; then
      revert_site "GET /runner-api/v1/healthz 得到 $got，没有到新链路的控制面"
    fi
    note "[通过] GET /runner-api/v1/healthz 到了新链路的控制面（正文 $PROD_WANT_HEALTH）"
    if [ "$(webhook_pass_now)" = "$NEW_TARGET" ]; then
      warn "站点文件里 POST /webhook 的转发目标已经是新链路的接入层：这不是本脚本上一次运行记录的状态，请核对"
    else
      note "POST /webhook（旧链路的入口）这次没有改，仍然转给：$(webhook_pass_now)"
    fi
    log "新链路的入口已加入。站点文件的备份：$PROD_RUN_DIR/files$SITE_REAL"
    report_backups
    ;;

  switch-webhook)
    check_webhook_shape
    upstream_ready "$PROD_INGRESS_PORT" || die "接入层没有在监听，不能把 webhook 切过去"
    NOW="$(webhook_pass_now)"
    if [ "$NOW" = "$NEW_TARGET" ]; then
      # 站点文件已经指向新链路：不改站点文件，但不能只看文件就说「已经切换」——上一次运行可能在重新加载 nginx 这一步失败，
      # nginx 里还是旧配置。仍然发一次确认请求；到不了新链路时重新加载 nginx 再确认，还到不了就按回退处理。
      log "站点文件里 POST /webhook 已经转给新链路的接入层，不需要再改站点文件。下面确认请求确实到了新链路。"
      if [ "$PROD_DRY_RUN" = 1 ]; then
        got="$(webhook_probe 'http://127.0.0.1/webhook')"
        if [ "$got" = "$WEBHOOK_PROBE_WANT" ]; then
          note "POST /webhook 现在得到：$got（请求到了新链路的接入层）"
        else
          note "POST /webhook 现在得到：${got:-（没有应答）}（没有到新链路的接入层）"
          printf '[演练] 正式执行时：先重新加载 nginx，再确认一次；仍然到不了，就把 POST /webhook 换回最近一次切换记录的目标（webhook-proxy-pass-before.txt）\n'
        fi
        log "演练结束：没有改动任何东西。"
        exit 0
      fi
      if confirm_webhook_live; then exit 0; fi
      exit 1
    fi
    NEW_SITE="$(site_with_webhook_pass "$NEW_TARGET")" || die "改写没有成功（站点文件结构与预期不符），没有改动任何东西"
    log "将要做的改动"
    note "POST /webhook 的转发目标：$NOW  →  $NEW_TARGET"
    show_change "站点文件 $SITE_REAL" "$NEW_SITE"
    if [ "$PROD_DRY_RUN" = 1 ]; then
      log "演练结束：没有改动任何东西。确认无误后加 --apply 执行。"
      exit 0
    fi
    backup_begin
    printf '%s\n' "$NOW" > "$PROD_RUN_DIR/$SAVED_NAME"
    apply_site "$(new_file "$NEW_SITE")"
    got="$(webhook_probe 'http://127.0.0.1/webhook')"
    if [ "$got" != "$WEBHOOK_PROBE_WANT" ]; then revert_site "POST /webhook 得到「$got」，没有到新链路的接入层"; fi
    note "[通过] POST /webhook 到了新链路的接入层：$got"
    log "webhook 入口已切到新链路。切换之前的目标（$NOW）记录在 $PROD_RUN_DIR/$SAVED_NAME；切回用 restore-webhook。"
    note "旧链路从现在起不再收到经 /webhook 进来的新事件。旧链路的服务、数据都没有动。"
    report_backups
    ;;

  restore-webhook)
    check_webhook_shape
    if [ -z "$FROM" ]; then FROM="$(latest_run_with "$SAVED_NAME")"; fi
    [ -n "$FROM" ] && [ -f "$FROM/$SAVED_NAME" ] || die "找不到记录着切换之前转发目标的备份文件。用 restore-site --from <备份目录> 整份还原站点文件"
    OLD="$(cat -- "$FROM/$SAVED_NAME")"
    case "$OLD" in
      proxy_pass\ *) ;;
      *) die "备份文件 $FROM/$SAVED_NAME 的内容不是一条 proxy_pass 指令，不能用它还原" ;;
    esac
    NOW="$(webhook_pass_now)"
    log "将要做的改动"
    note "POST /webhook 的转发目标：$NOW  →  $OLD（来自 $FROM/$SAVED_NAME）"
    NEW_SITE="$(site_with_webhook_pass "$OLD")" || die "改写没有成功，没有改动任何东西"
    show_change "站点文件 $SITE_REAL" "$NEW_SITE"
    if [ "$PROD_DRY_RUN" = 1 ]; then
      log "演练结束：没有改动任何东西。确认无误后加 --apply 执行。"
      exit 0
    fi
    apply_site "$(new_file "$NEW_SITE")"
    [ "$(webhook_pass_now)" = "$OLD" ] || revert_site "站点文件里的转发目标与期望的不一致"
    note "[通过] POST /webhook 的转发目标已恢复为：$OLD"
    # 切回之后不再向 /webhook 发请求：它现在通向旧链路
    log "webhook 入口已切回切换之前的目标。新链路的入口（/webhook/atomgit、/webhook/github、/runner-api/）仍然保留。"
    report_backups
    ;;

  remove-routes)
    if ! grep -q -F -- "$PROD_NGINX_INCLUDE" "$SITE_REAL"; then
      log "新链路的转发规则没有加入过，不需要撤。"
      exit 0
    fi
    NOW="$(webhook_pass_now)"
    [ "$NOW" != "$NEW_TARGET" ] || die "POST /webhook 现在还转给新链路的接入层。先用 restore-webhook 切回去，再撤规则"
    NEW_SITE="$(site_remove_routes)" || die "没有在站点文件里找到要撤掉的两行（标记行与 include 行），请人工处理"
    log "将要做的改动"
    show_change "站点文件 $SITE_REAL" "$NEW_SITE"
    note "删除规则文件 $PROD_NGINX_SNIPPET（先备份）"
    if [ "$PROD_DRY_RUN" = 1 ]; then
      log "演练结束：没有改动任何东西。确认无误后加 --apply 执行。"
      exit 0
    fi
    apply_site "$(new_file "$NEW_SITE")"
    backup_file "$PROD_NGINX_SNIPPET"
    rm -f -- "$PROD_NGINX_SNIPPET" "$PROD_NGINX_SNIPPET.ohpcd-tmp"
    log "新链路的转发规则已撤掉。GET /runner-api/v1/healthz 现在得到：$(http_status 'http://127.0.0.1/runner-api/v1/healthz')"
    report_backups
    ;;

  restore-site)
    [ -n "$FROM" ] || die "要用 --from 指定备份目录（/var/backups/ohpcd-scheduler/<时间戳>-<进程号>/）"
    SAVED="$FROM/files$SITE_REAL"
    [ -f "$SAVED" ] || die "备份目录 $FROM 里没有站点文件的备份（应为 $SAVED）"
    log "将要做的改动"
    note "把站点文件 $SITE_REAL 换成 $SAVED"
    show_change "站点文件 $SITE_REAL（+ 是备份里的内容）" "$(cat -- "$SAVED")"
    if [ "$PROD_DRY_RUN" = 1 ]; then
      log "演练结束：没有改动任何东西。确认无误后加 --apply 执行。"
      exit 0
    fi
    apply_site "$SAVED"
    log "站点文件已还原成 $SAVED。现在的状态："
    do_status
    report_backups
    ;;
esac
