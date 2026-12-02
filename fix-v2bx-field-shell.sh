#!/usr/bin/env bash
# Debian 12/13: Bash + awk + standard system utilities. No Python/jq/perl.
# sudo bash fix-v2bx-field-shell.sh [--check] [--config-dir /etc/V2bX]
# All installed/loaded v2bx_*.service units are restarted, including stopped units.
set -Eeuo pipefail
umask 077
export LC_ALL=C

config_dir=/etc/V2bX
check_only=0
while (($#)); do
  case "$1" in
    --check) check_only=1; shift ;;
    --config-dir)
      (($# >= 2)) || { printf '%s\n' '--config-dir 缺少目录参数' >&2; exit 1; }
      config_dir=$2; shift 2 ;;
    -h|--help)
      printf '%s\n' '用法：sudo bash fix-v2bx-field-shell.sh [--check] [--config-dir /etc/V2bX]'
      exit 0 ;;
    *) printf '未知参数：%s\n' "$1" >&2; exit 1 ;;
  esac
done
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
for tool in awk find sort mktemp cp mv cmp sha256sum stat chmod chown touch readlink systemctl date rm mkdir sleep; do
  command -v "$tool" >/dev/null 2>&1 || die "系统缺少命令：$tool"
done
if (( !check_only && EUID != 0 )); then die '请使用 root 或 sudo 执行'; fi
[[ -d "$config_dir" ]] || die "配置目录不存在：$config_dir"
config_dir=$(readlink -f -- "$config_dir")
[[ "$config_dir" != / ]] || die '不能将 / 作为配置目录'

stage=$(mktemp -d -t v2bx-field-fix.XXXXXXXX)
tmp_file=
cleanup() {
  [[ -z "$tmp_file" ]] || rm -f -- "$tmp_file"
  # Only the exact private directory returned by mktemp is removed.
  if [[ -d "$stage" && "$stage" != / && "${stage##*/}" == v2bx-field-fix.* ]]; then
    rm -rf -- "$stage"
  fi
}
trap cleanup EXIT

