#!/usr/bin/env bash
# V2bX SOCKS format repair: Bash 4.2+ and jq, no Python.
# Suitable for the newer Xray cores affected by legacy servers/users settings.
# Public distribution: this file contains no server credentials.
# Run: bash fix-v2bx-socks-lite.sh
# Preview: bash fix-v2bx-socks-lite.sh --dry-run
# Backups stay local; this script does not upload any configuration.
set -Eeuo pipefail
umask 077

say() { printf '%s\n' "$*"; }
die() { say "错误：$*" >&2; exit 1; }

usage() {
  cat <<'HELP'
用法：bash fix-v2bx-socks-lite.sh [选项]
  --dry-run       只预览，不修改配置、安装软件或重启服务
  --root DIR      指定配置根目录，可重复；默认 /etc/V2bX 和 /etc/v2bx
  --wait SECONDS  每个服务等待启动的秒数，默认 180，最少 15
  --no-install    缺少 jq 时直接退出，不自动安装
  -h, --help      显示帮助

默认执行：查找出站配置 -> 校验 -> 备份 -> 转换 -> 重启 -> 检查监听与日志。
已修复的配置自动跳过；停止中的服务保持停止。
多上游、多账号、字段冲突和无法匹配服务的文件会跳过并提示。
若服务启动超时，保留新配置及备份，报告待检查，不自动回退到旧格式。
HELP
}

ensure_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  (( dry_run == 0 && install_jq == 1 )) ||
    die '缺少 jq。请先通过系统软件源安装 jq，再运行预览或修复。'
  say '缺少 jq，正在通过系统软件源安装……'
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq &&
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends jq ||
      die 'jq 安装失败'
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y jq || die 'jq 安装失败'
  elif command -v yum >/dev/null 2>&1; then
    yum install -y jq || die 'jq 安装失败'
  elif command -v zypper >/dev/null 2>&1; then
    zypper --non-interactive install jq || die 'jq 安装失败'
  elif command -v pacman >/dev/null 2>&1; then
    pacman -S --noconfirm --needed jq || die 'jq 安装失败'
  else
    die '无法识别包管理器，请先自行安装 jq。'
  fi
  command -v jq >/dev/null 2>&1 || die '安装后仍未找到 jq'
}

cleanup() {
  if [[ -n ${write_temp:-} && $write_temp == */.v2bx-socks-write.* ]]; then
    rm -f -- "$write_temp"
  fi
  if [[ -n ${work:-} && -n ${temp_base:-} && $work == "$temp_base"/v2bx-socks-fix.* ]]; then
    rm -rf -- "$work"
  fi
}

inside_roots() {
  local path=$1 root
  for root in "${roots[@]}"; do
    [[ $path == "$root/"* ]] && return 0
  done
  return 1
}

