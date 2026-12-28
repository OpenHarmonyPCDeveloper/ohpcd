#!/usr/bin/env bash
# credential_inventory.sh —— 清点一台机器上的凭据与密钥：只输出数量与指纹，不输出任何取值。只读：不改文件、不改库。
#
# 用法（在服务器上以 root 运行）：
#   bash credential_inventory.sh [环境文件 …]
#   不给环境文件时，按生产的布局读 /etc/ohpcd-scheduler/ 下的 control.env、ingress.env、verifier.env。
#   测试机上写成：
#     bash credential_inventory.sh /etc/ohpcd-control/control-go-main.env /etc/ohpcd-webhook/engine-go.env
#
# 输出两部分。每次切换（升级、回退）前后各运行一次，把两次的输出逐行比较：应当完全相同。
#   1. 环境文件里属于凭据的配置项——名字以 SECRET、TOKEN、KEY、PASSWORD 结尾，或者名字里有 TOKEN、SECRET，
#      或者是 DB_URL（连接串里带着口令）：每一项一行，写文件名、配置项名、取值的 SHA-256 前 16 位十六进制。
#      服务令牌的写法是「名字:令牌,…」，另写出条数。取值不离开这个脚本。
#   2. 控制面所用的库里存着凭据的几张表：每张表一行，写行数与指纹。指纹由数据库自己算——把这一列的全部取值
#      按取值排序后拼起来做 SHA-256，取前 16 位十六进制；取值不离开数据库。
#
# 连库的办法与升级脚本相同：以 postgres 的身份经本机 peer 认证只读查询，不用连接串。库名用环境变量
# OHPCD_CONTROL_DB 指定（缺省 ohpcd_control）。
# 退出码：0 全部查到；1 有没查到的（哪一行没查到会写出来）；2 用法不对或缺少命令。
#
# 表与列的清单（凭据的密文或摘要所在的列）：
#   worker_credentials.token_hash、task_credentials.token_hash（只数未吊销的记录，原因见下面 tables 一处的注释）、
#   join_tickets.secret_hash、
#   secrets.ciphertext、repo_forge_tokens.ciphertext、repository_webhook_keys.ciphertext 与 fingerprint、
#   repo_access_request_tokens.ciphertext
set -uo pipefail
export LC_ALL=C.UTF-8

DB="${OHPCD_CONTROL_DB:-ohpcd_control}"
missing=0

for c in sha256sum psql; do
  command -v "$c" >/dev/null 2>&1 || { echo "!! 缺少命令：$c" >&2; exit 2; }
done

# secret_key <配置项名>：这个名字是不是凭据（名字以 SECRET、TOKEN、TOKENS、KEY、PASSWORD、DB_URL 结尾的，
# 或者名字里有 _SECRET_、ENCRYPTION_KEY、CREDENTIAL_ 的；像 WORKER_TOKEN_MAX_LINEAGE_DAYS 这种只是名字里带着 TOKEN 的设置不算）
secret_key() {
  case "$1" in
    *SECRET|*TOKEN|*TOKENS|*KEY|*PASSWORD|*PASSWD|*DB_URL) return 0 ;;
    *_SECRET_*|*ENCRYPTION_KEY|*CREDENTIAL_*) return 0 ;;
    *) return 1 ;;
  esac
}