# A small awk JSON/JSONC parser changes only keys of xray objects in Cores[].
# It preserves text/comments and values; a missing final newline is normalized.
cat > "$stage/rewrite.awk" <<'AWK'
function bad(message) {
    printf "配置检查失败：%s（字节位置 %d）\n", message, pos > "/dev/stderr"
    failed=1
    exit 2
}
function nexttoken(    c,start,e,n,tail) {
    while (pos<=length(src)) {
        c=substr(src,pos,1)
        if (c ~ /^[ \t\r\n]$/) {pos++; continue}
        if (substr(src,pos,2)=="//") {
            while (pos<=length(src) && substr(src,pos,1)!="\n") pos++
            continue
        }
        if (substr(src,pos,2)=="/*") {
            e=index(substr(src,pos+2),"*/")
            if (!e) bad("未结束的块注释")
            pos+=e+3
            continue
        }
        break
    }
    begin=pos; token=""; val=""
    if (pos>length(src)) {token="eof"; return}
    c=substr(src,pos,1)
    if (c ~ /^[{}\[\]:,]$/) {token=c; pos++; return}
    if (c=="\"") {
        start=++pos
        while (pos<=length(src)) {
            c=substr(src,pos,1)
            if (c=="\"") {val=substr(src,start,pos-start); token="string"; pos++; return}
            if (c ~ /[[:cntrl:]]/) bad("字符串含未转义控制字符")
            if (c=="\\") {
                pos++; e=substr(src,pos,1)
                if (e=="u") {
                    tail=substr(src,pos+1,4)
                    if (length(tail)!=4 || tail ~ /[^0-9a-fA-F]/) bad("无效 Unicode 转义")
                    pos+=4
                } else if (e !~ /^["\\\/bfnrt]$/) bad("无效字符串转义")
            }
            pos++
        }
        bad("字符串未结束")
    }
    tail=substr(src,pos)
    if (match(tail,/^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/)) {
        token="number"; pos+=RLENGTH; return
    }
    if (match(tail,/^(true|false|null)/)) {token="literal"; pos+=RLENGTH; return}
    bad("无法识别的 JSON 内容")
}
function value(role,    id,key,where,oid,kind) {
    depth++
    if (depth>128) bad("嵌套层数过多")
    if (token=="{") {
        oid=++objects
        id=0
        if (role=="core") id=++cores
        nexttoken()
        if (token!="}") while (1) {
            if (token!="string") bad("对象字段名应为字符串")
            key=val; where=begin
            if (index(key,"\\")) bad("字段名包含转义，请人工检查")
            if (seen[oid SUBSEP key]++) bad("存在重复字段")
            nexttoken()
            if (token!=":") bad("字段后缺少冒号")
            nexttoken()
            if (id && key=="Type" && token=="string") types[id]=val
            if (id && key=="ConnectionConfig") {
                oldpos[id]=where
                oldobject[id]=(token=="{")
            }
            if (id && key=="XrayConnectionConfig") hasnew[id]=1
            if (role=="root" && key=="Cores") {
                if (token!="[") bad("Cores 应为数组")
                value("cores")
            } else value("")
            if (token=="}") break
            if (token!=",") bad("字段之间缺少逗号")
            nexttoken()
            if (token=="}") break
        }
        nexttoken()
    } else if (token=="[") {
        nexttoken()
        if (token!="]") while (1) {
            if (role=="cores" && token!="{") bad("Cores 中的条目应为对象")
            value(role=="cores" ? "core" : "")
            if (token=="]") break
            if (token!=",") bad("数组条目之间缺少逗号")
            nexttoken()
            if (token=="]") break
        }
        nexttoken()
    } else if (token=="string" || token=="number" || token=="literal") nexttoken()
    else bad("缺少有效的字段值")
    depth--
}
{ src=src $0 "\n" }
END {
    if (failed) exit 2
    pos=1
    if (substr(src,1,3)==sprintf("%c%c%c",239,187,191)) pos=4
    nexttoken(); value("root")
    if (token!="eof") bad("JSON 末尾存在多余内容")
    changes=0
    for (i=1;i<=cores;i++) if (types[i]=="xray" && oldpos[i]) {
        if (hasnew[i]) bad("同一个 Xray 配置同时存在新旧字段，拒绝自动修改")
        if (!oldobject[i]) bad("ConnectionConfig 应为对象")
        changes++
    }
    if (!changes) exit 0
    last=1; result=""
    for (i=1;i<=cores;i++) if (types[i]=="xray" && oldpos[i]) {
        result=result substr(src,last,oldpos[i]-last) "\"XrayConnectionConfig\""
        last=oldpos[i]+length("\"ConnectionConfig\"")
    }
    printf "%s", result substr(src,last)
    exit 10
}
AWK

# Enumerate before editing; never depend on the shell expanding a systemd glob.
systemctl list-unit-files --type=service --no-legend --no-pager 'v2bx_*.service' > "$stage/installed" || die '无法读取服务列表'
systemctl list-units --all --type=service --plain --no-legend --no-pager 'v2bx_*.service' > "$stage/loaded" || die '无法读取已加载服务列表'
awk '$1 ~ /^v2bx_.*\.service$/ { print $1 }' "$stage/installed" "$stage/loaded" | sort -u > "$stage/units"
mapfile -t units < "$stage/units"
((${#units[@]})) || die '没有找到 v2bx_*.service，尚未修改任何配置'

find "$config_dir" \
  -type d \( -name '.field-fix-backups' -o -name 'backup' -o -name 'backups' -o -name 'bak' -o -name '.git' \) -prune -o \
  -type f -name '*.json' ! -name '*.bak.json' ! -name '*.backup.json' ! -name '*.old.json' -print0 \
  > "$stage/files" || die '无法枚举配置文件'

declare -a files=() staged=() originals=() hashes=() backups=() written=()
index=0
while IFS= read -r -d '' file; do
  # DNS/routes and other JSON files without a Cores member are not candidates.
  if ! awk '/"Cores"/ {found=1} END {exit !found}' "$file"; then continue; fi
  index=$((index+1))
  cp -- "$file" "$stage/original-$index" || die "读取配置失败：$file"
  if awk -f "$stage/rewrite.awk" "$stage/original-$index" > "$stage/new-$index"; then status=0; else status=$?; fi
  case "$status" in
    0) ;;
    10)
      files+=("$file"); originals+=("$stage/original-$index"); staged+=("$stage/new-$index")
      sum=$(sha256sum < "$stage/original-$index"); hashes+=("${sum%% *}") ;;
    *) die "请先处理此配置，所有配置均未改动：$file" ;;
  esac
done < "$stage/files"

printf '需要修改 %d 个文件；将重启 %d 个服务。\n' "${#files[@]}" "${#units[@]}"
for file in "${files[@]}"; do printf '[将修正] %s\n' "$file"; done
printf '%s\n' '以下匹配服务都会重启，原本停止的也会启动：'
printf '  %s\n' "${units[@]}"
if ((check_only)); then printf '%s\n' '预览结束，未修改配置、未重启服务。'; exit 0; fi

backup_root=
if ((${#files[@]})); then
  base="$config_dir/.field-fix-backups"
  [[ ! -L "$base" ]] || die '备份目录是符号链接，拒绝写入'
  mkdir -p -- "$base"; chmod 700 -- "$base"
  backup_root=$(mktemp -d "$base/$(date -u +%Y%m%dT%H%M%SZ)-shell.XXXXXXXX")
  printf '%s\n' "备份目录：$backup_root"
  for i in "${!files[@]}"; do
    file=${files[i]}
    [[ ! -L "$file" ]] || die "配置变成了符号链接，尚未改写：$file"
    cmp -s -- "$file" "${originals[i]}" || die "配置在检查后变化，尚未改写：$file"
    backup="$backup_root/${file#"$config_dir"/}"
    mkdir -p -- "${backup%/*}"
    cp -a -- "$file" "$backup"
    cmp -s -- "$backup" "${originals[i]}" || die "备份校验失败：$file"
    backups+=("$backup")
    printf '%s\t%s\t%s\n' "$file" "$backup" "${hashes[i]}" >> "$backup_root/manifest.tsv"
  done
fi

restore_written() {
  local i file restore failed=0
  trap - ERR INT TERM
  set +e
  for i in "${written[@]}"; do
    file=${files[i]}
    restore=$(mktemp "${file%/*}/.v2bx-field-restore.XXXXXXXX") || { failed=1; continue; }
    if cp -a -- "${backups[i]}" "$restore" && mv -fT -- "$restore" "$file"; then
      printf '[已恢复] %s\n' "$file" >&2
    else
      failed=1; printf '[恢复失败] %s，备份：%s\n' "$file" "${backups[i]}" >&2
      rm -f -- "$restore"
    fi
  done
  printf '%s\n' '写入未完成，未执行批量重启；请检查上方恢复结果。' >&2
  exit 1
}

trap restore_written ERR INT TERM
for i in "${!files[@]}"; do
  file=${files[i]}
  [[ ! -L "$file" ]] && cmp -s -- "$file" "${originals[i]}" || { printf '配置在检查后变化：%s\n' "$file" >&2; restore_written; }
  tmp_file=$(mktemp "${file%/*}/.v2bx-field-fix.XXXXXXXX")
  cp -a -- "$file" "$tmp_file"
  cat -- "${staged[i]}" > "$tmp_file"
  cmp -s -- "$tmp_file" "${staged[i]}"
  written+=("$i")
  mv -fT -- "$tmp_file" "$file"
  tmp_file=
  cmp -s -- "$file" "${staged[i]}"
  printf '[已修正] %s\n' "$file"
done
trap - ERR INT TERM

failed=0
for unit in "${units[@]}"; do
  printf '[重启] %s\n' "$unit"
  healthy=0
  if systemctl restart "$unit"; then
    for ((attempt=0;attempt<15;attempt++)); do
      if systemctl is-active --quiet "$unit"; then healthy=1; break; fi
      sleep 1
    done
  fi
  if ((healthy)); then
    printf '[运行正常] %s\n' "$unit"
  else
    failed=1
    printf '[未确认正常] %s；查看：journalctl -u %s -n 60 --no-pager\n' "$unit" "$unit" >&2
  fi
done
if ((failed)); then
  printf '%s\n' '配置修改已保留，但部分服务未确认启动成功。' >&2
  [[ -z "$backup_root" ]] || printf '原文件备份：%s\n' "$backup_root" >&2
  exit 1
fi
printf '完成：修正 %d 个文件，%d 个服务均已启动；原配置数值保持不变。\n' "${#files[@]}" "${#units[@]}"
printf '%s\n' '本脚本不升级内核，也不修改 HAProxy。'