is_excluded() {
  local path="/${1,,}/"
  case "$path" in
    */backups/*|*/backup/*|*/bak/*|*/archive/*|*/archives/*|*/socks-fix-*/*|*/backup-*/*|*/.git/*)
      return 0 ;;
  esac
  return 1
}

safe_path() {
  [[ $1 != *$'\n'* && $1 != *$'\r'* && $1 != *$'\t'* ]]
}

prepare_filter() {
  cat >"$work/migrate.jq" <<'JQ'
def convert:
  if type != "object" then error("outbound must be object")
  elif .protocol != "socks" then .
  elif (.settings | type) != "object" then error("invalid SOCKS settings")
  elif (.settings | has("servers") | not) then .
  else
    .settings as $settings |
    if ($settings.servers | type) != "array" then error("servers must be array")
    elif ($settings.servers | length) != 1 then error("exactly one server required")
    else
      $settings.servers[0] as $server |
      if ($server | type) != "object" then error("invalid server")
      elif (($server | keys) - ["address","port","users"] | length) > 0 then error("unknown server fields")
      elif ($server.address | type) != "string" then error("address missing")
      elif ($server.address | test("\\S") | not) then error("address empty")
      elif ($server.port | type) != "number" then error("invalid port")
      elif ($server.port < 1 or $server.port > 65535 or $server.port != ($server.port | floor)) then error("invalid port")
      else
        (if $server | has("users") then $server.users else [] end) as $users |
        if ($users | type) != "array" then error("users must be array")
        elif ($users | length) > 1 then error("multiple users need manual migration")
        else
          (if ($users | length) == 1 then $users[0] else {} end) as $user |
          if ($user | type) != "object" then error("invalid user")
          elif (($user | keys) - ["user","pass","level","email"] | length) > 0 then error("unknown user fields")
          elif any($user | to_entries[]; (.key == "user" or .key == "pass" or .key == "email") and (.value | type) != "string") then error("invalid credential type")
          elif ($user | has("level")) and (($user.level | type) != "number") then error("invalid level")
          elif ($user | has("level")) and ($user.level < 0 or $user.level != ($user.level | floor)) then error("invalid level")
          else
            ({address:$server.address, port:$server.port} + $user) as $fields |
            ($settings | del(.servers)) as $flat |
            if any($fields | to_entries[]; . as $kv | ($flat | has($kv.key)) and ($flat[$kv.key] != $kv.value))
            then error("conflicting old and new settings")
            else .settings = ($flat + $fields) end
          end
        end
      end
    end
  end;
if length != 1 then error("expected one JSON document")
elif (.[0] | type) != "array" then error("expected outbound array")
else .[0] |
  if any(.. | numbers; . > 9007199254740991 or . < -9007199254740991)
  then error("large numbers require manual migration")
  else
    . as $original | map(convert) as $converted |
    {count: ([$original[] | select(type == "object" and .protocol == "socks") |
              .settings | select(type == "object") | select(has("servers"))] | length),
     outbounds: $converted}
  end
end
JQ
}

register_unit() {
  [[ -n $u_id && -n $u_exec ]] || return 0
  [[ -z ${seen_units[$u_id]:-} ]] || return 0
  seen_units["$u_id"]=1
  local cfg='' candidate path
  local config_re="(^|[[:space:]])(--config|-config|-c)(=|[[:space:]]+)(\"[^\"]+\"|'[^']+'|[^[:space:];{}]+)"
  if [[ $u_exec =~ $config_re ]]; then
    cfg=${BASH_REMATCH[4]}
    if [[ $cfg == \"*\" || $cfg == \'*\' ]]; then cfg=${cfg:1:${#cfg}-2}; fi
    [[ $cfg != *'\'* && $cfg != *'%'* && $cfg != *'$'* ]] || return 0
    if [[ $cfg != /* ]]; then
      [[ $u_work == /* ]] || return 0
      cfg="$u_work/$cfg"
    fi
  elif [[ $u_exec =~ path=([^[:space:];]+) ]] &&
       [[ ${BASH_REMATCH[1]##*/} == V2bX || ${BASH_REMATCH[1]##*/} == v2bx ]]; then
    cfg=/etc/V2bX/config.json
  else
    return 0
  fi
  safe_path "$cfg" || return 0
  cfg=$(readlink -f -- "$cfg") || return 0
  inside_roots "$cfg" || return 0
  is_excluded "$cfg" && return 0
  if [[ ! -f $cfg ]]; then
    say "[待检查] $u_id：找不到 config.json"
    skipped=$((skipped + 1)); return 0
  fi
  if ! jq -s -j '
    if length != 1 or (.[0]|type) != "object" then error("invalid config") else
      .[0].Cores[]? | select(.Type == "xray") |
      .OutboundConfigPath | select(type == "string" and length > 0) |
      if any(explode[]; . < 32) then error("unsupported path") else . + "\u0000" end
    end' "$cfg" >"$work/core-paths" 2>"$work/jq-error"; then
    say "[待检查] $u_id：节点配置无法解析"
    skipped=$((skipped + 1)); return 0
  fi
  while IFS= read -r -d '' candidate; do
    path=$candidate
    if [[ $path != /* ]]; then
      if [[ $u_work != /* ]]; then
        say "[待检查] $u_id：出站使用相对路径，但工作目录不明确"
        skipped=$((skipped + 1)); continue
      fi
      path="$u_work/$path"
    fi
    if [[ -L $path ]]; then
      say "[跳过] $u_id：出站文件为符号链接，请手动核对"
      skipped=$((skipped + 1)); continue
    fi
    path=$(readlink -f -- "$path") || continue
    safe_path "$path" || continue
    is_excluded "$path" && continue
    file_seen["$path"]=1
    file_units["$path"]="${file_units[$path]:-} $u_id"
  done <"$work/core-paths"
}

discover() {
  local root path unit line key value
  for root in "${roots[@]}"; do
    while IFS= read -r -d '' path; do
      safe_path "$path" || continue
      file_seen["$path"]=1
    done < <(find "$root" \( -type d \( -iname backups -o -iname backup -o -iname bak \
      -o -iname archive -o -iname archives -o -name '.*' -o -name 'socks-fix-*' -o -name 'backup-*' \) -prune \) \
      -o \( -type f -name outbounds.json -print0 \))
  done
  systemctl list-unit-files --type=service --no-legend --no-pager >"$work/unit-files" ||
    die '无法列出 systemd 服务'
  systemctl list-units --type=service --all --plain --no-legend --no-pager >"$work/units" ||
    die '无法列出运行中的 systemd 服务'
  awk '$1 ~ /\.service$/ && $1 !~ /@\.service$/ {print $1}' "$work/unit-files" "$work/units" |
    sort -u >"$work/unit-names"
  local -a batch=()
  : >"$work/unit-info"
  while IFS= read -r unit; do
    batch+=("$unit")
    if (( ${#batch[@]} >= 60 )); then
      systemctl show --no-pager -p Id -p ExecStart -p WorkingDirectory "${batch[@]}" >>"$work/unit-info" ||
        die '无法读取服务启动信息'
      batch=()
    fi
  done <"$work/unit-names"
  if (( ${#batch[@]} )); then
    systemctl show --no-pager -p Id -p ExecStart -p WorkingDirectory "${batch[@]}" >>"$work/unit-info" ||
      die '无法读取服务启动信息'
  fi
  printf '\n' >>"$work/unit-info"
  local u_id='' u_exec='' u_work=''
  while IFS= read -r line; do
    if [[ -z $line ]]; then
      register_unit
      u_id=''; u_exec=''; u_work=''
      continue
    fi
    key=${line%%=*}; value=${line#*=}
    case "$key" in Id) u_id=$value ;; ExecStart) u_exec=$value ;; WorkingDirectory) u_work=$value ;; esac
  done <"$work/unit-info"
}

get_state() {
  local line key value
  active=''; substate=''; pid=0; restarts=''
  systemctl show "$1" --no-pager -p ActiveState -p SubState -p MainPID -p NRestarts >"$work/state" || return 1
  while IFS= read -r line; do
    key=${line%%=*}; value=${line#*=}
    case "$key" in ActiveState) active=$value ;; SubState) substate=$value ;; MainPID) pid=$value ;; NRestarts) restarts=$value ;; esac
  done <"$work/state"
  [[ $pid =~ ^[0-9]+$ ]]
}

atomic_replace() {
  local target=$1 source=$2
  write_temp=$(mktemp "$(dirname -- "$target")/.v2bx-socks-write.XXXXXX") || return 1
  if ! cp --preserve=all -- "$target" "$write_temp" ||
     ! cat -- "$source" >"$write_temp" ||
     ! mv -f -- "$write_temp" "$target"; then
    rm -f -- "$write_temp"; write_temp=''; return 1
  fi
  write_temp=''
}

rollback_writes() {
  local i
  for i in "${written[@]}"; do
    if cmp -s -- "${plan_paths[$i]}" "$work/new.$i"; then
      atomic_replace "${plan_paths[$i]}" "$work/old.$i" ||
        say "[待检查] 自动恢复失败：${plan_paths[$i]}；请使用备份恢复。"
    else
      say "[待检查] 文件又有变化，未覆盖：${plan_paths[$i]}"
    fi
  done
}

wait_ready() {
  local unit=$1 previous_pid=$2 started=$3 deadline=$((SECONDS + wait_seconds))
  local stable=-1 old_key='' key notice=-15
  while (( SECONDS < deadline )); do
    get_state "$unit" || return 1
    ss -H -lntup >"$work/listeners" 2>/dev/null || return 1
    key="$pid/$restarts"
    if [[ $active == active && $substate == running && $pid != 0 && $pid != "$previous_pid" ]] &&
       grep -Eq "pid=$pid([,)])" "$work/listeners"; then
      if [[ $key != "$old_key" ]] || (( stable < 0 )); then stable=$SECONDS; fi
      if (( SECONDS - stable >= 10 )); then
        journalctl -u "$unit" --since "@$started" --no-pager -o cat -n 500 >"$work/journal" 2>/dev/null || return 1
        if grep -Eq 'panic:|nil pointer dereference' "$work/journal"; then return 1; fi
        return 0
      fi
    else
      stable=-1
    fi
    old_key=$key
    if (( SECONDS - notice >= 15 )); then
      say "  等待 $unit 完成启动和监听……"; notice=$SECONDS
    fi
    sleep 2
  done
  return 1
}

main() {
  (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 2) )) ||
    die '需要 Bash 4.2 或更新版本'
  dry_run=0; install_jq=1; wait_seconds=180
  local -a requested_roots=()
  while (( $# )); do
    case "$1" in
      --dry-run) dry_run=1; shift ;;
      --no-install) install_jq=0; shift ;;
      --root) (( $# >= 2 )) || die '--root 缺少路径'; requested_roots+=("$2"); shift 2 ;;
      --wait) (( $# >= 2 )) || die '--wait 缺少秒数'; wait_seconds=$2; shift 2 ;;
      -h|--help) usage; return 0 ;;
      *) die "未知选项：$1" ;;
    esac
  done
  [[ $wait_seconds =~ ^[1-9][0-9]{0,4}$ ]] && (( wait_seconds >= 15 )) || die '--wait 应为 15～99999 的整数'
  (( dry_run )) || [[ $(id -u) == 0 ]] || die '请使用 root 或 sudo 执行'
  local cmd root path unit i count state started previous_pid backup dest
  for cmd in systemctl ss journalctl find sort awk grep date cmp cp chmod mkdir mktemp readlink dirname cat mv rm sleep; do
    command -v "$cmd" >/dev/null 2>&1 || die "缺少系统命令：$cmd"
  done
  ensure_jq
  (( ${#requested_roots[@]} )) || requested_roots=(/etc/V2bX /etc/v2bx)
  declare -ga roots=() plan_paths=() plan_counts=() written=() restart_units=() stopped_units=()
  declare -gA file_seen=() file_units=() seen_units=() planned_units=() root_seen=()
  for root in "${requested_roots[@]}"; do
    [[ -d $root ]] || continue
    root=$(readlink -f -- "$root") || continue
    safe_path "$root" || die '配置根目录含有不支持的控制字符'
    if [[ -z ${root_seen[$root]:-} ]]; then roots+=("$root"); root_seen["$root"]=1; fi
  done
  (( ${#roots[@]} )) || die '没有找到配置目录，可用 --root 指定'
  temp_base=$(readlink -f -- "${TMPDIR:-/tmp}") || die '临时目录不可用'
  work=$(mktemp -d "$temp_base/v2bx-socks-fix.XXXXXX") || die '无法创建临时目录'
  write_temp=''
  trap cleanup EXIT
  trap 'say "已中断；如已生成备份，请检查备份目录和服务状态。"; exit 130' INT TERM
  skipped=0; local total=0 failures=0 passed=0
  prepare_filter
  discover
  : >"$work/file-list"
  for path in "${!file_seen[@]}"; do printf '%s\0' "$path"; done | sort -z >"$work/file-list"
  while IFS= read -r -d '' path; do
    if [[ -L $path || ! -f $path ]]; then
      say "[跳过] $path：文件不存在或为符号链接"; skipped=$((skipped + 1)); continue
    fi
    if ! jq -s -f "$work/migrate.jq" "$path" >"$work/converted" 2>"$work/jq-error"; then
      say "[跳过] $path：JSON 无效、上游/账号数量不符合要求、字段冲突或包含无法安全转换的字段。"
      skipped=$((skipped + 1)); continue
    fi
    count=$(jq -r '.count' "$work/converted")
    (( count )) || continue
    if [[ -z ${file_units[$path]:-} ]]; then
      say "[跳过] $path：未找到明确引用此文件的 systemd 服务"
      skipped=$((skipped + 1)); continue
    fi
    i=${#plan_paths[@]}
    cp -- "$path" "$work/old.$i"
    jq '.outbounds' "$work/converted" >"$work/new.$i"
    plan_paths+=("$path"); plan_counts+=("$count"); total=$((total + count))
    local -a owners=()
    read -r -a owners <<<"${file_units[$path]}"
    for unit in "${owners[@]}"; do planned_units["$unit"]=1; done
    say "[待修复] $path：$count 个 SOCKS 出站"
  done <"$work/file-list"
  if (( ${#plan_paths[@]} == 0 )); then
    say '没有可自动修改的旧格式配置。已修复的文件自动跳过。'
    (( skipped == 0 )) && return 0 || return 2
  fi
  for unit in "${!planned_units[@]}"; do
    get_state "$unit" || die "无法读取服务状态：$unit"
    case "$active" in
      active|failed|activating|reloading) restart_units+=("$unit"); say "[将重启] $unit" ;;
      *) stopped_units+=("$unit"); say "[仅更新配置，保持停止] $unit" ;;
    esac
  done
  if (( dry_run )); then
    say '预览结束：未安装软件、修改配置或重启服务。'
    (( skipped == 0 )) && return 0 || return 2
  fi
  for i in "${!plan_paths[@]}"; do
    cmp -s -- "${plan_paths[$i]}" "$work/old.$i" || die '配置在检查期间发生变化，请重新运行'
  done
  root="${roots[0]}/backups"
  [[ ! -L $root ]] || die '备份目录为符号链接，请先核对'
  mkdir -p -- "$root"
  backup=$(mktemp -d "$root/socks-fix-$(date +%Y%m%d-%H%M%S).XXXXXX")
  chmod 700 -- "$backup"
  : >"$work/manifest-lines"
  for i in "${!plan_paths[@]}"; do
    printf -v dest '%s/%04d-outbounds.json' "$backup" "$((i + 1))"
    cp -- "$work/old.$i" "$dest"; chmod 600 -- "$dest"
    jq -nc --arg original "${plan_paths[$i]}" --arg backup "$dest" \
      --arg services "${file_units[${plan_paths[$i]}]}" \
      '{original:$original,backup:$backup,services:($services|split(" ")|map(select(length>0))|unique)}' >>"$work/manifest-lines"
  done
  jq -s '{files:.}' "$work/manifest-lines" >"$backup/manifest.json"
  say "备份目录：$backup"
  for i in "${!plan_paths[@]}"; do
    path=${plan_paths[$i]}
    if ! cmp -s -- "$path" "$work/old.$i" || ! atomic_replace "$path" "$work/new.$i"; then
      rollback_writes
      die "未完成全部写入，已尝试恢复本次写入；未主动重启服务。备份：$backup"
    fi
    written+=("$i"); say "[已修改] $path"
  done
  : >"$work/check-lines"
  for unit in "${restart_units[@]}"; do
    local ok=false
    if get_state "$unit"; then
      previous_pid=$pid; started=$(date +%s)
      if systemctl reset-failed "$unit" &&
         systemctl restart --no-block "$unit" &&
         wait_ready "$unit" "$previous_pid" "$started"; then ok=true; fi
    fi
    if [[ $ok == true ]]; then
      say "[正常] $unit：已监听，进程稳定，未发现新的 panic"; passed=$((passed + 1))
    else
      say "[待检查] $unit：启动/监听/日志检查未通过；新配置和备份已保留，请检查面板连接与服务日志。"
      failures=$((failures + 1))
    fi
    jq -nc --arg service "$unit" --argjson ok "$ok" '{service:$service,ok:$ok}' >>"$work/check-lines"
  done
  jq -s '.' "$work/check-lines" >"$backup/verification.json"
  say "完成：修改 ${#plan_paths[@]} 个文件、$total 个 SOCKS 出站；$passed 个服务检查通过，$failures 个服务待检查，$skipped 项跳过/待核对。"
  say "原文件与备份对应关系：$backup/manifest.json"
  (( failures == 0 && skipped == 0 )) && return 0 || return 2
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