# strip_quotes <取值>：环境文件里带引号的写法，去掉首尾成对的单引号或双引号（同 systemd 的读法）
strip_quotes() {
  local v="$1"
  if [ "${#v}" -ge 2 ]; then
    case "$v" in
      \"*\") v="${v#\"}"; v="${v%\"}" ;;
      \'*\') v="${v#\'}"; v="${v%\'}" ;;
    esac
  fi
  printf '%s' "$v"
}

echo "== 时间：$(date '+%F %T %z')"
echo "== 1. 环境文件里属于凭据的配置项（指纹 = 取值的 SHA-256 前 16 位）"
if [ "$#" -eq 0 ]; then
  set -- /etc/ohpcd-scheduler/control.env /etc/ohpcd-scheduler/ingress.env /etc/ohpcd-scheduler/verifier.env
fi
for f in "$@"; do
  if [ ! -r "$f" ]; then
    echo "   !! 读不了环境文件：$f"
    missing=1
    continue
  fi
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    k="${line%%=*}"
    [ "$k" != "$line" ] || continue
    case "$k" in *[!A-Za-z0-9_]*) continue ;; esac
    secret_key "$k" || continue
    v="$(strip_quotes "${line#*=}")"
    n=$((n + 1))
    fp="$(printf '%s' "$v" | sha256sum | cut -c1-16)"
    case "$k" in
      *SERVICE_TOKENS|*TOKENS)
        count="$(printf '%s' "$v" | tr ',' '\n' | grep -c . || true)"
        printf '   %s  %s  条数=%s  指纹=%s\n' "$f" "$k" "$count" "$fp" ;;
      *) printf '   %s  %s  指纹=%s\n' "$f" "$k" "$fp" ;;
    esac
  done < "$f"
  echo "   $f：属于凭据的配置项 $n 项"
done

echo "== 2. 库 $DB 里存着凭据的表（指纹由数据库计算：全部取值排序后拼接做 SHA-256，取前 16 位）"
# 每一项是「表|列|类型|条件」：类型是 text 或 bytea（bytea 先转成十六进制再算）；条件可以不写，写了就只数满足它的行。
# task_credentials 只数未吊销的记录：控制面每次启动以后的第一轮巡检会把已吊销的记录清理掉（系统审计链上记 task_credentials.pruned），
# 连已吊销的一起数的话，每次升级、回退之后这一行都会与升级以前不同，而那是正常的清理，不是凭据出了问题。
# 清单一行一项（条件里可以带空格，所以不按空格拆）
tables="worker_credentials|token_hash|text
task_credentials|token_hash|text|status <> 'revoked'
join_tickets|secret_hash|text
secrets|ciphertext|bytea
repo_forge_tokens|ciphertext|bytea
repository_webhook_keys|ciphertext|bytea
repository_webhook_keys|fingerprint|text
repo_access_request_tokens|ciphertext|bytea"
while IFS= read -r spec; do
  [ -n "$spec" ] || continue
  IFS='|' read -r t c kind cond <<< "$spec"
  if [ "$kind" = bytea ]; then expr="encode($c, 'hex')"; else expr="$c"; fi
  if [ "$(runuser -u postgres -- psql -X -At -d "$DB" -c "select to_regclass('$t') is null" 2>/dev/null | head -n 1)" = t ]; then
    echo "   $t.$c：库里没有这张表"
    missing=1
    continue
  fi
  out="$(runuser -u postgres -- psql -X -At -d "$DB" -c "
    SELECT 'rows=' || count(*) || ' nulls=' || count(*) FILTER (WHERE $c IS NULL) || ' fp=' ||
           left(encode(sha256(convert_to(coalesce(string_agg($expr, ',' ORDER BY $expr), ''), 'UTF8')), 'hex'), 16)
    FROM $t${cond:+ WHERE $cond}" 2>&1 | head -n 2)"
  note=""
  [ -z "$cond" ] || note="（只数「$cond」的记录）"
  if [ -n "$out" ] && printf '%s' "$out" | grep -q '^rows=[0-9]* nulls=[0-9]* fp=[0-9a-f]*$'; then
    echo "   $t.$c  $out$note"
  else
    echo "   !! $t.$c$note 没有查到（$(printf '%s' "$out" | head -n 1 | cut -c1-120)）"
    missing=1
  fi
done <<< "$tables"
if [ "$missing" = 0 ]; then echo "== 全部查到"; else echo "== 有没查到的（见上）"; fi
[ "$missing" = 0 ]
