#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Module : 00_constants.sh
# Layer  : Constants
# Purpose: Global defaults, system paths, version, and upstream DNS/WG/WARP constants
# ------------------------------------------------------------------------------

# Shell environment
export LC_ALL=C
shopt -s nullglob

# Runtime & rollback state
CERT_BG_PID=""
CERT_PENDING_NODE=""
CERT_PENDING_APPLIED=0
APPLY_CONFIG_INSTALLED=0
WARP_ROLLBACK_ACTIVE=0
WARP_ROLLBACK_APPLIED=0
WARP_ROLLBACK_PREV=""
WARP_ROLLBACK_WG=0
WARP_ROLLBACK_STARTED=""
WARP_ROLLBACK_TF=""
INSTALL_TMP_DIR=""
CERT_PRE_STATE=""
WARP_PRE_REG_BAK=""
RELEASE_JSON_CACHE=""
SERVICE_UNIT_CHANGED=0
PEER_LIST_CACHE=""
PEER_FILES_CACHE=()
CLEANUP_PATHS=()
CLEANUP_PIDS=()

# ANSI terminal palette
RED=$'\033[1;31m'
GREEN=$'\033[1;32m'
CYAN=$'\033[1;36m'
YELLOW=$'\033[1;33m'
PURPLE=$'\033[1;35m'
SKY=$'\033[38;5;117m'
WHITE=$'\033[1;37m'
BROWN=$'\033[1;38;5;208m'
DIM=$'\033[38;5;117m'
BOLD=$'\033[1m'
PLAIN=$'\033[0m'

# System & manager paths
SB_DIR=/etc/sing-box
CONFIG=$SB_DIR/config.json
SBM_DIR=/etc/sbm
NODE_DIR=$SBM_DIR/nodes
PEER_DIR=$SBM_DIR/peers
WG_DIR=$SBM_DIR/wg
WG_SRV_CONF=$WG_DIR/server.json
WG_CLI_CONF=$WG_DIR/client.json
STATE=$SBM_DIR/state.json
ACME_DIR=$SBM_DIR/acme
PKG_LOG=$SBM_DIR/apt_installed
NET_CACHE=$SBM_DIR/net_cache
CONFIG_LOCK=$SBM_DIR/config.lock
WG_ROUTE_LOCK=$SBM_DIR/wg_route.lock
APPLY_LAST_ERR=""

# Script identity & core service metadata (SCRIPT_VERSION must stay at column 0)
SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
SCRIPT_VERSION="26.12.1"
SHORTCUT=/usr/local/bin/s
CORE=/usr/local/bin/sing-box
SERVICE_UNIT=/etc/systemd/system/sing-box.service
DROPIN_DIR=/etc/systemd/system/sing-box.service.d
DROPIN=$DROPIN_DIR/sbm.conf
GH_API=https://api.github.com/repos/SagerNet/sing-box

# Network interfaces, WireGuard routing marks & WARP endpoints
TUN_IF=singbox
WG_SRV_IF=wg-server
WG_CLI_IF=wg-client
WARP_IF=warp
WG_NFT_TABLE=sbm_wg
WG_DNS_PORT=1053
WG_FWMARK_OUTER=0xca6c
WG_FWMARK_BYPASS=0x200
WG_FWMARK_BYPASS_DEC=512
WG_FWMARK_TUN_DNS=0x400
WG_FWMARK_TUN_DNS_DEC=1024
WG_TABLE_CLI=51820
WG_TABLE_WARP=51821
WARP_DIR=$SBM_DIR/warp
WARP_CONF=$WARP_DIR/config.json
WARP_API=https://api.cloudflareclient.com/v0a2158/reg
WARP_TRACE=https://www.cloudflare.com/cdn-cgi/trace
CERT_TAG=acme-cert
HOP_TABLE=sbm_hop

# Upstream DNS defaults
DNS_CF_HOST="cloudflare-dns.com"
DNS_CF_V4='["1.1.1.1","1.0.0.1"]'
DNS_CF_V6='["2606:4700:4700::1111","2606:4700:4700::1001"]'
DNS_GG_HOST="dns.google"
DNS_GG_V4='["8.8.8.8","8.8.4.4"]'
DNS_GG_V6='["2001:4860:4860::8888","2001:4860:4860::8844"]'

# ------------------------------------------------------------------------------
# Module : 10_runtime.sh
# Layer  : Foundation
# Purpose: Exit/PID cleanup traps, interactive UI, string/IP helpers, and state.json store
# ------------------------------------------------------------------------------

register_cleanup(){ [ -n "$1" ] && CLEANUP_PATHS+=("$1"); }

unregister_cleanup(){
  local target=$1 item
  local -a next=()
  for item in "${CLEANUP_PATHS[@]}"; do
    [ "$item" = "$target" ] || next+=("$item")
  done
  CLEANUP_PATHS=("${next[@]}")
}

cleanup_release(){
  local p
  for p in "$@"; do
    [ -n "$p" ] || continue
    rm -rf -- "$p" 2>/dev/null || true
    unregister_cleanup "$p"
  done
}

register_pid(){ [ -n "$1" ] && CLEANUP_PIDS+=("$1"); }

unregister_pid(){
  local target=$1 item
  local -a next=()
  for item in "${CLEANUP_PIDS[@]}"; do
    [ "$item" = "$target" ] || next+=("$item")
  done
  CLEANUP_PIDS=("${next[@]}")
}

kill_tree(){
  local pid=$1 child
  local -a children=()
  [ -n "$pid" ] || return 0
  mapfile -t children < <(pgrep -P "$pid" 2>/dev/null)
  kill -TERM "$pid" 2>/dev/null || true
  for child in "${children[@]}"; do
    [ -n "$child" ] && kill_tree "$child"
  done
}

stop_pid_graceful(){
  local pid=$1 guard=0 stat
  [ -n "$pid" ] || return 0
  kill_tree "$pid"
  while [ "$guard" -lt 20 ]; do
    kill -0 "$pid" 2>/dev/null || break
    stat=$(ps -o stat= -p "$pid" 2>/dev/null)
    [ -z "$stat" ] || [[ "$stat" == Z* ]] && break
    sleep 0.1; guard=$((guard+1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    stat=$(ps -o stat= -p "$pid" 2>/dev/null)
    [ -n "$stat" ] && [[ "$stat" != Z* ]] && kill -9 "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
}

cleanup_on_exit(){
  local p pid guard=0 alive stat
  if [ -n "$CERT_BG_PID" ]; then
    stop_pid_graceful "$CERT_BG_PID"
    CERT_BG_PID=""
  fi
  if [ "${#CLEANUP_PIDS[@]}" -gt 0 ]; then
    for pid in "${CLEANUP_PIDS[@]}"; do kill_tree "$pid"; done
    while [ "$guard" -lt 20 ]; do
      alive=0
      for pid in "${CLEANUP_PIDS[@]}"; do
        [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || continue
        stat=$(ps -o stat= -p "$pid" 2>/dev/null)
        if [ -n "$stat" ] && [[ "$stat" != Z* ]]; then alive=1; break; fi
      done
      [ "$alive" = 0 ] && break
      sleep 0.1; guard=$((guard+1))
    done
    for pid in "${CLEANUP_PIDS[@]}"; do
      [ -n "$pid" ] || continue
      stat=$(ps -o stat= -p "$pid" 2>/dev/null)
      if [ -z "$stat" ] || [[ "$stat" == Z* ]]; then wait "$pid" 2>/dev/null || true; fi
    done
    CLEANUP_PIDS=()
  fi
  if [ "$WARP_ROLLBACK_ACTIVE" = 1 ]; then
    local wb_prev=$WARP_ROLLBACK_PREV wb_wg=$WARP_ROLLBACK_WG wb_started=$WARP_ROLLBACK_STARTED wb_tf=$WARP_ROLLBACK_TF wb_applied=$WARP_ROLLBACK_APPLIED installed=$APPLY_CONFIG_INSTALLED had_bak=0
    WARP_ROLLBACK_ACTIVE=0; WARP_ROLLBACK_APPLIED=0; APPLY_CONFIG_INSTALLED=0
    WARP_ROLLBACK_PREV=""; WARP_ROLLBACK_WG=0; WARP_ROLLBACK_STARTED=""; WARP_ROLLBACK_TF=""
    if [ -n "$WARP_PRE_REG_BAK" ] && [ -f "$WARP_PRE_REG_BAK" ]; then
      cp -p "$WARP_PRE_REG_BAK" "$WARP_CONF" 2>/dev/null || true
      rm -f -- "$WARP_PRE_REG_BAK" 2>/dev/null || true
      WARP_PRE_REG_BAK=""
      had_bak=1
    fi
    if [ "$had_bak" = 0 ] && [ -f "$WARP_CONF" ]; then
      if [ -n "$wb_tf" ]; then json_edit "$WARP_CONF" '.tunnel_family=$tf' --arg tf "$wb_tf" 2>/dev/null || true; else json_edit "$WARP_CONF" 'del(.tunnel_family)' 2>/dev/null || true; fi
      if [ -n "$wb_started" ]; then json_edit "$WARP_CONF" '.started_at=$s' --arg s "$wb_started" 2>/dev/null || true; else json_edit "$WARP_CONF" 'del(.started_at)' 2>/dev/null || true; fi
    fi
    [ -n "$wb_prev" ] && { state_set exit "$wb_prev" 2>/dev/null || true; }
    [ "$wb_wg" = 1 ] && { wg_set_enabled true 2>/dev/null || true; }
    if [ "$wb_applied" = 1 ] || [ "$installed" = 1 ]; then
      exec 8>&- 2>/dev/null || true
      apply_config_quiet || true
    fi
  fi
  if [ -n "$CERT_PENDING_NODE" ]; then
    local pending_node=$CERT_PENDING_NODE pending_applied=$CERT_PENDING_APPLIED pending_state=$CERT_PRE_STATE installed=$APPLY_CONFIG_INSTALLED
    CERT_PENDING_NODE=""; CERT_PENDING_APPLIED=0; CERT_PRE_STATE=""; APPLY_CONFIG_INSTALLED=0
    rm -f -- "$pending_node" 2>/dev/null || true
    [ -n "$pending_state" ] && { state_restore "$pending_state" 2>/dev/null || true; }
    if [ "$pending_applied" = 1 ] || [ "$installed" = 1 ]; then
      exec 8>&- 2>/dev/null || true
      apply_config_quiet || true
    fi
  elif [ -n "$CERT_PRE_STATE" ]; then
    local pending_state=$CERT_PRE_STATE
    CERT_PRE_STATE=""
    state_restore "$pending_state" 2>/dev/null || true
  fi
  for p in "${CLEANUP_PATHS[@]}"; do
    [ -n "$p" ] && [ -e "$p" ] && rm -rf -- "$p" 2>/dev/null || true
  done
  CLEANUP_PATHS=()
  if [ -n "$INSTALL_TMP_DIR" ] && [ -d "$INSTALL_TMP_DIR" ]; then rm -rf -- "$INSTALL_TMP_DIR"; fi
  INSTALL_TMP_DIR=""
  if [ -n "$WARP_PRE_REG_BAK" ] && [ -f "$WARP_PRE_REG_BAK" ]; then
    cp -p "$WARP_PRE_REG_BAK" "$WARP_CONF" 2>/dev/null || true
    rm -f -- "$WARP_PRE_REG_BAK" 2>/dev/null || true
  fi
  WARP_PRE_REG_BAK=""
}

has_tty(){ (: </dev/tty) 2>/dev/null; }

is_pos_int(){ [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

is_uint(){ [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]; }

sanitize_domain(){
  local d=$1
  d="${d#"${d%%[![:space:]]*}"}"; d="${d%"${d##*[![:space:]]}"}"
  d=${d#http://}; d=${d#https://}; d=${d%%/*}; d=${d%%:*}
  printf '%s' "$d"
}

read_line(){
  local value
  if has_tty; then
    IFS= read -r value </dev/tty || return 1
  else
    IFS= read -r value || return 1
  fi
  value="${value%$'\r'}"
  printf '%s' "$value"
}

prompt(){
  local msg="$1" def="$2" value out=/dev/stderr
  has_tty && out=/dev/tty
  if [[ "$msg" == 请选择* ]]; then
    printf "\n${SKY}....................${PLAIN}\n" >"$out"
  fi
  if [ -n "$def" ]; then
    printf "${BOLD}${YELLOW}. %s [%s]: ${PLAIN}" "$msg" "$def" >"$out"
  else
    printf "${BOLD}${YELLOW}. %s: ${PLAIN}" "$msg" >"$out"
  fi
  value=$(read_line) || { tell_warn "输入被中断" >&2; kill -TERM "$$" 2>/dev/null; exit 1; }
  printf '%s\n' "${value:-$def}"
}

prompt_yes(){
  local value def=${2:-n} hint="(y/N)"
  case "$def" in y|Y|yes|YES) hint="(Y/n)" ;; esac
  value=$(prompt "$1 $hint" "$def")
  case "$value" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

wait_key(){
  printf "\n${DIM}❯ 按回车键继续...${PLAIN}" >&2
  read_line >/dev/null
}

tell(){ local s="$*"; s="${s#"${s%%[![:space:]]*}"}"; echo -e "${WHITE}$s${PLAIN}"; }

tell_ok(){ local s="$*"; s="${s#"${s%%[![:space:]]*}"}"; echo -e "${BOLD}${GREEN}[✓] $s${PLAIN}"; }

tell_warn(){ local s="$*"; s="${s#"${s%%[![:space:]]*}"}"; echo -e "${BOLD}${RED}[✗] $s${PLAIN}"; }

tell_alert(){ local s="$*"; s="${s#"${s%%[![:space:]]*}"}"; echo -e "${BOLD}${YELLOW}[!] $s${PLAIN}"; }

ui_clear(){ clear 2>/dev/null || printf "\033[2J\033[H"; }

ui_title(){ ui_clear; printf "${CYAN}%s${PLAIN}\n${SKY}....................${PLAIN}\n" "$1"; }

menu_item(){ printf "${BOLD}${CYAN}%s.${PLAIN} ${BOLD}${WHITE}%s${PLAIN}\n" "$1" "$2"; }

uri_encode(){ jq -rn --arg s "$1" '$s|@uri'; }

uri_decode(){
  local s=$1 out="" ch hex
  while [[ "$s" == *%* ]]; do
    out+="${s%%[%]*}"
    s="${s#*[%]}"; hex="${s:0:2}"
    if [[ "$hex" =~ ^[0-9A-Fa-f]{2}$ ]]; then
      printf -v ch '%b' "\\x$hex"
      out+="$ch"
      s="${s:2}"
    else
      out+="%"
    fi
  done
  printf '%s%s' "$out" "$s"
}

trim_host(){
  local h=$1
  h="${h#"${h%%[![:space:]]*}"}"; h="${h%"${h##*[![:space:]]}"}"
  h=${h#\[}; h=${h%\]}
  printf '%s' "$h"
}

normalize_ip(){
  local ip=$1 norm=""
  if [[ "$ip" == *:* ]]; then
    norm=$(getent ahostsv6 "$ip" 2>/dev/null | awk '{print tolower($1); exit}')
    [ -n "$norm" ] || norm=$(awk -v s="$ip" 'BEGIN{
      s=tolower(s)
      if(index(s,"%")>0) sub(/%.*/,"",s)
      n=split(s,lr,"::")
      total=(index(s,".")>0)?7:8
      if(n==2){
        nl=(lr[1]=="")?0:split(lr[1],l,":")
        nr=(lr[2]=="")?0:split(lr[2],r,":")
        z=total-nl-nr; if(z<0) z=0
        k=0
        for(i=1;i<=nl;i++) g[++k]=l[i]
        for(i=1;i<=z;i++) g[++k]="0"
        for(i=1;i<=nr;i++) g[++k]=r[i]
      } else {
        k=split(s,g,":")
      }
      if(k!=total){ print s; exit }
      for(i=1;i<=k;i++){
        if(index(g[i],".")==0){
          sub(/^0+/,"",g[i]); if(g[i]=="") g[i]="0"
        }
      }
      best_s=0; best_l=0; cur_s=0; cur_l=0
      for(i=1;i<=k;i++){
        if(g[i]=="0"){
          if(cur_l==0) cur_s=i
          cur_l++
          if(cur_l>best_l){ best_l=cur_l; best_s=cur_s }
        } else { cur_l=0 }
      }
      if(best_l<2){ best_s=0; best_l=0 }
      out=""
      for(i=1;i<=k;i++){
        if(best_l>=2 && i==best_s){
          out=(out=="")?"::":out "::"
          i+=best_l-1
          continue
        }
        if(out!="" && substr(out,length(out))!=":") out=out ":"
        out=out g[i]
      }
      print out
    }')
  fi
  printf '%s' "${norm:-${ip,,}}"
}

slugify(){ printf '%s' "$1" | tr -cd 'A-Za-z0-9_-' | cut -c1-20; }

random_password(){ openssl rand -hex 8; }

random_uuid(){ cat /proc/sys/kernel/random/uuid; }

random_port(){ shuf -i 20000-60000 -n1; }

init_dirs(){
  mkdir -p "$NODE_DIR" "$PEER_DIR" "$WG_DIR" "$ACME_DIR" "$SB_DIR" /var/lib/sing-box || return 1
  chmod 700 "$SBM_DIR" "$NODE_DIR" "$PEER_DIR" "$WG_DIR" "$ACME_DIR" "$SB_DIR" /var/lib/sing-box || return 1
  state_init || return 1
  [ -f "$PKG_LOG" ] || : >"$PKG_LOG" || return 1
}

ensure_command(){
  local cmd=$1 pkg=${2:-$1}
  command -v "$cmd" >/dev/null 2>&1 && return 0
  local guard=0
  while command -v fuser >/dev/null 2>&1 && { fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1 || fuser /var/lib/apt/lists/lock >/dev/null 2>&1; }; do
    sleep 1; guard=$((guard+1)); [ "$guard" -gt 30 ] && break
  done
  tell "${CYAN}安装依赖: $pkg${PLAIN}"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$pkg" >/dev/null 2>&1 || return 1
  command -v "$cmd" >/dev/null 2>&1 || return 1
  grep -qx "$pkg" "$PKG_LOG" 2>/dev/null || echo "$pkg" >>"$PKG_LOG"
}

check_dependencies(){
  local cmd pkg
  local deps=(
    "curl:curl" "tar:tar" "jq:jq" "openssl:openssl" "nft:nftables" "wg:wireguard-tools"
    "ss:iproute2" "ip:iproute2" "tc:iproute2" "flock:util-linux" "pgrep:procps"
    "grep:grep" "sed:sed" "find:findutils" "shuf:coreutils" "timeout:coreutils"
    "install:coreutils" "mkdir:coreutils" "chmod:coreutils" "cat:coreutils" "tr:coreutils"
    "cut:coreutils" "head:coreutils" "tail:coreutils" "sort:coreutils" "date:coreutils"
    "sleep:coreutils" "seq:coreutils" "mv:coreutils" "rm:coreutils" "cp:coreutils" "id:coreutils"
    "uname:coreutils" "mktemp:coreutils" "ln:coreutils" "rmdir:coreutils"
    "systemctl:systemd" "journalctl:systemd" "ping:iputils-ping" "fuser:psmisc" "cmp:diffutils" "awk:gawk"
  )
  local missing=0
  for item in "${deps[@]}"; do
    cmd=${item%%:*}
    if ! command -v "$cmd" >/dev/null 2>&1; then missing=1; break; fi
  done
  if [ "$missing" = 1 ]; then
    DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null 2>&1 || {
      echo -e "${RED}[✗] apt 软件源更新失败${PLAIN}"; exit 1
    }
  fi
  for item in "${deps[@]}"; do
    cmd=${item%%:*}; pkg=${item#*:}
    ensure_command "$cmd" "$pkg" || {
      echo -e "${RED}[✗] 依赖组件 $cmd 安装失败${PLAIN}"; exit 1
    }
  done
  return 0
}

json_write(){
  local dest=$1 dir tmp
  dir=$(dirname "$dest"); [ -d "$dir" ] || return 1
  tmp=$(mktemp "$dir/.sbm.XXXXXX") || return 1
  cat >"$tmp" || { rm -f "$tmp"; return 1; }
  [ -s "$tmp" ] || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp" && mv -f "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
}

json_save(){
  local dest=$1 content=$2
  [ -n "$content" ] || return 1
  json_write "$dest" <<<"$content"
}

json_edit(){
  local file=$1 expr=$2 dir tmp; shift 2
  dir=$(dirname "$file"); [ -d "$dir" ] || return 1
  tmp=$(mktemp "$dir/.sbm.XXXXXX") || return 1
  if jq "$@" "$expr" "$file" >"$tmp" 2>/dev/null && [ -s "$tmp" ]; then
    chmod 600 "$tmp" && mv -f "$tmp" "$file" && return 0
  fi
  rm -f "$tmp"
  return 1
}

core_tags(){
  [ -x "$CORE" ] || return 0
  "$CORE" version 2>/dev/null | sed -n 's/^Tags: //p'
}

has_acme_support(){ [[ "$(core_tags)" == *with_acme* ]]; }

state_init(){
  [ -f "$STATE" ] || json_write "$STATE" <<<'{"exit":"direct","domain":"","email":"","challenge":"http","asset":""}' || return 1
}

state_get(){
  jq -e . "$STATE" >/dev/null 2>&1 || return 1
  jq -r --arg k "$1" '.[$k]//""' "$STATE" 2>/dev/null
}

state_set(){
  json_edit "$STATE" '.[$k]=$v' --arg k "$1" --arg v "$2"
}

state_snapshot(){
  jq -e . "$STATE" >/dev/null 2>&1 || return 1
  cat "$STATE"
}

state_restore(){
  local snapshot=$1
  jq -e . >/dev/null 2>&1 <<<"$snapshot" || return 1
  json_write "$STATE" <<<"$snapshot"
}

trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP


# ------------------------------------------------------------------------------
# Module : 20_network.sh
# Layer  : Network
# Purpose: Interface/stack detection, port validation, hopping rules, and resolved DNS sync
# ------------------------------------------------------------------------------

NET_IPV4=""
NET_IPV6=""
NET_IF_V4=""
NET_IF_V6=""
NET_STACK=""
IPV6_OK=0

is_managed_virtual_iface(){
  case "$1" in
    "$TUN_IF"|"$WG_SRV_IF"|"$WG_CLI_IF"|"$WARP_IF") return 0 ;;
    *) return 1 ;;
  esac
}

exit_tunnel_active(){
  ip link show "$TUN_IF" >/dev/null 2>&1 || ip link show "$WG_CLI_IF" >/dev/null 2>&1 || ip link show "$WARP_IF" >/dev/null 2>&1
}

default_iface(){
  local family=$1 target iface targets
  iface=$(ip -"$family" route show table main default 2>/dev/null | awk -v t1="$TUN_IF" -v t2="$WG_SRV_IF" -v t3="$WG_CLI_IF" -v t4="$WARP_IF" '{for(i=1;i<NF;i++) if($i=="dev" && $(i+1)!=t1 && $(i+1)!=t2 && $(i+1)!=t3 && $(i+1)!=t4){print $(i+1); exit}}')
  if [ -z "$iface" ]; then
    if [ "$family" = 4 ]; then targets="1.1.1.1 8.8.8.8"; else targets="2606:4700:4700::1111 2001:4860:4860::8888"; fi
    for target in $targets; do
      iface=$(ip -"$family" route get "$target" 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}')
      is_managed_virtual_iface "$iface" && iface=""
      [ -n "$iface" ] && break
    done
  fi
  printf '%s' "$iface"
}

resolve_addresses(){
  local host=$1 encoded qtype out if4 if6 v4_dead=0 dst provider url host_hdr
  if [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ "$host" =~ ^[0-9A-Fa-f:]+$ && "$host" == *:* ]]; then
    printf '%s\n' "$host"
    return 0
  fi
  if4=${NET_IF_V4:-$(default_iface 4)}
  if6=${NET_IF_V6:-$(default_iface 6)}
  encoded=$(uri_encode "$host")
  {
    for qtype in A AAAA; do
      out=""
      if [ "$v4_dead" = 0 ] && [ -n "$if4" ]; then
        for provider in \
          "cloudflare-dns.com|1.1.1.1|/dns-query" \
          "dns.google|8.8.8.8|/resolve"; do
          IFS='|' read -r host_hdr dst url <<<"$provider"
          if out=$(curl -4 -fsS --connect-timeout 1.5 -m 2.5 --interface "$if4" --resolve "${host_hdr}:443:${dst}" -H 'accept: application/dns-json' "https://${host_hdr}${url}?name=$encoded&type=$qtype" 2>/dev/null) && jq -e '.Status == 0 or .Status == 3' >/dev/null 2>&1 <<<"$out"; then
            break
          fi
          out=""
        done
        [ -n "$out" ] || v4_dead=1
      fi
      if [ -z "$out" ] && [ -n "$if6" ]; then
        for provider in \
          "cloudflare-dns.com|2606:4700:4700::1111|/dns-query" \
          "dns.google|2001:4860:4860::8888|/resolve"; do
          IFS='|' read -r host_hdr dst url <<<"$provider"
          if out=$(curl -6 -fsS --connect-timeout 1.5 -m 2.5 --interface "$if6" --resolve "${host_hdr}:443:[${dst}]" -H 'accept: application/dns-json' "https://${host_hdr}${url}?name=$encoded&type=$qtype" 2>/dev/null) && jq -e '.Status == 0 or .Status == 3' >/dev/null 2>&1 <<<"$out"; then
            break
          fi
          out=""
        done
      fi
      [ -n "$out" ] && jq -r '.Answer[]? | select(.type==1 or .type==28) | .data // empty' <<<"$out" 2>/dev/null
    done
  } | grep -v '^[[:space:]]*$' | sort -u
}

is_cgnat_v4(){
  local ip=$1 a b
  IFS=. read -r a b _ <<<"$ip"
  [ "$a" = "100" ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ]
}

is_public_v4(){
  local ip=$1
  [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || return 1
  case "$ip" in
    0.*|10.*|127.*|169.254.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|198.18.*|198.19.*|104.18.0.0) return 1 ;;
    *) is_cgnat_v4 "$ip" && return 1 ;;
  esac
  return 0
}

is_public_v6(){
  local ip=$1
  [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] && [[ "$ip" == *:* ]] || return 1
  case "${ip,,}" in
    ::|::1|fe80:*|fc*|fd*|ff*|::ffff:*) return 1 ;;
  esac
  return 0
}

_probe_trace_family(){
  local fam=$1 iface=$2 out_file=$3 mask=32 ip_flag=-4; shift 3
  [ "$fam" = 6 ] && { mask=128; ip_flag=-6; }
  local pref=$((1000 + (BASHPID % 6000))) resp cur_ip="" dst ip warp rdst
  trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
  trap '[ -n "$cur_ip" ] && ip "$ip_flag" rule del pref "$pref" oif "$iface" to "${cur_ip}/${mask}" lookup main 2>/dev/null || true' EXIT
  while ip "$ip_flag" rule show 2>/dev/null | awk '{print $1}' | grep -qx "${pref}:"; do pref=$((pref+1)); [ "$pref" -lt 9000 ] || break; done
  for dst in "$@"; do
    cur_ip=""
    if [ "$pref" -lt 9000 ] && ip "$ip_flag" rule add pref "$pref" oif "$iface" to "${dst}/${mask}" lookup main 2>/dev/null; then
      cur_ip="$dst"
    fi
    rdst="$dst"; [ "$fam" = 6 ] && rdst="[${dst}]"
    resp=$(curl "$ip_flag" -fsS --connect-timeout 2 -m 3 --interface "$iface" --resolve "one.one.one.one:443:${rdst}" "https://one.one.one.one/cdn-cgi/trace" 2>/dev/null) || resp=""
    if [ -n "$cur_ip" ]; then
      ip "$ip_flag" rule del pref "$pref" oif "$iface" to "${cur_ip}/${mask}" lookup main 2>/dev/null || true
      cur_ip=""
    fi
    warp=$(awk -F= '$1=="warp"{gsub(/\r/,"",$2); print $2; exit}' <<<"$resp")
    case "$warp" in on|plus) continue ;; esac
    ip=$(awk -F= '$1=="ip"{gsub(/\r/,"",$2); print $2; exit}' <<<"$resp")
    if { [ "$fam" = 4 ] && is_public_v4 "$ip"; } || { [ "$fam" = 6 ] && is_public_v6 "$ip"; }; then
      printf '%s\n' "$ip" > "$out_file"
      exit 0
    fi
  done
  exit 1
}

probe_network_stack(){
  local prev_v4=$NET_IPV4 prev_v6=$NET_IPV6
  NET_IF_V4=$(default_iface 4)
  NET_IF_V6=$(default_iface 6)
  local local_v4="" local_v6="" nic_v4_list="" nic_v6_list="" nic_pub_v4="" _ip
  if [ -n "$NET_IF_V4" ]; then
    nic_v4_list=$(ip -4 addr show dev "$NET_IF_V4" scope global 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1)
    local_v4=$(head -1 <<<"$nic_v4_list")
    while IFS= read -r _ip; do
      if is_public_v4 "$_ip"; then nic_pub_v4="$_ip"; break; fi
    done <<<"$nic_v4_list"
  fi
  if [ -n "$NET_IF_V6" ]; then
    nic_v6_list=$(ip -6 addr show dev "$NET_IF_V6" scope global 2>/dev/null | awk '/inet6 / && !/tentative|dadfailed/ && tolower($2) !~ /^(fe80:|fc|fd|ff|::ffff:)/{print tolower($2)}' | cut -d/ -f1)
    local_v6=$(head -1 <<<"$nic_v6_list")
  fi
  if [ -z "$local_v4" ] && [ -z "$local_v6" ]; then
    NET_IPV4=""; NET_IPV6=""; NET_STACK="none"; IPV6_OK=0; return 1
  fi
  local ip4="" ip6="" tun_active=0
  if exit_tunnel_active; then
    tun_active=1
  else
    local tmp4="" tmp6="" p4="" p6=""
    if [ -n "$local_v4" ]; then
      tmp4=$(mktemp) || return 1
      register_cleanup "$tmp4"
      ( _probe_trace_family 4 "$NET_IF_V4" "$tmp4" 1.1.1.1 1.0.0.1 ) & p4=$!
      register_pid "$p4"
    fi
    if [ -n "$local_v6" ]; then
      tmp6=$(mktemp) || { [ -n "$p4" ] && { kill_tree "$p4"; wait "$p4" 2>/dev/null || true; unregister_pid "$p4"; }; cleanup_release "$tmp4"; return 1; }
      register_cleanup "$tmp6"
      ( _probe_trace_family 6 "$NET_IF_V6" "$tmp6" 2606:4700:4700::1111 2606:4700:4700::1001 ) & p6=$!
      register_pid "$p6"
    fi
    [ -n "$p4" ] && { wait "$p4" 2>/dev/null || true; unregister_pid "$p4"; }
    [ -n "$p6" ] && { wait "$p6" 2>/dev/null || true; unregister_pid "$p6"; }
    if [ -n "$tmp4" ]; then ip4=$(tr -d '\n ' < "$tmp4" 2>/dev/null); cleanup_release "$tmp4"; fi
    if [ -n "$tmp6" ]; then ip6=$(tr -d '\n ' < "$tmp6" 2>/dev/null); cleanup_release "$tmp6"; fi
    if exit_tunnel_active; then
      tun_active=1; ip4=""; ip6=""
    fi
  fi
  if [ "$tun_active" = 1 ]; then
    local c_v4="" c_v6="" c_if4="" c_if6="" c_stack="" c_v6ok=""
    if [ -f "$NET_CACHE" ]; then
      { IFS= read -r c_v4; IFS= read -r c_v6; IFS= read -r c_if4; IFS= read -r c_if6; IFS= read -r c_stack; IFS= read -r c_v6ok; } < "$NET_CACHE" 2>/dev/null || true
    fi
    [ -n "$c_v4" ] || c_v4="$prev_v4"
    [ -n "$c_v6" ] || c_v6="$prev_v6"
    if [ -n "$local_v4" ]; then
      if [ -n "$nic_pub_v4" ]; then
        if is_public_v4 "$c_v4" && grep -Fqx "$c_v4" <<<"$nic_v4_list"; then
          ip4="$c_v4"
        else
          ip4="$nic_pub_v4"
        fi
      elif is_public_v4 "$c_v4"; then
        ip4="$c_v4"
      fi
    fi
    if [ -n "$local_v6" ]; then
      if is_public_v6 "$c_v6" && grep -Fqx "${c_v6,,}" <<<"$nic_v6_list"; then
        ip6="$c_v6"
      elif [ "$c_v6ok" = 0 ] && [ -z "$c_v6" ] && [ -n "$c_stack" ] && [ "$c_stack" != none ]; then
        ip6=""
      elif (
        local pref=$((1000 + (BASHPID % 6000))) dst cur_ip=""
        trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
        trap '[ -n "$cur_ip" ] && ip -6 rule del pref "$pref" oif "$NET_IF_V6" to "$cur_ip/128" lookup main 2>/dev/null || true' EXIT
        while ip -6 rule show 2>/dev/null | awk '{print $1}' | grep -qx "${pref}:"; do pref=$((pref+1)); [ "$pref" -lt 9000 ] || exit 1; done
        for dst in 2606:4700:4700::1111 2606:4700:4700::1001 2001:4860:4860::8888 2001:4860:4860::8844; do
          cur_ip="$dst"
          ip -6 rule add pref "$pref" oif "$NET_IF_V6" to "$dst/128" lookup main 2>/dev/null || { cur_ip=""; continue; }
          if timeout 2s ping -6 -I "$NET_IF_V6" -c 1 -W 2 "$dst" >/dev/null 2>&1; then
            ip -6 rule del pref "$pref" oif "$NET_IF_V6" to "$dst/128" lookup main 2>/dev/null || true
            cur_ip=""
            exit 0
          fi
          ip -6 rule del pref "$pref" oif "$NET_IF_V6" to "$dst/128" lookup main 2>/dev/null || true
          cur_ip=""
        done
        exit 1
      ); then
        ip6="$local_v6"
      fi
    fi
  fi
  is_public_v4 "$ip4" || ip4=""
  is_public_v6 "$ip6" || ip6=""
  NET_IPV4="$ip4"; NET_IPV6="$ip6"
  if [ -n "$ip4" ] && [ -n "$ip6" ]; then NET_STACK="both"
  elif [ -n "$ip4" ]; then NET_STACK="v4"
  elif [ -n "$ip6" ]; then NET_STACK="v6"
  else NET_STACK="none"; fi

  IPV6_OK=0
  [ -n "$ip6" ] && [ -n "$NET_IF_V6" ] && IPV6_OK=1
  [ "$NET_STACK" != none ] && return 0
  return 1
}

save_net_cache(){
  [ -n "$NET_STACK" ] && [ "$NET_STACK" != none ] || return 1
  local tmp
  tmp=$(mktemp "${NET_CACHE}.XXXXXX") || return 1
  register_cleanup "$tmp"
  if ! printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$NET_IPV4" "$NET_IPV6" "$NET_IF_V4" "$NET_IF_V6" "$NET_STACK" "$IPV6_OK" > "$tmp" || ! mv -f "$tmp" "$NET_CACHE"; then
    cleanup_release "$tmp"; return 1
  fi
  unregister_cleanup "$tmp"
}

probe_network_stack_async(){
  (
    CLEANUP_PATHS=(); CLEANUP_PIDS=(); CERT_BG_PID=""; CERT_PENDING_NODE=""; CERT_PENDING_APPLIED=0
    APPLY_CONFIG_INSTALLED=0; WARP_ROLLBACK_ACTIVE=0; WARP_ROLLBACK_APPLIED=0
    INSTALL_TMP_DIR=""
    WARP_PRE_REG_BAK=""; CERT_PRE_STATE=""
    trap cleanup_on_exit EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    exec 7>"${NET_CACHE}.lock" || exit 0
    flock -n 7 || exit 0
    probe_network_stack || exit 1
    save_net_cache || exit 1
  ) </dev/null >/dev/null 2>&1 &
}

load_net_cache(){
  if [ -f "$NET_CACHE" ]; then
    if ! { IFS= read -r NET_IPV4; IFS= read -r NET_IPV6
      IFS= read -r NET_IF_V4; IFS= read -r NET_IF_V6
      IFS= read -r NET_STACK; IFS= read -r IPV6_OK; } < "$NET_CACHE"; then
      NET_STACK=""
    fi
  fi
  if [ -z "$NET_STACK" ] || [ "$NET_STACK" = none ]; then
    probe_network_stack || return 1
    save_net_cache || return 1
  fi
}

reload_net_cache(){
  [ -f "$NET_CACHE" ] || return 0
  local v4 v6 if4 if6 st v6ok
  if { IFS= read -r v4; IFS= read -r v6; IFS= read -r if4; IFS= read -r if6; IFS= read -r st; IFS= read -r v6ok; } < "$NET_CACHE" && [ -n "$st" ] && [ "$st" != none ]; then
    NET_IPV4="$v4"; NET_IPV6="$v6"; NET_IF_V4="$if4"; NET_IF_V6="$if6"; NET_STACK="$st"; IPV6_OK="$v6ok"
  fi
}

kernel_ipv6_enabled(){ [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" != 1 ]; }

validate_port(){
  local port=$1 proto=$2 allow=${3:-}
  is_pos_int "$port" && [ "$port" -le 65535 ] || { tell_warn "端口格式无效" >&2; return 1; }
  [ "$port" = 80 ] && { tell_warn "端口 80 已保留给证书签发" >&2; return 1; }
  [ "$port" = 443 ] && [ "$proto" != "u" ] && [ "$(state_get challenge)" = "alpn" ] && { tell_warn "端口 443 已保留给 ALPN 证书签发" >&2; return 1; }
  [ "$port" = "$allow" ] && return 0
  grep -qx "$port" <<<"$(protected_ports)" && { tell_warn "已被节点或 SSH 占用" >&2; return 1; }
  if [ "$proto" = "u" ] || [ "$proto" = "tu" ]; then
    local hf hop_range hop_low hop_high
    for hf in "$NODE_DIR"/*.json; do
      [ -e "$hf" ] || continue
      [ "$(jq -r '.kind' "$hf" 2>/dev/null)" = "hysteria2" ] || continue
      hop_range=$(jq -r '.hopping//""' "$hf" 2>/dev/null)
      [ -n "$hop_range" ] || continue
      [[ "$hop_range" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || continue
      hop_low=${hop_range%-*}; hop_high=${hop_range#*-}
      [ "$port" -ge "$hop_low" ] && [ "$port" -le "$hop_high" ] && { tell_warn "端口 $port 落入已有 Hysteria2 跳跃范围 $hop_range" >&2; return 1; }
    done
  fi
  if [ "$proto" = "tu" ]; then
    { grep -qx "$port" <<<"$(listening_ports t)" || grep -qx "$port" <<<"$(listening_ports u)"; } && { tell_warn "端口被占用" >&2; return 1; }
  else
    grep -qx "$port" <<<"$(listening_ports "$proto")" && { tell_warn "端口被占用" >&2; return 1; }
  fi
  return 0
}

prompt_port(){
  local proto=$1 allow=${2:-} def_override=${3:-} port def_port
  while :; do
    def_port=${def_override:-${allow:-$(random_port)}}
    port=$(prompt "监听端口" "$def_port")
    validate_port "$port" "$proto" "$allow" && { printf '%s' "$port"; return 0; }
  done
}

validate_range(){
  local range=$1 extra_port=${2:-} low high port
  [[ $range =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || { tell_warn "格式应为 20000-30000"; return 1; }
  low=${range%-*}; high=${range#*-}
  [ "$low" -ge 1 ] && [ "$high" -le 65535 ] && [ "$low" -lt "$high" ] || { tell_warn "端口范围不合法"; return 1; }
  for port in $(listening_ports u) $(protected_ports) $extra_port 80 443; do
    [ "$port" -ge "$low" ] && [ "$port" -le "$high" ] && { tell_warn "范围内包含系统保留或节点端口: $port"; return 1; }
  done
  return 0
}

probe_target_latency(){
  local server=$1 result=$2 latency_file=${3:-} iface family out ms deadline left step_t targets target
  command -v ping >/dev/null 2>&1 || { echo fail >"$result"; return 1; }
  if [[ "$server" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ "$server" =~ ^[0-9A-Fa-f:]+$ && "$server" == *:* ]]; then
    targets=$server
  else
    targets=$(resolve_addresses "$server")
  fi
  [ -n "$targets" ] || { echo fail >"$result"; return 1; }
  local -a list4=() list6=() ordered=()
  while IFS= read -r target; do
    if [[ "$target" =~ ^[0-9A-Fa-f:]+$ && "$target" == *:* ]]; then
      [ "${#list6[@]}" -lt 2 ] && list6+=("$target")
    elif [[ "$target" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
      [ "${#list4[@]}" -lt 2 ] && list4+=("$target")
    fi
  done <<<"$targets"
  if [ -n "$NET_IF_V6" ] && [ "$IPV6_OK" = 1 ]; then
    [ -n "${list6[0]:-}" ] && ordered+=("${list6[0]}")
    [ -n "${list4[0]:-}" ] && ordered+=("${list4[0]}")
    [ -n "${list6[1]:-}" ] && ordered+=("${list6[1]}")
    [ -n "${list4[1]:-}" ] && ordered+=("${list4[1]}")
  else
    [ -n "${list4[0]:-}" ] && ordered+=("${list4[0]}")
    [ -n "${list6[0]:-}" ] && ordered+=("${list6[0]}")
    [ -n "${list4[1]:-}" ] && ordered+=("${list4[1]}")
    [ -n "${list6[1]:-}" ] && ordered+=("${list6[1]}")
  fi
  deadline=$((SECONDS+4))
  for target in "${ordered[@]}"; do
    [ -n "$target" ] || continue
    left=$((deadline-SECONDS)); [ "$left" -gt 0 ] || break
    step_t=$((left > 1 ? 1 : left))
    if [[ "$target" =~ ^[0-9A-Fa-f:]+$ && "$target" == *:* ]]; then
      [ -n "$NET_IF_V6" ] || continue; iface=$NET_IF_V6; family=6
    else
      [ -n "$NET_IF_V4" ] || continue; iface=$NET_IF_V4; family=4
    fi
    out=$(timeout "${step_t}s" ping -"$family" -I "$iface" -c 1 -W "$step_t" "$target" 2>/dev/null)
    if [ $? -eq 0 ]; then
      ms=$(awk -F'time=' '/time=/{gsub(/ ms.*/,"",$2); printf "%.0f\n",$2; exit}' <<<"$out")
      if [[ "$ms" =~ ^[0-9]+$ ]]; then
        echo ok >"$result"
        [ -n "$latency_file" ] && printf '%s\n' "$ms" >"$latency_file"
        return 0
      fi
    fi
  done
  echo fail >"$result"
  return 1
}

probe_handshake_target(){
  local target=$1 ips ip4 ip6 conn result=""
  command -v openssl >/dev/null || { tell_warn "openssl 未安装, 无法验证"; return 1; }
  reload_net_cache
  ips=$(resolve_addresses "$target" 2>/dev/null || true)
  ip4=$(awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/{print;exit}' <<<"$ips")
  ip6=$(awk '/:/{print;exit}' <<<"$ips")
  local -a candidates=()
  if [ -z "$NET_IPV4" ] && [ "$IPV6_OK" = 1 ]; then
    [ -n "$ip6" ] && candidates+=("[$ip6]:443")
    [ -n "$ip4" ] && candidates+=("$ip4:443")
  else
    [ -n "$ip4" ] && candidates+=("$ip4:443")
    [ -n "$ip6" ] && candidates+=("[$ip6]:443")
  fi
  candidates+=("$target:443")
  for conn in "${candidates[@]}"; do
    result=$(echo | timeout 10 openssl s_client -connect "$conn" -servername "$target" -alpn h2 -tls1_3 2>/dev/null)
    grep -q "TLSv1.3" <<<"$result" && break
  done
  grep -q "TLSv1.3" <<<"$result" || { tell_warn "不支持 TLS 1.3 协议"; return 1; }
  grep -q "ALPN protocol: h2" <<<"$result" || { tell_warn "不支持 HTTP/2 协议"; return 1; }
  grep -qi "X25519" <<<"$result" || { tell_warn "未检测到 X25519 特性"; return 1; }
  tell_ok "验证通过"; return 0
}

ssh_ports(){
  local _ssh_conf
  {
    [ -n "$SSH_CONNECTION" ] && awk '{print $4}' <<<"$SSH_CONNECTION"
    ss -Hlntp 2>/dev/null | awk '/users:\(\("(sshd|sshd-session|dropbear)"/{print $4}' | sed 's/.*://'
    systemctl show -p Listen --value ssh.socket sshd.socket 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/ || $i ~ /^[0-9]+$/){sub(/.*:/,"",$i); print $i}}'
    [ -f /etc/ssh/sshd_config ] && sed -n 's/^[[:space:]]*[Pp]ort[[:space:]]\+\([0-9]\+\).*/\1/p' /etc/ssh/sshd_config
    if [ -d /etc/ssh/sshd_config.d ]; then
      for _ssh_conf in /etc/ssh/sshd_config.d/*.conf; do
        [ -f "$_ssh_conf" ] || continue
        sed -n 's/^[[:space:]]*[Pp]ort[[:space:]]\+\([0-9]\+\).*/\1/p' "$_ssh_conf"
      done
    fi
    command -v sshd >/dev/null 2>&1 && sshd -T 2>/dev/null | awk '/^port /{print $2}'
  } | grep -E '^[1-9][0-9]*$' | sort -un || true
}

node_ports(){
  local file
  for file in "$NODE_DIR"/*.json; do
    [ -e "$file" ] || continue
    jq -r '.port // empty' "$file" 2>/dev/null || true
  done | grep -E '^[1-9][0-9]*$'
}

protected_ports(){
  { ssh_ports; node_ports; wg_config_listen_port; } | grep -E '^[1-9][0-9]*$' | sort -un
}

listening_ports(){ ss -Hln"$1" 2>/dev/null | awk '{print $4}' | sed 's/.*://' | grep -E '^[0-9]+$' | sort -u; }

singbox_listening_ports(){
  systemctl is-active --quiet sing-box 2>/dev/null || return 0
  ss -Hlnp"$1" 2>/dev/null | awk '/users:\(\("sing-box"/{print $4}' | sed 's/.*://' | grep -E '^[0-9]+$' | sort -u
}

hopping_node(){
  local file value
  for file in "$NODE_DIR"/*.json; do
    value=$(jq -r '.hopping//""' "$file" 2>/dev/null) || return 2
    [ -n "$value" ] && { printf '%s' "$file"; return 0; }
  done
  return 1
}

sync_hopping_rules(){
  local file range port first last hop_rc script=''
  file=$(hopping_node); hop_rc=$?
  [ "$hop_rc" -eq 1 ] && { nft list table inet "$HOP_TABLE" >/dev/null 2>&1 && nft delete table inet "$HOP_TABLE" >/dev/null 2>&1 || true; return 0; }
  [ "$hop_rc" -eq 0 ] || return 1
  range=$(jq -r '.hopping // empty' "$file") || return 1
  port=$(jq -r '.port // empty' "$file") || return 1
  [[ "$range" =~ ^([1-9][0-9]*)-([1-9][0-9]*)$ ]] || return 1
  first=${BASH_REMATCH[1]}; last=${BASH_REMATCH[2]}
  is_pos_int "$port" && [ "$port" -le 65535 ] || return 1
  [ "$first" -le "$last" ] && [ "$last" -le 65535 ] || return 1
  script="add table inet $HOP_TABLE\nflush table inet $HOP_TABLE\nadd chain inet $HOP_TABLE prerouting { type nat hook prerouting priority dstnat; policy accept; }\nadd rule inet $HOP_TABLE prerouting iifname != { \"lo\", \"$TUN_IF\", \"$WG_SRV_IF\", \"$WG_CLI_IF\", \"$WARP_IF\" } udp dport $range redirect to :$port\n"
  nft -f <(printf '%b' "$script") >/dev/null 2>&1
}

clear_hopping_rules(){ nft delete table inet "$HOP_TABLE" 2>/dev/null || true; }

sync_resolved_dns_route(){
  command -v resolvectl >/dev/null 2>&1 || return 0
  systemctl is-active --quiet systemd-resolved 2>/dev/null || return 0
  local mode="true" iface if4 if6
  if4=${NET_IF_V4:-$(default_iface 4)}
  if6=${NET_IF_V6:-$(default_iface 6)}
  exit_tunnel_active && mode="false"
  for iface in $(printf '%s\n%s\n' "$if4" "$if6" | grep -v '^[[:space:]]*$' | sort -u); do
    resolvectl default-route "$iface" "$mode" 2>/dev/null || true
  done
}

detect_phys_stack(){
  PHYS_V6_KERNEL=1
  ! kernel_ipv6_enabled && PHYS_V6_KERNEL=0
  if [ "$PHYS_V6_KERNEL" = 0 ]; then
    PHYS_STACK="v4"; PHYS_STRATEGY="ipv4_only"
  elif [ -n "$NET_IPV4" ] && [ "$IPV6_OK" = 1 ]; then
    PHYS_STACK="both"; PHYS_STRATEGY="prefer_ipv4"
  elif [ -n "$NET_IPV4" ]; then
    PHYS_STACK="v4"; PHYS_STRATEGY="ipv4_only"
  elif [ "$IPV6_OK" = 1 ]; then
    PHYS_STACK="v6"; PHYS_STRATEGY="ipv6_only"
  else
    PHYS_STACK="both"; PHYS_STRATEGY="prefer_ipv4"
  fi
}


# ------------------------------------------------------------------------------
# Module : 30_acme.sh
# Layer  : TLS / ACME
# Purpose: Domain validation, shared ACME challenge selector, and certificate lifecycle
# ------------------------------------------------------------------------------

ACME_CHALLENGE_RESULT=""

prompt_acme_challenge(){
  local title=${1:-选择证书验证方式:} old_state=${2:-} mode="" v1 v2 v3 v4
  while :; do
    printf '\n%b%s%b\n' "${CYAN}" "$title" "${PLAIN}"
    menu_item 1 "HTTP         (推荐 需放行80端口)"
    menu_item 2 "TLS-ALPN     (推荐 需放行443端口)"
    menu_item 3 "Cloudflare API"
    menu_item 4 "阿里云 DNS API"
    menu_item 5 "ACME-DNS API"
    case $(prompt "请选择方式" 1) in
      1) mode=http; break ;;
      2) mode=alpn; break ;;
      3) v1=$(prompt "Cloudflare API Token")
         [ -n "$v1" ] || { tell_warn "API Token 不能为空"; sleep 1; continue; }
         mode=dns_cloudflare
         state_set cf_token "$v1" || { [ -n "$old_state" ] && state_restore "$old_state" || true; CERT_PRE_STATE=""; return 1; }
         break ;;
      4) v1=$(prompt "AccessKeyId"); v2=$(prompt "AccessKeySecret")
         [ -n "$v1" ] && [ -n "$v2" ] || { tell_warn "AccessKey 不能为空"; sleep 1; continue; }
         mode=dns_alidns
         { state_set ali_key "$v1" && state_set ali_secret "$v2"; } || { [ -n "$old_state" ] && state_restore "$old_state" || true; CERT_PRE_STATE=""; return 1; }
         break ;;
      5) v1=$(prompt "server_url"); v2=$(prompt "username"); v3=$(prompt "password"); v4=$(prompt "subdomain")
         [ -n "$v1" ] && [ -n "$v2" ] && [ -n "$v3" ] && [ -n "$v4" ] || { tell_warn "ACME-DNS 参数不能为空"; sleep 1; continue; }
         mode=dns_acmedns
         { state_set acmedns_url "$v1" && state_set acmedns_user "$v2" && state_set acmedns_pass "$v3" && state_set acmedns_sub "$v4"; } || { [ -n "$old_state" ] && state_restore "$old_state" || true; CERT_PRE_STATE=""; return 1; }
         break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1; ui_clear ;;
    esac
  done
  ACME_CHALLENGE_RESULT="$mode"
  return 0
}

render_certificate_status(){
  local domain crt="" fallback_crt="" expiry days file
  domain=$(state_get domain) || return 1; [ -n "$domain" ] || return 0
  tell ""; tell "全局域名: $domain | 验证: $(state_get challenge)"
  while IFS= read -r file; do
    if openssl x509 -in "$file" -noout -checkhost "$domain" >/dev/null 2>&1; then
      [ -z "$fallback_crt" ] && fallback_crt="$file"
      if openssl x509 -in "$file" -noout -checkend 0 >/dev/null 2>&1; then
        crt="$file"; break
      fi
    fi
  done < <(find "$ACME_DIR" -type f -name '*.crt' 2>/dev/null)
  [ -n "$crt" ] || crt="$fallback_crt"
  [ -n "$crt" ] || { tell "${YELLOW}证书状态: 未找到匹配域名的证书${PLAIN}"; return 0; }
  expiry=$(openssl x509 -enddate -noout -in "$crt" 2>/dev/null | cut -d= -f2)
  [ -n "$expiry" ] || { tell "${RED}证书状态: 无法读取${PLAIN}"; return 0; }
  days=$(( ( $(date -d "$expiry" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
  tell "到期时间: $expiry | 剩余: ${days} 天"
  systemctl is-active --quiet sing-box || tell_warn "服务离线, 无法自动续期"
}

validate_domain(){
  local domain=$1 resolved resolved_l ipv4 ipv6_l
  reload_net_cache
  resolved=$(resolve_addresses "$domain")
  [ -n "$resolved" ] || { tell_warn "无法解析该域名"; return 1; }
  resolved_l=$(printf '%s\n' "$resolved" | tr '[:upper:]' '[:lower:]')
  ipv4=$NET_IPV4
  ipv6_l=$(printf '%s' "$NET_IPV6" | tr '[:upper:]' '[:lower:]')
  if ! { [ -n "$ipv4" ] && grep -Fqx "$ipv4" <<<"$resolved_l"; } && ! { [ -n "$ipv6_l" ] && grep -Fqx "$ipv6_l" <<<"$resolved_l"; }; then
    tell_warn "域名解析地址与本地 IP 不匹配"; return 1
  fi
  case $(state_get challenge) in
    http) grep -qx 80 <<<"$(listening_ports t)" && { tell_warn "本机 80 端口已被占用"; return 1; } ;;
    alpn) grep -qx 443 <<<"$(listening_ports t)" && { tell_warn "本机 443 端口已被占用"; return 1; } ;;
  esac
  tell_ok "解析记录正常"; return 0
}

certificate_ready(){
  local domain=$1 key cert_pub key_pub file domain_lower
  [ -n "$domain" ] || return 1
  domain_lower=$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')
  while IFS= read -r file; do
    openssl x509 -in "$file" -noout -checkhost "$domain" >/dev/null 2>&1 || continue
    openssl x509 -in "$file" -noout -checkend 0 >/dev/null 2>&1 || continue
    cert_pub=$(openssl x509 -in "$file" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null)
    [ -n "$cert_pub" ] || continue
    key="${file%.crt}.key"
    [ -f "$key" ] || continue
    key_pub=$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null)
    if [ -n "$key_pub" ] && [ "$key_pub" = "$cert_pub" ]; then
      return 0
    fi
  done < <(find "$ACME_DIR/certificates" -type f -path "*/${domain_lower}/${domain_lower}.crt" 2>/dev/null)
  return 1
}

wait_for_certificate(){
  local domain=$1 pid=${2:-} log_file=${3:-} log elapsed=0
  tell "等待证书签发完成: $domain"
  while :; do
    if certificate_ready "$domain"; then
      tell_ok "证书已成功签发并完成校验"
      return 0
    fi
    if [ -n "$pid" ] && { ! kill -0 "$pid" 2>/dev/null || [[ "$(ps -o stat= -p "$pid" 2>/dev/null)" == Z* ]]; }; then
      tell_warn "证书签发进程已退出, 证书签发失败"
      if [ -n "$log_file" ] && [ -s "$log_file" ]; then tell "$(tail -n 12 "$log_file" 2>/dev/null)"; fi
      return 1
    fi
    if [ -z "$pid" ] && ! systemctl is-active --quiet sing-box; then
      tell_warn "sing-box 已停止, 证书签发失败"
      log=$(journalctl -u sing-box -n 8 --no-pager 2>/dev/null)
      [ -n "$log" ] && tell "$log"
      return 1
    fi
    elapsed=$((elapsed+1))
    if [ "$elapsed" -gt 300 ]; then
      tell_warn "证书签发超时(5分钟), 请检查网络和 DNS 配置"
      return 1
    fi
    sleep 1
  done
}

setup_certificate(){
  local domain email mode old_state v1 v2 v3 v4
  [ -n "$(state_get domain)" ] && [ -n "$(state_get email)" ] && certificate_ready "$(state_get domain)" && { CERT_PRE_STATE=""; return 0; }
  has_acme_support || { tell_warn "系统组件缺失, 无法进行自动签发"; wait_key; return 1; }
  old_state=$(state_snapshot) || return 1
  CERT_PRE_STATE="$old_state"
  printf '\n%b该协议需要绑定域名并签发证书%b\n' "${YELLOW}" "${PLAIN}"
  domain=$(sanitize_domain "$(prompt '输入域名')")
  [ -n "$domain" ] || { CERT_PRE_STATE=""; return 1; }
  email=$(prompt "ACME 通知邮箱" "admin@$domain"); [ -n "$email" ] || { CERT_PRE_STATE=""; return 1; }
  prompt_acme_challenge "选择域名证书验证方式:" "$old_state" || return 1
  mode="$ACME_CHALLENGE_RESULT"
  state_set challenge "$mode" && state_set domain "$domain" && state_set email "$email" || { state_restore "$old_state" || true; CERT_PRE_STATE=""; return 1; }
  if ! validate_domain "$domain"; then
    prompt_yes "验证存在异常, 是否强制继续" || { state_restore "$old_state" || true; CERT_PRE_STATE=""; return 1; }
  fi
  return 0
}

acme_options(){
  local domain=$1 body email challenge token key secret user pass sub url
  email=$(state_get email) || return 1
  challenge=$(state_get challenge) || return 1
  body=$(jq -n --arg d "$domain" --arg e "$email" --arg dir "$ACME_DIR" \
    '{domain:[$d],default_server_name:$d,email:$e,data_directory:$dir,provider:"letsencrypt",
      key_type:"p256"}') || return 1
  case "$challenge" in
    alpn) body=$(jq '.disable_http_challenge=true' <<<"$body") || return 1 ;;
    dns_cloudflare)
      token=$(state_get cf_token) || return 1
      body=$(jq --arg t "$token" '.dns01_challenge={provider:"cloudflare",api_token:$t}' <<<"$body") || return 1 ;;
    dns_alidns)
      key=$(state_get ali_key) || return 1; secret=$(state_get ali_secret) || return 1
      body=$(jq --arg k "$key" --arg s "$secret" '.dns01_challenge={provider:"alidns",access_key_id:$k,access_key_secret:$s}' <<<"$body") || return 1 ;;
    dns_acmedns)
      user=$(state_get acmedns_user) || return 1; pass=$(state_get acmedns_pass) || return 1
      sub=$(state_get acmedns_sub) || return 1; url=$(state_get acmedns_url) || return 1
      body=$(jq --arg u "$user" --arg p "$pass" --arg s "$sub" --arg r "$url" '.dns01_challenge={provider:"acmedns",username:$u,password:$p,subdomain:$s,server_url:$r}' <<<"$body") || return 1 ;;
    *) body=$(jq '.disable_tls_alpn_challenge=true' <<<"$body") || return 1 ;;
  esac
  printf '%s' "$body"
}

cleanup_old_domain_assets(){
  local domain=$1 dir rc=0
  [ -n "$domain" ] || return 0
  local d_low; d_low=$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')
  for dir in "$ACME_DIR"/certificates/*/"$d_low"; do
    [ -d "$dir" ] || continue
    rm -rf -- "$dir" || rc=1
  done
  return "$rc"
}

acme_domain_assets_exist(){
  local domain=$1 dir
  [ -n "$domain" ] || return 1
  local d_low; d_low=$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')
  for dir in "$ACME_DIR"/certificates/*/"$d_low"; do
    [ -d "$dir" ] && return 0
  done
  return 1
}


# ------------------------------------------------------------------------------
# Module : 40_singbox_compiler.sh
# Layer  : Config Compiler
# Purpose: Declarative sing-box JSON compiler (inbounds, exit, TUN, route, DNS)
# ------------------------------------------------------------------------------

config_build_inbounds(){
  local domain=$1 node_files tls_extra='{}' providers='[]' file
  local listen_addr; listen_addr=$(default_listen_addr)
  local inbounds='[]'
  node_files=()
  for file in "$NODE_DIR"/*.json; do
    [ -e "$file" ] || continue
    node_files+=("$file")
  done
  if [ ${#node_files[@]} -gt 0 ]; then
    if jq -se 'any(.[]; .tls_mode == "acme")' "${node_files[@]}" >/dev/null 2>&1; then
      [ -n "$domain" ] || return 1
      providers=$(jq -n --arg t "$CERT_TAG" --argjson a "$(acme_options "$domain")" '[$a+{type:"acme",tag:$t}]') || return 1
      tls_extra=$(jq -n --arg t "$CERT_TAG" '{certificate_provider:$t}') || return 1
    fi
    inbounds=$(jq -s --arg d "$domain" --arg listen "$listen_addr" --argjson x "$tls_extra" '
      [ .[] |
        (.inbound + {listen:$listen}) as $in |
        if .tls_mode=="acme" then
          $in * {tls: ({enabled:true,server_name:$d}
                      + (if .alpn then {alpn:.alpn} else {} end)
                      + $x)}
        else $in end ]' "${node_files[@]}") || return 1
  fi
  jq -n --argjson inbounds "$inbounds" --argjson providers "$providers" \
    '{inbounds:$inbounds,providers:$providers}'
}

config_build_exit(){
  local selected=$1 dns_direct_tag=$2 phys_stack=${3:-both} phys_strategy
  local outbounds peer_host='' final='direct' use_tun=0 exit_if=''
  outbounds=$(jq -cn --argjson mark "$WG_FWMARK_BYPASS_DEC" '[{type:"direct",tag:"direct",routing_mark:$mark,udp_fragment:true}]')
  case "$phys_stack" in
    v4) phys_strategy="ipv4_only" ;;
    v6) phys_strategy="ipv6_only" ;;
    *) phys_strategy="prefer_ipv4" ;;
  esac

  if [ "$selected" = "wireguard" ] && wg_cli_enabled; then
    outbounds=$(jq -cn --argjson base "$outbounds" --arg iface "$WG_CLI_IF" --argjson tmark "$WG_FWMARK_TUN_DNS_DEC" '$base + [{type:"direct",tag:"wireguard",bind_interface:$iface,routing_mark:$tmark,udp_fragment:true}]') || return 1
    peer_host=$(wg_config_peer_host)
    final="wireguard"; use_tun=0; exit_if="$WG_CLI_IF"
  elif [ "$selected" = "warp" ]; then
    local warp_params=""
    warp_params=$(warp_resolve_params) || { tell_warn "WARP 配置不完整" >&2; return 1; }
    outbounds=$(jq -cn --argjson base "$outbounds" --arg iface "$WARP_IF" --argjson tmark "$WG_FWMARK_TUN_DNS_DEC" '$base + [{type:"direct",tag:"warp",bind_interface:$iface,routing_mark:$tmark,udp_fragment:true}]') || return 1
    peer_host=$(jq -r '.endpoint_host' <<<"$warp_params")
    final="warp"; use_tun=0; exit_if="$WARP_IF"
  elif [ "$selected" != direct ] && [ "$selected" != wireguard ] && [ "$selected" != warp ]; then
    if [ -f "$PEER_DIR/$selected.json" ]; then
      outbounds=$(jq -n --argjson base "$outbounds" --slurpfile peer "$PEER_DIR/$selected.json" \
        --arg resolver "$dns_direct_tag" --arg pstrat "$phys_strategy" \
        '$base + [($peer[0].outbound + {domain_resolver:{server:$resolver,strategy:$pstrat}})]') || return 1
      final=$selected; use_tun=1
      peer_host=$(client_peer_server "$PEER_DIR/$selected.json")
    else
      tell_warn "出口节点 $selected 文件不存在, 回退直连" >&2
    fi
  fi

  jq -n --argjson outbounds "$outbounds" \
    --arg host "$peer_host" --arg final "$final" --argjson tun "$use_tun" --arg eif "$exit_if" \
    '{outbounds:$outbounds,peer_host:$host,final:$final,use_tun:$tun,exit_if:$eif}'
}

config_build_tun_inbounds(){
  local inbounds=$1 endpoint_host=${2:-} route='["0.0.0.0/0","::/0"]' exclude='[]'
  local tun_addr='["172.19.0.1/30","fdfe:dcba:9876::1/126"]'
  local tun_family="both"
  if ! kernel_ipv6_enabled; then
    tun_family="v4"
    route='["0.0.0.0/0"]'
    tun_addr='["172.19.0.1/30"]'
  fi

  local ssh_peer="" local_ips="" wg_srv_cidrs=""
  [ -n "$SSH_CONNECTION" ] && ssh_peer=${SSH_CONNECTION%%[[:space:]]*}
  local_ips=$(ip -o addr show 2>/dev/null | awk -v t1="$TUN_IF" -v t2="$WG_SRV_IF" -v t3="$WG_CLI_IF" -v t4="$WARP_IF" '$2!=t1 && $2!=t2 && $2!=t3 && $2!=t4 {print $4}' | cut -d/ -f1 | grep -v '^127\.' | grep -v '^::1$' | grep -v '^fe80:' || true)
  if wg_srv_enabled; then
    wg_srv_cidrs=$(jq -r '.address[]? // empty' "$WG_SRV_CONF" 2>/dev/null || true)
  fi
  exclude=$(jq -cn --arg ep "$endpoint_host" --arg ssh "$ssh_peer" --arg lips "$local_ips" --arg wgs "$wg_srv_cidrs" --arg fam "$tun_family" '
    def to_cidr:
      if test("^[0-9]+(\\.[0-9]+){3}/[0-9]+$") then .
      elif test("^[0-9]+(\\.[0-9]+){3}$") then . + "/32"
      elif (contains(":") and contains("/")) then .
      elif contains(":") then . + "/128"
      else empty end;
    (["127.0.0.0/8", "::1/128"]
     + ([$ep, $ssh] + ($lips | split("\n")) + ($wgs | split("\n")) | map(select(length > 0) | to_cidr)))
    | unique
    | if $fam == "v4" then map(select(contains(":") | not)) else . end') || return 1

  jq -n --argjson list "$inbounds" --arg name "$TUN_IF" --argjson addr "$tun_addr" --argjson route "$route" --argjson exclude "$exclude" '
    [{type:"tun",tag:"tun-in",interface_name:$name,
      address:$addr,
      dns_mode:"hijack",
      auto_route:true,auto_redirect:true,
      strict_route:false,
      mtu:1500,
      route_address:$route,
      route_exclude_address:$exclude}
    ] + $list'
}

config_build_rules(){
  local peer_host=$1 mode=${2:-dual} use_tun=${3:-0} final=${4:-direct} has_dns_in=${5:-0}
  local ssh_rule_ports='[]' ssh_client_ips='[]'
  if [ "$use_tun" != 1 ]; then
    jq -n --arg mode "$mode" --arg final "$final" --argjson dns_in "$has_dns_in" '
      (if $dns_in == 1 then [{inbound:["dns-in-v4","dns-in-v6","dns-in-wg4","dns-in-wg6"],action:"hijack-dns"}] else [] end)
      + (if $final=="warp" and $mode=="ipv4" then [
           {ip_cidr:["::/0"],action:"route",outbound:"direct"},
           {ip_cidr:["0.0.0.0/0"],action:"route",outbound:"warp"},
           {action:"resolve"},
           {ip_cidr:["0.0.0.0/0"],action:"route",outbound:"warp"},
           {ip_cidr:["::/0"],action:"route",outbound:"direct"}
         ]
         elif $final=="warp" and $mode=="ipv6" then [
           {ip_cidr:["::/0"],action:"route",outbound:"warp"},
           {ip_cidr:["0.0.0.0/0"],action:"route",outbound:"direct"},
           {action:"resolve"},
           {ip_cidr:["::/0"],action:"route",outbound:"warp"},
           {ip_cidr:["0.0.0.0/0"],action:"route",outbound:"direct"}
         ]
         else [{action:"resolve"}] end)'
    return 0
  fi
  ssh_rule_ports=$(ssh_ports | jq -Rsc 'split("\n") | map(select(length > 0) | tonumber)')
  ssh_client_ips=$(if [ -n "$SSH_CONNECTION" ]; then printf '%s\n' "$SSH_CONNECTION" | awk '{print $1}'; fi | jq -Rsc 'split("\n") | map(select((test("^[0-9]+(\\.[0-9]+){3}$") or (test("^[0-9A-Fa-f:]+$") and contains(":"))))) | map(if contains(":") then .+"/128" else .+"/32" end)')
  jq -n --arg host "$peer_host" --argjson ssh_ports "$ssh_rule_ports" --argjson ssh_client_ips "$ssh_client_ips" --argjson dns_in "$has_dns_in" '
    (if $dns_in == 1 then [{inbound:["dns-in-v4","dns-in-v6","dns-in-wg4","dns-in-wg6"],action:"hijack-dns"}] else [] end)
    + [{inbound:["tun-in"],network:"icmp",action:"bypass",outbound:"direct"}]
    + (if ($ssh_ports|length)>0 then
         [{inbound:["tun-in"],network:"tcp",source_port:$ssh_ports,action:"bypass",outbound:"direct"}]
       else [] end)
    + [{inbound:["tun-in"],network:"tcp",source_port:[80,443],action:"bypass",outbound:"direct"}]
    + [{inbound:["tun-in"],process_name:["ssh","sshd","sshd-session","sshd-auth","dropbear"],action:"bypass",outbound:"direct"}]
    + (if ($ssh_client_ips|length)>0 then
         [{inbound:["tun-in"],ip_cidr:$ssh_client_ips,action:"bypass",outbound:"direct"}]
       else [] end)
    + (if $host=="" then []
       elif ($host | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$")) then [{inbound:["tun-in"],ip_cidr:[($host+"/32")],action:"bypass",outbound:"direct"}]
       elif ($host | (test("^[0-9a-fA-F:]+$") and contains(":"))) then [{inbound:["tun-in"],ip_cidr:[($host+"/128")],action:"bypass",outbound:"direct"}]
       else [] end)
    + [{inbound:["tun-in"],port:53,action:"hijack-dns"},
       {inbound:["tun-in"],action:"sniff"},
       {inbound:["tun-in"],protocol:"ssh",action:"route",outbound:"direct"},
       {inbound:["tun-in"],protocol:"dns",action:"hijack-dns"}]
    + (if $host!="" and (($host | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$")) | not) and ((($host | test("^[0-9a-fA-F:]+$")) and ($host | contains(":"))) | not) then
         [{inbound:["tun-in"],domain:[($host|ascii_downcase)],action:"resolve"},
          {inbound:["tun-in"],domain:[($host|ascii_downcase)],action:"route",outbound:"direct"}]
       else [] end)'
}

config_build_dns(){
  local dns_strategy=$1 final=$2 warp_mode=${3:-} phys_stack=${4:-both} peer_host=${5:-} v6_kernel=${6:-1} exit_if=${7:-}
  jq -n --arg strategy "$dns_strategy" --arg detour "$final" --arg warp_mode "$warp_mode" \
        --arg phys "$phys_stack" --arg peer "$peer_host" --argjson v6 "$v6_kernel" \
        --arg eif "$exit_if" --argjson mark "$WG_FWMARK_BYPASS_DEC" --argjson tmark "$WG_FWMARK_TUN_DNS_DEC" \
        --arg cf_host "$DNS_CF_HOST" --argjson cf_v4 "$DNS_CF_V4" --argjson cf_v6 "$DNS_CF_V6" \
        --arg gg_host "$DNS_GG_HOST" --argjson gg_v4 "$DNS_GG_V4" --argjson gg_v6 "$DNS_GG_V6" '
    def doh($tag; $srv; $sni; $extra):
      {type:"https",tag:$tag,server:$srv,server_port:443,path:"/dns-query",
       connect_timeout:"2s",tcp_keep_alive:"30s",tcp_keep_alive_interval:"10s",
       tls:{enabled:true,server_name:$sni}} + $extra;
    def wg_udp($tag; $srv; $eif):
      {type:"udp",tag:$tag,server:$srv,server_port:53,bind_interface:$eif,routing_mark:$tmark,connect_timeout:"2s"};
    def make_race_rules($t):
      [$t[]|{action:"evaluate",server:.server,tag:.tag}]
      + [$t[]|{match_response:.tag,response_rcode:"NOERROR",action:"respond",race:true}]
      + [$t[]|{match_response:.tag,response_rcode:"NXDOMAIN",action:"respond",race:true}]
      + [$t[]|{match_response:.tag,response_rcode:"SERVFAIL",action:"respond"}]
      + [$t[]|{match_response:.tag,response_rcode:"REFUSED",action:"respond"}];
    def to_targets($svrs; $pfx; $short):
      [$svrs[]|{server:.tag,tag:(.tag|sub($pfx;$short)|if .==$short then $short+"cf" else . end)}];

    (if $phys=="v4" then $cf_v4 elif $phys=="v6" then $cf_v6 else ($cf_v4 + $cf_v6) end) as $cf_ips |
    (if $phys=="v4" then $gg_v4 elif $phys=="v6" then $gg_v6 else ($gg_v4 + $gg_v6) end) as $gg_ips |
    (if $phys=="v4" then "ipv4_only" elif $phys=="v6" then "ipv6_only" else "prefer_ipv4" end) as $pstrat |
    {type:"hosts",tag:"dns-bootstrap",path:[],predefined:{($cf_host):$cf_ips,($gg_host):$gg_ips}} as $bootstrap |
    ({routing_mark:$mark,domain_resolver:{server:"dns-bootstrap",strategy:$pstrat}}) as $d_extra |
    ([doh("dns-direct";"cloudflare-dns.com";"cloudflare-dns.com";$d_extra),
      doh("dns-direct-google";"dns.google";"dns.google";$d_extra)]
     + if $phys=="both" then
         [doh("dns-direct-cf6";"2606:4700:4700::1111";"cloudflare-dns.com";{routing_mark:$mark}),
          doh("dns-direct-gg6";"2001:4860:4860::8888";"dns.google";{routing_mark:$mark})]
       else [] end) as $direct_servers |
    to_targets($direct_servers; "^dns-direct-?"; "d-") as $direct_targets |
    (if $detour!="direct" and $peer!="" and (($peer|test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$"))|not) and ((($peer|test("^[0-9a-fA-F:]+$")) and ($peer|contains(":")))|not)
     then ($peer|ascii_downcase) as $p |
       (make_race_rules($direct_targets|map(.tag="p-"+.tag))|map(.+{domain:[$p]})) + [{domain:[$p],action:"route",server:"dns-direct"}]
     else [] end) as $peer_rules |
    if $detour=="direct" then
      {timeout:"3s",optimistic:true,servers:([$bootstrap]+$direct_servers),rules:make_race_rules($direct_targets),final:"dns-direct",strategy:$strategy}
    else
      ({bind_interface:$eif}) as $if_extra |
      (if $detour=="wireguard" and $v6==0 then
         [wg_udp("dns-remote";"1.1.1.1";$eif),
          wg_udp("dns-remote-google";"8.8.8.8";$eif)]
       elif $detour=="wireguard" then
         [wg_udp("dns-remote";"1.1.1.1";$eif),
          wg_udp("dns-remote-google";"8.8.8.8";$eif),
          wg_udp("dns-remote-cf6";"2606:4700:4700::1111";$eif),
          wg_udp("dns-remote-gg6";"2001:4860:4860::8888";$eif)]
       elif $detour=="warp" and $warp_mode=="ipv6" then
         [doh("dns-remote";"2606:4700:4700::1111";"cloudflare-dns.com";$if_extra),
          doh("dns-remote-google";"2001:4860:4860::8888";"dns.google";$if_extra)]
       elif ($detour=="warp" and $warp_mode=="ipv4") or ($detour=="warp" and $v6==0) then
         [doh("dns-remote";"1.1.1.1";"cloudflare-dns.com";$if_extra),
          doh("dns-remote-google";"8.8.8.8";"dns.google";$if_extra)]
       elif $detour=="warp" then
         [doh("dns-remote";"1.1.1.1";"cloudflare-dns.com";$if_extra),
          doh("dns-remote-google";"8.8.8.8";"dns.google";$if_extra),
          doh("dns-remote-cf6";"2606:4700:4700::1111";"cloudflare-dns.com";$if_extra),
          doh("dns-remote-gg6";"2001:4860:4860::8888";"dns.google";$if_extra)]
       else
         [doh("dns-remote";"cloudflare-dns.com";"cloudflare-dns.com";{detour:$detour}),
          doh("dns-remote-google";"dns.google";"dns.google";{detour:$detour})]
       end) as $remote_servers |
      {timeout:"3s",optimistic:true,servers:([$bootstrap]+$direct_servers+$remote_servers),
       rules:($peer_rules+make_race_rules(to_targets($remote_servers;"^dns-remote-?";"r-"))),
       final:"dns-remote",strategy:$strategy}
    end'
}

build_config(){
  local selected domain inbounds outbounds rules dns_block final use_tun peer_host exit_if
  local node_block exit_block dns_direct_tag dns_strategy auto_detect providers warp_mode
  local has_dns_in=0 wg_srv_ip4="" wg_srv_ip6=""
  reload_net_cache
  selected=$(state_get exit) || return 1
  domain=$(state_get domain) || return 1
  detect_phys_stack
  dns_direct_tag="dns-direct"

  node_block=$(config_build_inbounds "$domain") || return 1
  inbounds=$(jq -c '.inbounds' <<<"$node_block") || return 1
  providers=$(jq -c '.providers' <<<"$node_block") || return 1

  exit_block=$(config_build_exit "$selected" "$dns_direct_tag" "$PHYS_STACK") || return 1
  outbounds=$(jq -c '.outbounds' <<<"$exit_block") || return 1
  peer_host=$(jq -r '.peer_host' <<<"$exit_block") || return 1
  final=$(jq -r '.final' <<<"$exit_block") || return 1
  use_tun=$(jq -r '.use_tun' <<<"$exit_block") || return 1
  exit_if=$(jq -r '.exit_if' <<<"$exit_block") || return 1

  if [ "$final" = wireguard ] || [ "$final" = warp ] || wg_srv_enabled; then
    has_dns_in=1
    if wg_srv_enabled; then
      wg_srv_ip4=$(jq -r '.address[0] // empty' "$WG_SRV_CONF" 2>/dev/null | cut -d/ -f1)
      wg_srv_ip6=$(jq -r '.address[1] // empty' "$WG_SRV_CONF" 2>/dev/null | cut -d/ -f1)
    fi
    inbounds=$(jq -cn --argjson list "$inbounds" --argjson port "$WG_DNS_PORT" --argjson v6 "$PHYS_V6_KERNEL" --arg w4 "$wg_srv_ip4" --arg w6 "$wg_srv_ip6" '
      ([{type:"direct",tag:"dns-in-v4",listen:"127.0.0.1",listen_port:$port}]
       + (if $v6 == 1 then [{type:"direct",tag:"dns-in-v6",listen:"::1",listen_port:$port}] else [] end)
       + (if $w4 != "" then [{type:"direct",tag:"dns-in-wg4",listen:$w4,listen_port:$port}] else [] end)
       + (if $v6 == 1 and $w6 != "" then [{type:"direct",tag:"dns-in-wg6",listen:$w6,listen_port:$port}] else [] end))
      + $list') || return 1
  fi

  dns_strategy="prefer_ipv4"
  if [ "$PHYS_V6_KERNEL" = 0 ]; then
    dns_strategy="ipv4_only"
  elif [ "$final" = direct ]; then
    dns_strategy="$PHYS_STRATEGY"
  elif [ "$final" = warp ]; then
    warp_mode=$(warp_mode_get)
    case "$warp_mode" in
      ipv4) [ "$PHYS_STACK" = v4 ] && dns_strategy="ipv4_only" || dns_strategy="prefer_ipv4" ;;
      ipv6) [ "$PHYS_STACK" = v6 ] && dns_strategy="ipv6_only" || dns_strategy="prefer_ipv6" ;;
      dual) dns_strategy="prefer_ipv4" ;;
    esac
  fi

  if [ "$use_tun" = 1 ]; then
    inbounds=$(config_build_tun_inbounds "$inbounds" "$peer_host") || return 1
  fi

  rules=$(config_build_rules "$peer_host" "$( [ "$final" = warp ] && warp_mode_get || printf dual )" "$use_tun" "$final" "$has_dns_in") || return 1
  if [ "$use_tun" = 1 ]; then auto_detect="true"; else auto_detect="false"; fi
  dns_block=$(config_build_dns "$dns_strategy" "$final" "${warp_mode:-}" "$PHYS_STACK" "$peer_host" "$PHYS_V6_KERNEL" "$exit_if") || return 1

  jq -n --argjson inbounds "$inbounds" --argjson outbounds "$outbounds" \
        --argjson rules "$rules" \
        --argjson dns "$dns_block" --argjson providers "$providers" \
        --arg final "$final" --arg pstrat "$PHYS_STRATEGY" --argjson auto_detect "$auto_detect" '
    {log:{level:"warn",timestamp:true},
     dns:$dns,
     inbounds:$inbounds,
     outbounds:$outbounds,
     route:{rules:$rules,final:$final,
            default_domain_resolver:{server:"dns-direct",strategy:$pstrat},
            auto_detect_interface:$auto_detect}}
    | if ($providers|length)>0 then .certificate_providers=$providers else . end'
}

# ------------------------------------------------------------------------------
# Module : 41_singbox_service.sh
# Layer  : Service Runtime
# Purpose: sing-box binary installer, systemd unit/drop-in, and transactional apply/rollback
# ------------------------------------------------------------------------------

core_version(){
  [ -x "$CORE" ] || return 0
  "$CORE" version 2>/dev/null | awk '/version/{print $3; exit}'
}

asset_candidates(){
  case $(uname -m) in
    x86_64|amd64) printf '%s\n' linux-amd64 linux-amd64-glibc linux-amd64-musl ;;
    aarch64|arm64) printf '%s\n' linux-arm64 linux-arm64-glibc linux-arm64-musl ;;
    armv7l|armv8l) printf '%s\n' linux-armv7 linux-armv7-glibc linux-armv7-musl ;;
    armv6l) printf '%s\n' linux-armv6 ;;
    armv5l) printf '%s\n' linux-armv5 ;;
    i386|i686) printf '%s\n' linux-386 linux-386-glibc ;;
    riscv64) printf '%s\n' linux-riscv64 linux-riscv64-glibc ;;
    loongarch64) printf '%s\n' linux-loong64 linux-loong64-glibc ;;
    ppc64le) printf '%s\n' linux-ppc64le ;;
    s390x) printf '%s\n' linux-s390x ;;
    mips64el) printf '%s\n' linux-mips64le ;;
    mipsel) printf '%s\n' linux-mipsle ;;
  esac
}

release_json_load(){
  local json=""
  reload_net_cache
  if [ -n "$NET_IPV4" ]; then
    json=$(curl -4 -fsSL --retry 2 --retry-delay 1 --connect-timeout 10 -m 15 "$GH_API/releases/latest" 2>/dev/null) || json=""
  fi
  if [ -z "$json" ]; then
    json=$(curl -fsSL --retry 2 --retry-delay 1 --connect-timeout 10 -m 15 "$GH_API/releases/latest" 2>/dev/null) || return 1
  fi
  jq -e . >/dev/null 2>&1 <<<"$json" || return 1
  RELEASE_JSON_CACHE="$json"
}

release_json(){
  if [ -n "$RELEASE_JSON_CACHE" ]; then printf '%s' "$RELEASE_JSON_CACHE"; return 0; fi
  release_json_load || return 1
  printf '%s' "$RELEASE_JSON_CACHE"
}

remote_version(){
  local json tag
  json=$(release_json) || return 1
  tag=$(jq -er '.tag_name // empty' <<<"$json" 2>/dev/null) || return 1
  printf '%s\n' "${tag#v}"
}

install_core(){
  local json url asset candidate tmp found digest
  reload_net_cache
  json=$(release_json) || { tell_warn "获取版本信息失败或遭遇 API 限流"; return 1; }
  for candidate in $(asset_candidates); do
    url=$(jq -er --arg s "$candidate.tar.gz" '.assets[]?|select(.name|endswith($s))|.browser_download_url' <<<"$json" 2>/dev/null | head -1) || url=
    digest=$(jq -er --arg s "$candidate.tar.gz" '.assets[]?|select(.name|endswith($s))|.digest // empty' <<<"$json" 2>/dev/null | head -1) || digest=
    [ -n "$url" ] && { asset=$candidate; break; }
  done
  [ -n "$url" ] || { tell_warn "未找到匹配架构的安装包"; return 1; }
  mkdir -p /root || { tell_warn "/root 目录不可用"; return 1; }
  tmp=$(mktemp -d /root/.sbm-core.XXXXXX) || { tell_warn "临时目录创建失败"; return 1; }
  INSTALL_TMP_DIR="$tmp"
  if ! gh_curl_fetch "$url" "$tmp/core.tar.gz" 240 3; then
    rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "安装包下载失败"; return 1
  fi
  if [ -z "$digest" ]; then
    rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "发布元数据未提供安装包 SHA-256, 拒绝安装"; return 1
  fi
  local expected actual
  expected=${digest#sha256:}
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || { rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "安装包 SHA-256 格式无效"; return 1; }
  actual=$(sha256sum "$tmp/core.tar.gz" | awk '{print $1}')
  [ "${actual,,}" = "${expected,,}" ] || { rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "安装包 SHA-256 校验失败"; return 1; }
  tar -xzf "$tmp/core.tar.gz" -C "$tmp" || { rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "安装包解压失败"; return 1; }
  found=$(find "$tmp" -type f -name sing-box | head -1)
  [ -n "$found" ] || { rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "未找到二进制文件"; return 1; }
  local had_bak=0
  if [ -f "$CORE" ]; then cp -a "$CORE" "${CORE}.bak" && had_bak=1; fi
  if ! { cp "$found" "${CORE}.new" && chmod 755 "${CORE}.new" && mv -f "${CORE}.new" "$CORE"; }; then
    rm -f "${CORE}.new"
    [ "$had_bak" = 1 ] && rm -f "${CORE}.bak"
    rm -rf "$tmp"; INSTALL_TMP_DIR=""
    tell_warn "sing-box 二进制安装失败"
    return 1
  fi
  rm -rf "$tmp" || return 1
  INSTALL_TMP_DIR=""
  state_set asset "$asset" || return 1
  tell_ok "sing-box 内核已安装: $(core_version) [$asset]"
}

write_service(){
  local tmp changed=0
  tmp=$(mktemp) || return 1
  cat >"$tmp" <<EOF
[Unit]
Description=sing-box
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$SB_DIR
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
NoNewPrivileges=true
ExecStart=$CORE -D /var/lib/sing-box -c $CONFIG run
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
  if [ ! -f "$SERVICE_UNIT" ] || ! cmp -s "$tmp" "$SERVICE_UNIT"; then
    install -m644 "$tmp" "$SERVICE_UNIT" || { rm -f "$tmp"; return 1; }
    changed=1
  fi
  rm -f "$tmp"
  write_dropin || return 1
  if [ "$changed" = 1 ]; then
    SERVICE_UNIT_CHANGED=1
  fi
  if [ "$SERVICE_UNIT_CHANGED" = 1 ]; then
    systemctl daemon-reload || return 1
  fi
  return 0
}

write_dropin(){
  local tmp
  mkdir -p "$DROPIN_DIR" || return 1
  tmp=$(mktemp) || return 1
  cat >"$tmp" <<EOF
[Service]
ExecStartPre=-$SHORTCUT --wg-pre
ExecStartPost=-$SHORTCUT --sync
ExecStopPost=-$SHORTCUT --clear-hopping
EOF
  if [ ! -f "$DROPIN" ] || ! cmp -s "$tmp" "$DROPIN"; then
    install -m644 "$tmp" "$DROPIN" || { rm -f "$tmp"; return 1; }
    SERVICE_UNIT_CHANGED=1
  fi
  rm -f "$tmp"
  return 0
}

run_core_reinstall(){
  local success_msg=$1 apply_fail_msg=$2 install_fail_msg=$3
  if install_core; then
    if apply_config; then
      tell_ok "$success_msg"
      rm -f "${CORE}.bak"
    else
      tell_warn "$apply_fail_msg"
      if [ -f "${CORE}.bak" ]; then
        mv -f "${CORE}.bak" "$CORE" && apply_config_quiet || true
      fi
    fi
  else
    tell_warn "$install_fail_msg"
  fi
}

restore_config(){
  local backup=$1
  wg_kernel_clear_routing
  if [ -n "$backup" ] && [ -s "$backup" ]; then
    install -m600 "$backup" "$CONFIG" || return 1
    wg_kernel_sync_ifaces || true
    timeout 15 systemctl restart sing-box >/dev/null 2>&1 || return 1
    systemctl is-active --quiet sing-box || return 1
    wg_kernel_sync_routing || true
    sync_resolved_dns_route
  else
    rm -f "$CONFIG" || return 1
    wg_kernel_teardown_all
    timeout 15 systemctl stop sing-box >/dev/null 2>&1 || return 1
    systemctl is-active --quiet sing-box && return 1 || true
    sync_resolved_dns_route
  fi
}

_apply_rollback(){
  local prev_conf=$1
  if ! restore_config "$prev_conf"; then
    cleanup_release "$prev_conf"; flock -u 8; exec 8>&-; return 2
  fi
  APPLY_CONFIG_INSTALLED=0
  cleanup_release "$prev_conf"
  sync_hopping_rules || { flock -u 8; exec 8>&-; return 2; }
  flock -u 8; exec 8>&-; return 1
}

apply_config(){
  local tmp build_err error line guard=0 prev_conf=""
  APPLY_CONFIG_INSTALLED=0
  APPLY_LAST_ERR=""
  exec 8>"$CONFIG_LOCK" || { tell_warn "配置锁创建失败"; return 1; }
  flock -w 30 8 || { tell_warn "配置正在被其他任务修改"; exec 8>&-; return 1; }
  tmp=$(mktemp) || { flock -u 8; exec 8>&-; return 1; }
  register_cleanup "$tmp"
  if [ -f "$CONFIG" ]; then
    prev_conf=$(mktemp) || { cleanup_release "$tmp"; flock -u 8; exec 8>&-; tell_warn "配置备份文件创建失败"; return 1; }
    register_cleanup "$prev_conf"
    cp "$CONFIG" "$prev_conf" || { cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-; tell_warn "配置备份失败"; return 1; }
  fi
  build_err=$(mktemp) || { cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-; return 1; }
  register_cleanup "$build_err"
  if ! build_config >"$tmp" 2>"$build_err"; then
    if [ -s "$build_err" ]; then
      while IFS= read -r line; do tell "$line"; done <<<"$(head -4 "$build_err")"
    fi
    cleanup_release "$tmp" "$prev_conf" "$build_err"; flock -u 8; exec 8>&-; tell_warn "配置生成失败"; return 1
  fi
  cleanup_release "$build_err"
  [ -s "$tmp" ] || { cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-; tell_warn "配置写入异常"; return 1; }
  if ! error=$("$CORE" check -c "$tmp" 2>&1); then
    tell_warn "配置校验未通过:"
    while IFS= read -r line; do tell "$line"; done <<<"$(head -4 <<<"$error")"
    cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-; return 1
  fi
  if ! install -m600 "$tmp" "$CONFIG"; then
    cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-
    tell_warn "配置安装失败"
    return 1
  fi
  APPLY_CONFIG_INSTALLED=1
  cleanup_release "$tmp"
  if ! wg_kernel_sync_ifaces; then
    tell_warn "内核 WireGuard 网卡初始化失败${APPLY_LAST_ERR:+ (${APPLY_LAST_ERR})}, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  if ! timeout 15 systemctl restart sing-box >/dev/null 2>&1; then
    tell_warn "sing-box 重载/重启失败, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  sleep 1
  if systemctl is-failed --quiet sing-box 2>/dev/null; then
    tell_warn "sing-box 重载后进入失败状态, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  while ! systemctl is-active --quiet sing-box; do
    sleep 0.2; guard=$((guard+1)); [ "$guard" -gt 50 ] && break
  done
  if ! systemctl is-active --quiet sing-box; then
    tell_warn "服务启动异常:"
    while IFS= read -r line; do tell "$line"; done <<<"$(journalctl -u sing-box -n 5 --no-pager 2>/dev/null)"
    _apply_rollback "$prev_conf"; return $?
  fi
  if ! wg_kernel_sync_routing; then
    tell_warn "内核 WireGuard 策略路由同步失败${APPLY_LAST_ERR:+ (${APPLY_LAST_ERR})}, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  if ! sync_hopping_rules; then
    tell_warn "跳跃规则同步失败, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  cleanup_release "$prev_conf"
  sync_resolved_dns_route
  flock -u 8; exec 8>&-
  return 0
}

apply_config_quiet(){ apply_config >/dev/null 2>&1; }

# ------------------------------------------------------------------------------
# Module : 50_uri_codec.sh
# Layer  : URI Codec
# Purpose: Protocol share-URI renderer and inbound/outbound URI parser
# ------------------------------------------------------------------------------

render_share_uri(){
  local file=$1 kind name port meta hopping mode host uri
  reload_net_cache
  [ -n "$file" ] && [ -f "$file" ] || { tell_warn "节点文件不存在, 无法生成分享链接"; return 1; }
  kind=$(jq -er '.kind // empty' "$file" 2>/dev/null) || { tell_warn "节点配置读取失败, 无法生成分享链接"; return 1; }
  name=$(jq -er '.name // .tag // empty' "$file" 2>/dev/null) || return 1
  port=$(jq -er '.port // empty' "$file" 2>/dev/null) || return 1
  meta=$(jq -ec '.meta // {}' "$file" 2>/dev/null) || return 1
  hopping=$(jq -r '.hopping // ""' "$file" 2>/dev/null) || return 1
  mode=$(jq -r '.tls_mode // ""' "$file" 2>/dev/null) || return 1
  if [ "$mode" = acme ]; then
    host=$(state_get domain) || { tell_warn "证书域名状态读取失败, 生成链接失败"; return 1; }
    [ -n "$host" ] || { tell_warn "未识别到可用证书域名, 生成链接失败"; return 1; }
    uri=$(build_uri "$kind" "$name" "$port" "$meta" "$hopping" "$host")
    tell "${GREEN}$uri${PLAIN}"
    [ -n "$hopping" ] && tell "${SKY}跳跃配置:${PLAIN} ${YELLOW}${hopping}${PLAIN}"
    return
  fi
  local physical_v4="" physical_v6="" if4 if6 nic_v4_list="" nic_pub_v4="" nic_v6_list="" _ip
  if4=$(default_iface 4)
  if6=$(default_iface 6)
  if [ -n "$if4" ]; then
    nic_v4_list=$(ip -4 addr show dev "$if4" scope global 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1)
    while IFS= read -r _ip; do
      if is_public_v4 "$_ip"; then nic_pub_v4="$_ip"; break; fi
    done <<<"$nic_v4_list"
    if [ -n "$nic_pub_v4" ]; then
      if is_public_v4 "$NET_IPV4" && grep -Fqx "$NET_IPV4" <<<"$nic_v4_list"; then
        physical_v4="$NET_IPV4"
      else
        physical_v4="$nic_pub_v4"
      fi
    elif is_public_v4 "$NET_IPV4"; then
      physical_v4="$NET_IPV4"
    fi
  fi
  if [ -n "$if6" ]; then
    nic_v6_list=$(ip -6 addr show dev "$if6" scope global 2>/dev/null | awk '/inet6 / && !/tentative|dadfailed/ && tolower($2) !~ /^(fe80:|fc|fd|ff|::ffff:)/{print tolower($2)}' | cut -d/ -f1)
    if [ -n "$nic_v6_list" ]; then
      if is_public_v6 "$NET_IPV6" && grep -Fqx "${NET_IPV6,,}" <<<"$nic_v6_list"; then
        physical_v6="$NET_IPV6"
      elif [ "$IPV6_OK" = 1 ] || [ -n "$NET_IPV6" ] || [ -z "$NET_STACK" ] || [ "$NET_STACK" = none ]; then
        physical_v6=$(head -1 <<<"$nic_v6_list")
      fi
    fi
  fi
  if [ -n "$physical_v4" ]; then
    uri=$(build_uri "$kind" "$name" "$port" "$meta" "$hopping" "$physical_v4")
    tell "${GREEN}$uri${PLAIN}"
  fi
  if [ -n "$physical_v6" ]; then
    uri=$(build_uri "$kind" "$name" "$port" "$meta" "$hopping" "[$physical_v6]")
    tell "${GREEN}$uri${PLAIN}"
  fi
  if [ -z "$physical_v4$physical_v6" ]; then tell_warn "未识别到物理网卡公网 IP, 生成链接失败"; return; fi
  [ -n "$hopping" ] && tell "${SKY}跳跃配置:${PLAIN} ${YELLOW}${hopping}${PLAIN}"
  if [ "$kind" = "snell" ]; then tell_alert "Snell 分享链接可能不被所有客户端识别, 请手动复制 PSK"; fi
}

build_uri(){
  local kind=$1 name=$2 port=$3 meta=$4 hopping=$5 host=$6 uri="" sni_host
  sni_host=${host#[}; sni_host=${sni_host%]}
  case $kind in
    shadowsocks)
      local ss_method ss_password ss_userinfo ss_b64
      ss_method=$(jq -r .method <<<"$meta"); ss_password=$(jq -r .password <<<"$meta")
      if [[ "$ss_method" == 2022-* ]]; then
        ss_userinfo="$(uri_encode "$ss_method"):$(uri_encode "$ss_password")"
        uri="ss://${ss_userinfo}@${host}:${port}"
      else
        ss_b64=$(printf '%s:%s' "$ss_method" "$ss_password" | base64 -w0 2>/dev/null || printf '%s:%s' "$ss_method" "$ss_password" | base64 | tr -d '\n')
        ss_b64=$(printf '%s' "$ss_b64" | tr '+/' '-_' | tr -d '=')
        uri="ss://${ss_b64}@${host}:${port}"
      fi
      uri="${uri}#$(uri_encode "$name")" ;;
    vmess-tls|vmess-ws|vmess-grpc|vmess-http)
      local vmess_net vmess_security vmess_path vmess_host_meta
      case "$kind" in
        vmess-tls) vmess_net=tcp ;;
        vmess-ws) vmess_net=ws ;;
        vmess-grpc) vmess_net=grpc ;;
        vmess-http) vmess_net=h2 ;;
      esac
      vmess_security=$(jq -r '.security//"auto"' <<<"$meta")
      vmess_path=$(jq -r '.path//""' <<<"$meta")
      vmess_host_meta="$sni_host"
      local vmess_service_name
      vmess_service_name=$(jq -r '.service_name//""' <<<"$meta")
      local vmess_json vmess_b64
      vmess_json=$(jq -n \
        --arg ps "$name" \
        --arg add "$sni_host" \
        --arg port "$port" \
        --arg id "$(jq -r .uuid <<<"$meta")" \
        --argjson aid 0 \
        --arg scy "$vmess_security" \
        --arg net "$vmess_net" \
        --arg type "none" \
        --arg host "$vmess_host_meta" \
        --arg path "$vmess_path" \
        --arg service_name "$vmess_service_name" \
        --arg tls "tls" \
        --arg sni "$sni_host" \
        --arg alpn "" \
        '{v:"2",ps:$ps,add:$add,port:$port,id:$id,aid:$aid,scy:$scy,net:$net,type:$type,host:$host,path:(if $net=="grpc" and $path=="" then $service_name else $path end),tls:$tls,sni:$sni,alpn:$alpn}
        | if $service_name != "" then . + {serviceName:$service_name} else . end')
      vmess_b64=$(printf '%s' "$vmess_json" | base64 -w0 2>/dev/null)
      uri="vmess://${vmess_b64}" ;;
    vless-reality)
      uri="vless://$(jq -r .uuid <<<"$meta")@$host:$port?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(uri_encode "$(jq -r .target <<<"$meta")")&fp=chrome&pbk=$(uri_encode "$(jq -r .public_key <<<"$meta")")&sid=$(uri_encode "$(jq -r .short_id <<<"$meta")")&spx=%2F&type=tcp#$(uri_encode "$name")" ;;
    vless-tls)
      uri="vless://$(jq -r .uuid <<<"$meta")@$host:$port?encryption=none&flow=xtls-rprx-vision&security=tls&sni=$(uri_encode "$sni_host")&fp=chrome&type=tcp#$(uri_encode "$name")" ;;
    vless-ws)
      local vless_path
      vless_path=$(jq -r '.path//"/ws"' <<<"$meta")
      uri="vless://$(jq -r .uuid <<<"$meta")@$host:$port?encryption=none&security=tls&sni=$(uri_encode "$sni_host")&fp=chrome&type=ws&path=$(uri_encode "$vless_path")&host=$(uri_encode "$host")#$(uri_encode "$name")" ;;
    vless-grpc)
      local vless_service
      vless_service=$(jq -r '.service_name//"TunService"' <<<"$meta")
      uri="vless://$(jq -r .uuid <<<"$meta")@$host:$port?encryption=none&security=tls&sni=$(uri_encode "$sni_host")&fp=chrome&type=grpc&serviceName=$(uri_encode "$vless_service")#$(uri_encode "$name")" ;;
    hysteria2)
      local obfs_type obfs_pw obfs_str min_pkt max_pkt pkt_str
      obfs_type=$(jq -r '.obfs_type//""' <<<"$meta"); obfs_pw=$(jq -r '.obfs_password//""' <<<"$meta")
      min_pkt=$(jq -r '.min_packet_size//empty' <<<"$meta"); max_pkt=$(jq -r '.max_packet_size//empty' <<<"$meta")
      obfs_str=""; [ -n "$obfs_type" ] && obfs_str="&obfs=$(uri_encode "$obfs_type")&obfs-password=$(uri_encode "$obfs_pw")"
      pkt_str=""; [ -n "$min_pkt" ] && pkt_str="${pkt_str}&min_packet_size=${min_pkt}"
      [ -n "$max_pkt" ] && pkt_str="${pkt_str}&max_packet_size=${max_pkt}"
      if [ -n "$hopping" ]; then
        uri="hysteria2://$(uri_encode "$(jq -r .password <<<"$meta")")@$host:$hopping/?sni=$(uri_encode "$sni_host")${obfs_str}${pkt_str}#$(uri_encode "$name")"
      else
        uri="hysteria2://$(uri_encode "$(jq -r .password <<<"$meta")")@$host:$port/?sni=$(uri_encode "$sni_host")${obfs_str}${pkt_str}#$(uri_encode "$name")"
      fi ;;
    tuic)
      local tuic_cc
      tuic_cc=$(jq -r '.congestion_control//"bbr"' <<<"$meta")
      uri="tuic://$(jq -r .uuid <<<"$meta"):$(uri_encode "$(jq -r .password <<<"$meta")")@$host:$port?congestion_control=$tuic_cc&alpn=h3&udp_relay_mode=native&sni=$(uri_encode "$sni_host")&allow_insecure=0#$(uri_encode "$name")" ;;
    trojan)
      uri="trojan://$(uri_encode "$(jq -r .password <<<"$meta")")@$host:$port?security=tls&sni=$(uri_encode "$sni_host")#$(uri_encode "$name")" ;;
    trojan-ws)
      local trojan_path
      trojan_path=$(jq -r '.path//"/ws"' <<<"$meta")
      uri="trojan://$(uri_encode "$(jq -r .password <<<"$meta")")@$host:$port?security=tls&sni=$(uri_encode "$sni_host")&type=ws&path=$(uri_encode "$trojan_path")&host=$(uri_encode "$host")#$(uri_encode "$name")" ;;
    trojan-grpc)
      local trojan_service
      trojan_service=$(jq -r '.service_name//"TunService"' <<<"$meta")
      uri="trojan://$(uri_encode "$(jq -r .password <<<"$meta")")@$host:$port?security=tls&sni=$(uri_encode "$sni_host")&type=grpc&serviceName=$(uri_encode "$trojan_service")#$(uri_encode "$name")" ;;
    anytls)
      local a_pw a_meta
      a_pw=$(jq -r .password <<<"$meta")
      a_meta=$(jq -r '.client_metadata//empty' <<<"$meta")
      uri="anytls://$(uri_encode "$a_pw")@$host:$port/?sni=$(uri_encode "$sni_host")&insecure=0"
      [ -n "$a_meta" ] && uri="${uri}&client_metadata=$(uri_encode "$a_meta")"
      uri="${uri}#$(uri_encode "$name")" ;;
    socks)
      uri="socks5://$(uri_encode "$(jq -r .username <<<"$meta")"):$(uri_encode "$(jq -r .password <<<"$meta")")@$host:$port#$(uri_encode "$name")" ;;
    snell)
      local s_psk s_mode
      s_psk=$(uri_encode "$(jq -r .psk <<<"$meta")"); s_mode=$(jq -r '.mode//"default"' <<<"$meta")
      uri="snell://${s_psk}@$host:$port?version=6&mode=${s_mode}#$(uri_encode "$name")" ;;
  esac
  printf '%s' "$uri"
}

parse_uri(){
  local raw=$1 rest tail authority port_spec token low high
  local scheme query userinfo host port ports decoded_ss ss_pad
  raw="${raw#"${raw%%[![:space:]]*}"}"; raw="${raw%"${raw##*[![:space:]]}"}"
  [[ "$raw" == *://* ]] || return 1
  scheme=$(printf '%s' "${raw%%://*}" | tr '[:upper:]' '[:lower:]')
  rest=${raw#*://}
  case $rest in *\#*) rest=${rest%%\#*} ;; esac
  query=""; case $rest in *\?*) query=${rest#*\?}; rest=${rest%%\?*} ;; esac
  if { [ "$scheme" = ss ] || [ "$scheme" = shadowsocks ]; } && [[ "$rest" != *@* ]]; then
    decoded_ss=$(printf '%s' "${rest%/}" | tr '_-' '/+')
    ss_pad=$(( (4 - ${#decoded_ss}%4) % 4 ))
    [ "$ss_pad" -gt 0 ] && decoded_ss="${decoded_ss}$(printf '%*s' "$ss_pad" '' | tr ' ' '=')"
    decoded_ss=$(printf '%s' "$decoded_ss" | base64 -d 2>/dev/null || true)
    [[ "$decoded_ss" == *@* ]] || return 1
    rest="$decoded_ss"
  fi
  userinfo=""
  if [[ "$rest" == *@* ]]; then
    userinfo="${rest%@*}"
    rest="${rest##*@}"
    rest="${rest%%/*}"
  elif [ "$scheme" != vmess ]; then
    rest="${rest%%/*}"
  fi
  port=443; ports=""
  if [[ "$rest" == \[*\]* ]]; then
    host=${rest%%\]*}; host=${host#\[}
    tail=${rest##*\]}
    [ -n "$tail" ] && { [[ "$tail" == :* ]] || return 1; port_spec=${tail#:}; }
  else
    case "$rest" in
      *:*) host=${rest%%:*}; port_spec=${rest#*:} ;;
      *) host=$rest; port_spec="" ;;
    esac
  fi
  [ -n "$host" ] || return 1
  if [ -n "$port_spec" ] && [ "$scheme" != hysteria2 ] && [ "$scheme" != hy2 ]; then
    is_pos_int "$port_spec" && [ "$port_spec" -le 65535 ] || return 1
    port=$port_spec
  elif [ "$scheme" = hysteria2 ] || [ "$scheme" = hy2 ]; then
    if [ -n "$port_spec" ]; then
      IFS=',' read -ra authority <<<"$port_spec"
      [ "${#authority[@]}" -gt 0 ] || return 1
      for token in "${authority[@]}"; do
        if is_pos_int "$token"; then
          [ "$token" -le 65535 ] || return 1
        elif [[ "$token" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]]; then
          low=${token%-*}; high=${token#*-}
          [ "$low" -ge 1 ] && [ "$high" -le 65535 ] && [ "$low" -le "$high" ] || return 1
        else
          return 1
        fi
      done
      if [[ "$port_spec" == *-* || "$port_spec" == *,* ]]; then ports="$port_spec"; else port="$port_spec"; fi
    fi
  fi
  jq -n --arg scheme "$scheme" --arg query "$query" --arg userinfo "$userinfo" \
        --arg host "$host" --argjson port "$port" --arg ports "$ports" \
        '{scheme:$scheme,query:$query,userinfo:$userinfo,host:$host,port:$port,ports:$ports}'
}

query_value(){
  local context=$1 key=$2 pair pairs query
  query=$(jq -r '.query//""' <<<"$context")
  IFS='&' read -ra pairs <<<"$query"
  for pair in "${pairs[@]}"; do
    [[ "$pair" == *=* ]] && [ "${pair%%=*}" = "$key" ] && { uri_decode "${pair#*=}"; return 0; }
  done
  return 0
}

b64url_decode(){
  local s pad
  s=$(printf '%s' "$1" | tr '_-' '/+')
  pad=$(( (4 - ${#s} % 4) % 4 ))
  [ "$pad" -gt 0 ] && s="${s}$(printf '%*s' "$pad" '' | tr ' ' '=')"
  printf '%s' "$s" | base64 -d 2>/dev/null || true
}

split_userinfo(){
  local raw=$1 u_var=$2 p_var=$3 u p
  u=${raw%%:*}; p=${raw#*:}
  if [ "$p" = "$raw" ]; then u=$(uri_decode "$raw"); p=""
  else u=$(uri_decode "$u"); p=$(uri_decode "$p"); fi
  printf -v "$u_var" '%s' "$u"; printf -v "$p_var" '%s' "$p"
}

apply_outbound_transport(){
  local ob=$1 net=$2 path=$3 host=$4 svc=$5 allow_h2=${6:-0} allow_hu=${7:-0}
  case "$net" in
    ""|tcp) printf '%s' "$ob" ;;
    ws) jq --arg p "${path:-/}" --arg h "$host" '.transport=({type:"ws",path:$p}+(if $h!="" then {headers:{Host:$h}} else {} end))' <<<"$ob" ;;
    grpc) jq --arg s "$svc" '.transport={type:"grpc",service_name:$s}' <<<"$ob" ;;
    http|h2)
      [ "$allow_h2" = 1 ] || return 1
      jq --arg p "${path:-/}" --arg h "$host" '.transport={type:"http",path:$p}|if $h!="" then .transport.host=[$h] else . end' <<<"$ob" ;;
    httpupgrade)
      [ "$allow_hu" = 1 ] || return 1
      [ -n "$host" ] || { tell_warn "HTTPUpgrade 缺少 host 参数" >&2; return 1; }
      jq --arg p "${path:-/}" --arg h "$host" '.transport={type:"httpupgrade",path:$p,host:$h}' <<<"$ob" ;;
    *) return 1 ;;
  esac
}

parse_hy2_ports(){
  local spec=$1 validate=${2:-0} token low high
  local -a toks=()
  IFS=',' read -ra toks <<<"$spec"
  for token in "${toks[@]}"; do
    if [[ "$token" == *-* ]]; then
      if [ "$validate" = 1 ]; then
        [[ "$token" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || return 1
        low=${token%-*}; high=${token#*-}
        [ "$low" -ge 1 ] && [ "$high" -le 65535 ] && [ "$low" -le "$high" ] || return 1
      fi
      printf '%s
' "${token//-/:}"
    else
      if [ "$validate" = 1 ]; then is_pos_int "$token" && [ "$token" -le 65535 ] || return 1; fi
      printf '%s
' "${token}:${token}"
    fi
  done
}

uri_to_outbound(){
  local tag=$1 context=$2 outbound sni fingerprint insecure security network path vhost service
  local username password congestion alpn obfs_type obfs_pw hop_range flow udp_mode
  local disable_parrot s_mode min_pkt max_pkt raw_userinfo decoded_userinfo s_ver
  local ctx_scheme ctx_host ctx_port ctx_ports
  { IFS= read -r ctx_scheme; IFS= read -r ctx_host; IFS= read -r ctx_port; IFS= read -r ctx_ports; IFS= read -r raw_userinfo; } < <(
    jq -r '(.scheme//""), (.host//""), (.port//""), (.ports//""), (.userinfo//"")' <<<"$context"
  )
  sni=$(query_value "$context" sni); [ -n "$sni" ] || sni=$(query_value "$context" peer); [ -n "$sni" ] || sni="$ctx_host"
  fingerprint=$(query_value "$context" fp); [ -n "$fingerprint" ] || fingerprint=chrome
  insecure=$(query_value "$context" insecure); [ -n "$insecure" ] || insecure=$(query_value "$context" allowInsecure); [ -n "$insecure" ] || insecure=$(query_value "$context" allow_insecure)
  case "$ctx_scheme" in
    ss|shadowsocks)
      local ss_method ss_password plugin_raw plugin_name="" plugin_opts="" ss_decoded
      if [[ "$raw_userinfo" == *:* ]]; then
        split_userinfo "$raw_userinfo" ss_method ss_password
      else
        ss_decoded=$(b64url_decode "$(uri_decode "$raw_userinfo")")
        [[ "$ss_decoded" == *:* ]] || return 1
        ss_method=${ss_decoded%%:*}; ss_password=${ss_decoded#*:}
      fi
      [ -n "$ss_method" ] && [ -n "$ss_password" ] || return 1
      plugin_raw=$(query_value "$context" plugin)
      if [ -n "$plugin_raw" ]; then
        plugin_name=${plugin_raw%%;*}; plugin_opts=${plugin_raw#*;}
        [ "$plugin_name" = "$plugin_opts" ] && plugin_opts=""
      fi
      outbound=$(jq -n --arg tag "$tag" --arg server "$ctx_host" --argjson port "$ctx_port" --arg method "$ss_method" --arg password "$ss_password" --arg plugin "$plugin_name" --arg plugin_opts "$plugin_opts"         '{type:"shadowsocks",tag:$tag,server:$server,server_port:$port,method:$method,password:$password}
         | if $plugin!="" then .plugin=$plugin else . end | if $plugin_opts!="" then .plugin_opts=$plugin_opts else . end') ;;
    vmess)
      local vmess_security vmess_net vmess_path vmess_host vmess_service vmess_json vmess_server vmess_port vmess_uuid vmess_sni vmess_fp vmess_encryption vmess_aid vmess_alpn vmess_insecure vmess_tls_value
      if [ -n "$raw_userinfo" ]; then
        vmess_server=$ctx_host; vmess_port=$ctx_port; vmess_uuid=$(uri_decode "$raw_userinfo")
        vmess_net=$(query_value "$context" type); [ -n "$vmess_net" ] || vmess_net=tcp
        vmess_encryption=$(query_value "$context" encryption); [ -n "$vmess_encryption" ] || vmess_encryption=auto
        vmess_security=$(query_value "$context" security); [ -n "$vmess_security" ] || vmess_security=none
        vmess_path=$(query_value "$context" path); vmess_host=$(query_value "$context" host); vmess_service=$(query_value "$context" serviceName)
        vmess_sni=$(query_value "$context" sni); [ -n "$vmess_sni" ] || vmess_sni="$vmess_server"
        vmess_fp=$(query_value "$context" fp); [ -n "$vmess_fp" ] || vmess_fp=chrome
        case "$vmess_encryption" in auto|aes-128-gcm|chacha20-poly1305|none|zero) ;; *) return 1 ;; esac
        outbound=$(jq -n --arg tag "$tag" --arg server "$vmess_server" --argjson port "$vmess_port" --arg uuid "$vmess_uuid" --arg encryption "$vmess_encryption"           '{type:"vmess",tag:$tag,server:$server,server_port:$port,uuid:$uuid,security:$encryption,alter_id:0,packet_encoding:"xudp"}')
        outbound=$(apply_outbound_transport "$outbound" "$vmess_net" "$vmess_path" "$vmess_host" "$vmess_service" 1 0) || return 1
        if [ "$vmess_security" = tls ]; then
          outbound=$(jq --arg sni "$vmess_sni" --arg fp "$vmess_fp" '.tls={enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:$fp}}' <<<"$outbound")
        elif [ "$vmess_security" != none ]; then return 1; fi
      else
        vmess_json=$(b64url_decode "$ctx_host")
        jq -e 'type=="object"' <<<"$vmess_json" >/dev/null 2>&1 || return 1
        { IFS= read -r vmess_server; IFS= read -r vmess_port; IFS= read -r vmess_uuid; IFS= read -r sni
          IFS= read -r vmess_security; IFS= read -r vmess_net; IFS= read -r vmess_path; IFS= read -r vmess_host
          IFS= read -r vmess_service; IFS= read -r vmess_aid; IFS= read -r vmess_fp; IFS= read -r vmess_alpn
          IFS= read -r vmess_insecure; IFS= read -r vmess_tls_value; } < <(
          jq -r '(.add//""), (.port//443|tostring), (.id//""), (if (.sni//"")!="" then .sni elif (.host//"")!="" then .host else "" end),
            (if (.scy//"")=="" then "auto" else .scy end), (if (.net//"")=="" then "tcp" else .net end),
            (.path//""), (.host//""), (if (.serviceName//"")!="" then .serviceName else (.path//"") end),
            (((.aid//.alterId//0)|if .=="" or .==null then 0 else (try tonumber catch 0) end|floor|if .<0 then 0 else . end)|tostring),
            ((.tls|if type=="object" then .fingerprint else null end)//.fp//""),
            (((.tls|if type=="object" then .alpn else null end)//.alpn//"")|if type=="array" then join(",") else tostring end),
            (((.tls|if type=="object" then .insecure else null end)//.insecure//false)|tostring),
            (if (.tls|type)=="object" then (if .tls.enabled==false then "" else "tls" end) else (.tls//""|tostring) end)' <<<"$vmess_json" 2>/dev/null
        )
        vmess_server=$(trim_host "$vmess_server"); sni=$(trim_host "$sni"); [ -n "$sni" ] || sni="$vmess_server"
        is_pos_int "$vmess_port" && [ "$vmess_port" -le 65535 ] && [ -n "$vmess_server" ] && [ -n "$vmess_uuid" ] || return 1
        case "$vmess_security" in auto|none|zero|aes-128-gcm|chacha20-poly1305|aes-128-ctr) ;; *) return 1 ;; esac
        is_uint "$vmess_aid" || vmess_aid=0
        case "$vmess_insecure" in true|1) vmess_insecure=true ;; *) vmess_insecure=false ;; esac
        outbound=$(jq -n --arg tag "$tag" --arg server "$vmess_server" --argjson port "$vmess_port" --arg uuid "$vmess_uuid" --arg security "$vmess_security" --argjson aid "$vmess_aid"           '{type:"vmess",tag:$tag,server:$server,server_port:$port,uuid:$uuid,security:$security,alter_id:$aid,packet_encoding:"xudp"}')
        outbound=$(apply_outbound_transport "$outbound" "$vmess_net" "$vmess_path" "$vmess_host" "$vmess_service" 1 0) || return 1
        case "$vmess_tls_value" in
          tls|true)
            outbound=$(jq --arg sni "$sni" --arg fp "${vmess_fp:-chrome}" --argjson insecure "$vmess_insecure" --arg alpn "$vmess_alpn"               '.tls={enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:$fp},insecure:$insecure}
               | if $alpn!="" then ($alpn|split(",")|map(select(length>0))) as $a | if ($a|length)>0 then .tls.alpn=$a else . end else . end' <<<"$outbound") ;;
        esac
      fi ;;
    vless)
      security=$(query_value "$context" security); network=$(query_value "$context" type)
      path=$(query_value "$context" path); vhost=$(query_value "$context" host); service=$(query_value "$context" serviceName)
      flow=$(query_value "$context" flow); [ "$flow" = "xtls-rprx-vision-udp443" ] && flow="xtls-rprx-vision"
      [ -z "$flow" ] || [ "$flow" = "xtls-rprx-vision" ] || return 1
      if [ -n "$flow" ] && [ -n "$network" ] && [ "$network" != "tcp" ]; then
        tell_warn "flow=xtls-rprx-vision 仅支持 TCP 传输, 不支持 $network" >&2; return 1
      fi
      decoded_userinfo=$(uri_decode "$raw_userinfo"); [ -n "$decoded_userinfo" ] || return 1
      outbound=$(jq -n --arg tag "$tag" --arg server "$ctx_host" --argjson port "$ctx_port" --arg uuid "$decoded_userinfo" --arg f "$flow"         '{type:"vless",tag:$tag,server:$server,server_port:$port,uuid:$uuid,packet_encoding:"xudp"}|if $f!="" then .flow=$f else . end')
      if [ "$security" = reality ]; then
        local pbk sid_val; pbk=$(query_value "$context" pbk); sid_val=$(query_value "$context" sid)
        [ -n "$pbk" ] || { tell_warn "VLESS-Reality 缺少 pbk 参数" >&2; return 1; }
        outbound=$(jq --arg sni "$sni" --arg fp "$fingerprint" --arg pbk "$pbk" --arg sid "$sid_val"           '.tls={enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:$fp},reality:{enabled:true,public_key:$pbk,short_id:$sid}}' <<<"$outbound")
      elif [ "$security" = tls ] || [ "$security" = xtls ]; then
        outbound=$(jq --arg sni "$sni" --arg fp "$fingerprint" '.tls={enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:$fp}}' <<<"$outbound")
      fi
      outbound=$(apply_outbound_transport "$outbound" "$network" "$path" "$vhost" "$service" 0 1) || return 1 ;;
    hysteria2|hy2)
      local up_mbps down_mbps; local -a server_ports=()
      decoded_userinfo=$(uri_decode "$raw_userinfo"); [ -n "$decoded_userinfo" ] || return 1
      if [ -n "$ctx_ports" ]; then
        mapfile -t server_ports < <(parse_hy2_ports "$ctx_ports" 0) || return 1
        outbound=$(jq -n --arg tag "$tag" --arg server "$ctx_host" --arg password "$decoded_userinfo" --arg sni "$sni" --args           '{type:"hysteria2",tag:$tag,server:$server,password:$password,server_ports:$ARGS.positional,hop_interval:"30s",tls:{enabled:true,server_name:$sni,alpn:["h3"]}}' -- "${server_ports[@]}")
      else
        outbound=$(jq -n --arg tag "$tag" --arg server "$ctx_host" --argjson port "$ctx_port" --arg password "$decoded_userinfo" --arg sni "$sni"           '{type:"hysteria2",tag:$tag,server:$server,server_port:$port,password:$password,tls:{enabled:true,server_name:$sni,alpn:["h3"]}}')
        hop_range=$(query_value "$context" mport); [ -z "$hop_range" ] && hop_range=$(query_value "$context" ports)
        if [ -n "$hop_range" ]; then
          mapfile -t server_ports < <(parse_hy2_ports "$hop_range" 1) || return 1
          outbound=$(jq '.server_ports=$ARGS.positional|del(.server_port)|.hop_interval="30s"' <<<"$outbound" --args -- "${server_ports[@]}")
        fi
      fi
      obfs_pw=$(query_value "$context" obfs-password); obfs_type=$(query_value "$context" obfs); obfs_type=${obfs_type,,}
      [ "$obfs_type" = none ] && { obfs_type=""; obfs_pw=""; }
      [ -n "$obfs_pw" ] && [ -z "$obfs_type" ] && obfs_type="salamander"
      if [ -n "$obfs_type" ]; then
        [ "$obfs_type" = salamander ] || [ "$obfs_type" = gecko ] || return 1
        [ -n "$obfs_pw" ] || return 1
        outbound=$(jq --arg type "$obfs_type" --arg pw "$obfs_pw" '.obfs={type:$type,password:$pw}' <<<"$outbound")
      fi
      up_mbps=$(query_value "$context" up_mbps); down_mbps=$(query_value "$context" down_mbps)
      if [ -n "$up_mbps" ] || [ -n "$down_mbps" ]; then
        is_uint "${up_mbps:-0}" && is_uint "${down_mbps:-0}" || return 1
        [ "${up_mbps:-0}" -gt 0 ] && outbound=$(jq --argjson n "$up_mbps" '.up_mbps=$n' <<<"$outbound")
        [ "${down_mbps:-0}" -gt 0 ] && outbound=$(jq --argjson n "$down_mbps" '.down_mbps=$n' <<<"$outbound")
      fi
      disable_parrot=$(query_value "$context" disable_chrome_parrot)
      [ "$disable_parrot" = "1" ] || [ "$disable_parrot" = "true" ] && outbound=$(jq '.disable_chrome_parrot=true' <<<"$outbound")
      min_pkt=$(query_value "$context" min_packet_size); max_pkt=$(query_value "$context" max_packet_size)
      if [ -n "$min_pkt" ] || [ -n "$max_pkt" ]; then
        [ "$obfs_type" = gecko ] || return 1
        min_pkt=${min_pkt:-512}; max_pkt=${max_pkt:-1200}
        is_pos_int "$min_pkt" && is_pos_int "$max_pkt" && [ "$min_pkt" -ge 512 ] && [ "$max_pkt" -le 2048 ] && [ "$max_pkt" -ge "$min_pkt" ] || return 1
        outbound=$(jq --argjson mn "$min_pkt" --argjson mx "$max_pkt" '.obfs.min_packet_size=$mn|.obfs.max_packet_size=$mx' <<<"$outbound")
      fi ;;
    tuic)
      split_userinfo "$raw_userinfo" username password; [ -n "$username" ] || return 1
      congestion=$(query_value "$context" congestion_control); [ -n "$congestion" ] || congestion=bbr
      case "$congestion" in cubic|new_reno|bbr) ;; *) return 1 ;; esac
      udp_mode=$(query_value "$context" udp_relay_mode); [ -n "$udp_mode" ] || udp_mode=native
      case "$udp_mode" in native|quic) ;; *) return 1 ;; esac
      outbound=$(jq -n --arg tag "$tag" --arg server "$ctx_host" --argjson port "$ctx_port" --arg uuid "$username" --arg password "$password" --arg cc "$congestion" --arg sni "$sni" --arg udp_mode "$udp_mode"         '{type:"tuic",tag:$tag,server:$server,server_port:$port,uuid:$uuid,password:$password,congestion_control:$cc,udp_relay_mode:$udp_mode,tls:{enabled:true,server_name:$sni,alpn:["h3"]}}') ;;
    trojan)
      decoded_userinfo=$(uri_decode "$raw_userinfo"); [ -n "$decoded_userinfo" ] || return 1
      outbound=$(jq -n --arg tag "$tag" --arg server "$ctx_host" --argjson port "$ctx_port" --arg password "$decoded_userinfo" --arg sni "$sni" --arg fp "$fingerprint"         '{type:"trojan",tag:$tag,server:$server,server_port:$port,password:$password,tls:{enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:$fp}}}')
      outbound=$(apply_outbound_transport "$outbound" "$(query_value "$context" type)" "$(query_value "$context" path)" "$(query_value "$context" host)" "$(query_value "$context" serviceName)" 0 0) || return 1 ;;
    anytls)
      local a_meta; a_meta=$(query_value "$context" client_metadata)
      decoded_userinfo=$(uri_decode "$raw_userinfo"); [ -n "$decoded_userinfo" ] || return 1
      outbound=$(jq -n --arg tag "$tag" --arg server "$ctx_host" --argjson port "$ctx_port" --arg password "$decoded_userinfo" --arg sni "$sni" --arg fp "$fingerprint" --arg cm "$a_meta"         '{type:"anytls",tag:$tag,server:$server,server_port:$port,password:$password,tls:{enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:$fp}}}|if $cm!="" then .client_metadata=$cm else . end') ;;
    socks5|socks)
      split_userinfo "$raw_userinfo" username password
      outbound=$(jq -n --arg tag "$tag" --arg server "$ctx_host" --argjson port "$ctx_port" --arg user "$username" --arg pass "$password"         '{type:"socks",tag:$tag,server:$server,server_port:$port,version:"5"}|if $user!="" then .username=$user else . end|if $pass!="" then .password=$pass else . end') ;;
    snell)
      s_mode=$(query_value "$context" mode); [ -n "$s_mode" ] || s_mode=default
      case "$s_mode" in default|unshaped|unsafe-raw) ;; *) return 1 ;; esac
      s_ver=$(query_value "$context" version); [ -n "$s_ver" ] || s_ver=6; [ "$s_ver" = 6 ] || return 1
      decoded_userinfo=$(uri_decode "$raw_userinfo")
      [ "${#decoded_userinfo}" -ge 12 ] && [ "${#decoded_userinfo}" -le 255 ] || return 1
      outbound=$(jq -n --arg tag "$tag" --arg server "$ctx_host" --argjson port "$ctx_port" --arg psk "$decoded_userinfo" --arg mode "$s_mode"         '{type:"snell",tag:$tag,server:$server,server_port:$port,version:6,psk:$psk,mode:$mode}') ;;
    *) return 1 ;;
  esac
  if [ "$insecure" = 1 ] || [ "${insecure,,}" = true ]; then outbound=$(jq 'if .tls then .tls.insecure=true else . end' <<<"$outbound"); fi
  alpn=$(query_value "$context" alpn)
  [ -n "$alpn" ] && outbound=$(jq --arg alpn "$alpn" 'if .tls then ($alpn|split(",")|map(select(length>0))) as $a | if ($a|length)>0 then .tls.alpn=$a else . end else . end' <<<"$outbound")
  printf '%s' "$outbound"
}


# ------------------------------------------------------------------------------
# Module : 60_server_store.sh
# Layer  : Server Store
# Purpose: Server node metadata, storage, CRUD/domain transactions, rollback, and validators
# ------------------------------------------------------------------------------

server_node_meta(){ jq -r '[(.name // .tag // ""), (.kind // ""), (.tls_mode // "")] | @tsv' "$1" 2>/dev/null; }

server_node_name(){ jq -r '.name // .tag // ""' "$1" 2>/dev/null; }

server_node_kind(){ jq -r '.kind // ""' "$1" 2>/dev/null; }

server_node_tls_mode(){ jq -r '.tls_mode // ""' "$1" 2>/dev/null; }

server_acme_node_count(){
  local file count=0
  for file in "$NODE_DIR"/*.json; do
    [ -e "$file" ] || continue
    [ "$(server_node_tls_mode "$file")" = acme ] && count=$((count+1))
  done
  printf '%s' "$count"
}

select_node(){
  local index target=$1 title=${2:-选择节点} count row node_file kind port name proto
  local -a files
  [ -n "$target" ] || return 2
  while :; do
    ui_title "$title"
    count=0; files=()
    set -- "$NODE_DIR"/*.json
    [ "$#" -gt 0 ] || { tell "系统内暂无节点"; wait_key; return 1; }
    local tcp_list udp_list
    tcp_list=$(singbox_listening_ports t 2>/dev/null) || tcp_list=""
    udp_list=$(singbox_listening_ports u 2>/dev/null) || udp_list=""
    for node_file in "$@"; do
      [ -e "$node_file" ] || continue
      count=$((count+1)); files+=("$node_file")
      if ! row=$(jq -c '{kind:(.kind//"-"),port:(.port//"-"),name:(.name//"-"),proto:(.proto//"-")}' "$node_file" 2>/dev/null); then
        printf '%b%d.%b %b%s-%b配置损坏%b\n' "$BOLD$CYAN" "$count" "$PLAIN" "$BOLD$WHITE" "$(basename "$node_file")" "$BOLD$RED" "$PLAIN"
        continue
      fi
      kind=$(jq -r '.kind' <<<"$row"); port=$(jq -r '.port' <<<"$row")
      name=$(jq -r '.name' <<<"$row"); proto=$(jq -r '.proto' <<<"$row")
      local status_text color display_kind name_display
      if [ "$kind" = "shadowsocks" ]; then
        { grep -qx "$port" <<<"$tcp_list" || grep -qx "$port" <<<"$udp_list"; } && { color="$GREEN"; status_text="正常"; } || { color="$RED"; status_text="异常"; }
      elif [ "$proto" = "u" ]; then
        grep -qx "$port" <<<"$udp_list" && { color="$GREEN"; status_text="正常"; } || { color="$RED"; status_text="异常"; }
      else
        grep -qx "$port" <<<"$tcp_list" && { color="$GREEN"; status_text="正常"; } || { color="$RED"; status_text="异常"; }
      fi
      case "$kind" in
        vless-reality|vless-tls|vless-ws|vless-grpc) display_kind="VLESS" ;;
        trojan|trojan-ws|trojan-grpc) display_kind="Trojan" ;;
        hysteria2) display_kind="Hysteria2" ;;
        tuic) display_kind="TUIC" ;;
        shadowsocks) display_kind="Shadowsocks" ;;
        vmess-tls|vmess-ws|vmess-grpc|vmess-http) display_kind="VMess" ;;
        anytls) display_kind="AnyTLS" ;;
        socks) display_kind="SOCKS5" ;;
        snell) display_kind="Snell" ;;
        *) display_kind="$kind" ;;
      esac
      name_display=$(jq -rn --arg s "$name" 'if ($s|length)>20 then ($s|.[0:20])+"\u2026" else $s end')
      printf '%b%d.%b %b%s-%s-%s-%b%s%b\n' \
        "$BOLD$CYAN" "$count" "$PLAIN" "$BOLD$WHITE" "$display_kind" "$name_display" "$port" \
        "$BOLD$color" "$status_text" "$PLAIN"
    done
    [ "$count" = 0 ] && { wait_key; return 1; }
    menu_item 0 "返回"
    index=$(prompt "请选择")
    [ "$index" = 0 ] && return 1
    if is_pos_int "$index" && [ "$index" -le "$count" ]; then
      printf -v "$target" '%s' "${files[$((index-1))]}"
      return 0
    fi
    tell_warn "输入无效, 请重新选择"
    sleep 1
  done
}

server_change_domain_rollback(){
  local old_state=$1 new_domain=$2 had_new_assets=${3:-0} rc=0
  state_restore "$old_state" || rc=1
  if [ "$had_new_assets" != 1 ]; then cleanup_old_domain_assets "$new_domain" || rc=1; fi
  return "$rc"
}

server_change_domain_process_cleanup(){
  local pid=${1:-} tmp=${2:-} log_file=${3:-}
  [ -n "$pid" ] && stop_pid_graceful "$pid"
  [ -n "$tmp" ] && rm -f -- "$tmp"
  [ -n "$log_file" ] && rm -f -- "$log_file"
}

server_change_domain_transaction(){
  local new_domain=$1 old_state=$2 had_new_assets=${3:-0}
  local tmp log_file pid old_domain apply_rc=0
  old_domain=$(jq -r '.domain // ""' <<<"$old_state")

  state_set domain "$new_domain" || return 2
  tmp=$(mktemp) || { state_restore "$old_state" || tell_warn "状态回滚失败, 请手动检查"; return 2; }
  register_cleanup "$tmp"
  local tmp_dns acme_opts
  reload_net_cache
  detect_phys_stack
  acme_opts=$(acme_options "$new_domain") || { cleanup_release "$tmp"; state_restore "$old_state" || tell_warn "状态回滚失败, 请手动检查"; return 2; }
  tmp_dns=$(config_build_dns "$PHYS_STRATEGY" "direct" "" "$PHYS_STACK" "" "$PHYS_V6_KERNEL") || { cleanup_release "$tmp"; state_restore "$old_state" || tell_warn "状态回滚失败, 请手动检查"; return 2; }
  if ! jq -n --argjson p "$acme_opts" --argjson dns "$tmp_dns" --arg pstrat "$PHYS_STRATEGY" '
    {log:{level:"warn",timestamp:true},
     dns:$dns,
     outbounds:[{type:"direct",tag:"direct"}],
     route:{final:"direct",default_domain_resolver:{server:"dns-direct",strategy:$pstrat}},
     certificate_providers:[($p+{type:"acme",tag:"acme-temporary"})]}' >"$tmp" 2>/dev/null; then
    cleanup_release "$tmp"
    state_restore "$old_state" || tell_warn "状态回滚失败, 请手动检查"
    return 2
  fi
  if ! "$CORE" check -c "$tmp" >/dev/null 2>&1; then
    cleanup_release "$tmp"
    state_restore "$old_state" || tell_warn "状态回滚失败, 请手动检查"
    return 3
  fi
  log_file=$(mktemp) || {
    cleanup_release "$tmp"
    state_restore "$old_state" || tell_warn "状态回滚失败, 请手动检查"
    return 4
  }
  register_cleanup "$log_file"
  "$CORE" run -c "$tmp" >"$log_file" 2>&1 &
  pid=$!
  CERT_BG_PID=$pid
  if wait_for_certificate "$new_domain" "$pid" "$log_file"; then
    server_change_domain_process_cleanup "$pid" "$tmp" "$log_file"; unregister_cleanup "$tmp"; unregister_cleanup "$log_file"; CERT_BG_PID=""
    if apply_config; then
      if [ -n "$old_domain" ] && [ "${old_domain,,}" != "${new_domain,,}" ] && ! cleanup_old_domain_assets "$old_domain"; then
        tell_warn "旧域名证书清理失败, 但新域名已成功切换; 请稍后手动清理旧证书"
      fi
      return 0
    else
      apply_rc=$?
    fi
    server_change_domain_rollback "$old_state" "$new_domain" "$had_new_assets" || true
    [ "$apply_rc" -eq 2 ] && { apply_config_quiet || true; }
    return 5
  fi

  server_change_domain_process_cleanup "$pid" "$tmp" "$log_file"; unregister_cleanup "$tmp"; unregister_cleanup "$log_file"; CERT_BG_PID=""
  if ! server_change_domain_rollback "$old_state" "$new_domain" "$had_new_assets"; then
    return 5
  fi
  return 4
}

server_delete_node(){
  local file=$1
  [ -f "$file" ] || return 2
  rm -f -- "$file" || return 2
  apply_config || return 4
  return 0
}

server_node_rollback(){
  local file=$1 old_state=$2 need_apply=${3:-1} rc=0
  rm -f "$file" || rc=1
  state_restore "$old_state" || rc=1
  if [ "$need_apply" = 1 ]; then
    apply_config_quiet || rc=1
  else
    sync_hopping_rules || rc=1
  fi
  return "$rc"
}

server_node_wait_for_certificate(){
  local file=$1 tls_mode domain
  tls_mode=$(jq -r .tls_mode "$file" 2>/dev/null)
  [ "$tls_mode" = acme ] || return 0
  domain=$(state_get domain) || return 1
  [ -n "$domain" ] || return 1
  wait_for_certificate "$domain"
}

server_node_transaction(){
  local file=$1 content=$2 old_state apply_rc=0
  if [ -n "$CERT_PRE_STATE" ]; then
    old_state="$CERT_PRE_STATE"
  else
    old_state=$(state_snapshot) || return 2
    CERT_PRE_STATE="$old_state"
  fi
  CERT_PENDING_NODE="$file"
  CERT_PENDING_APPLIED=0
  APPLY_CONFIG_INSTALLED=0
  json_save "$file" "$content" || {
    CERT_PENDING_NODE=""; CERT_PRE_STATE=""; APPLY_CONFIG_INSTALLED=0
    state_restore "$old_state" || true
    return 2
  }
  if apply_config; then
    CERT_PENDING_APPLIED=1
    if ! server_node_wait_for_certificate "$file"; then
      CERT_PENDING_NODE=""; CERT_PENDING_APPLIED=0; CERT_PRE_STATE=""; APPLY_CONFIG_INSTALLED=0
      server_node_rollback "$file" "$old_state" 1 || return 4
      return 3
    fi
    CERT_PENDING_NODE=""; CERT_PENDING_APPLIED=0; CERT_PRE_STATE=""; APPLY_CONFIG_INSTALLED=0
    return 0
  else
    apply_rc=$?
  fi
  CERT_PENDING_NODE=""; CERT_PENDING_APPLIED=0; CERT_PRE_STATE=""; APPLY_CONFIG_INSTALLED=0
  server_node_rollback "$file" "$old_state" "$([ "$apply_rc" -eq 2 ] && echo 1 || echo 0)" || return 4
  return 1
}

save_node(){
  local file=$1 content=$2 status
  if server_node_transaction "$file" "$content"; then
    tell_ok "协议应用完成"; printf "\n"; render_share_uri "$file"
  else
    status=$?
    case $status in
      2) tell_warn "数据写入失败" ;;
      3) tell_warn "证书未成功签发, 已回滚协议与域名状态" ;;
      4) tell_warn "配置失败且回滚未完成, 请立即检查配置与服务状态" ;;
      1) tell_warn "配置应用失败, 已回滚" ;;
    esac
  fi
  wait_key
}

ss_key_length(){
  case "$1" in
    2022-blake3-aes-128-gcm) echo 16 ;;
    2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) echo 32 ;;
    *) echo 0 ;;
  esac
}

ss_generate_key(){
  local method=$1 len
  len=$(ss_key_length "$method")
  if [ "$len" -gt 0 ]; then
    openssl rand -base64 "$len" 2>/dev/null | tr -d '\n'
  else
    random_password
  fi
}

valid_uuid(){
  [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

ss_valid_key(){
  local method=$1 key=$2 need raw_len
  need=$(ss_key_length "$method"); [ "$need" -eq 0 ] && { [ -n "$key" ]; return; }
  [[ "$key" =~ ^[A-Za-z0-9+/=]+$ ]] || return 1
  printf '%s' "$key" | base64 -d >/dev/null 2>&1 || return 1
  raw_len=$(printf '%s' "$key" | base64 -d 2>/dev/null | wc -c)
  [ "$raw_len" -eq "$need" ]
}

default_listen_addr(){ kernel_ipv6_enabled && printf "::" || printf "0.0.0.0"; }

prompt_uuid(){
  local uuid
  while :; do
    uuid=$(prompt "通信 UUID (留空自动生成)" "$(random_uuid)")
    valid_uuid "$uuid" && { printf '%s' "$uuid"; return 0; }
    tell_warn "UUID 格式无效" >&2
  done
}

unique_tag(){
  local base tag index=1
  base=$(slugify "$1"); [ -n "$base" ] || base=node
  tag="$2$base"
  while [ -e "$3/$tag.json" ]; do tag="$2$base$index"; index=$((index+1)); done
  printf '%s' "$tag"
}

# ------------------------------------------------------------------------------
# Module : 61_server_builders.sh
# Layer  : Server Builders
# Purpose: Protocol node builders (VLESS, Trojan, VMess, SS, Hy2, TUIC, AnyTLS, SOCKS, Snell)
# ------------------------------------------------------------------------------

create_shadowsocks(){
  local method=${1:-2022-blake3-aes-256-gcm} name port password tag body
  ui_title "创建 Shadowsocks"
  name=$(prompt "节点名称" "Shadowsocks")
  port=$(prompt_port tu "")
  while :; do
    password=$(prompt "密码/密钥 (留空自动生成)" "$(ss_generate_key "$method")")
    [ -n "$password" ] && ss_valid_key "$method" "$password" && break
    tell_warn "密钥长度与加密方式不匹配"
  done
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --arg method "$method" --arg password "$password" --argjson port "$port" '
    {tag:$tag,name:$name,kind:"shadowsocks",port:$port,proto:"tu",hopping:"",tls_mode:"none",alpn:null,
     meta:{method:$method,password:$password},
     inbound:{type:"shadowsocks",tag:$tag,listen:$listen_addr,listen_port:$port,method:$method,password:$password,
       multiplex:{enabled:true}}}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_ws_grpc_node(){
  local proto=$1 transport=$2 label name port cred tag listen_addr body path="" service=""
  [ "$proto" = vless ] && label="VLESS" || label="Trojan"
  ui_title "创建 ${label}-${transport^^}"
  name=$(prompt "节点名称" "${label}-${transport^^}")
  setup_certificate || return
  port=$(prompt_port t "")
  if [ "$proto" = vless ]; then cred=$(prompt_uuid); else cred=$(prompt "连接密码 (留空自动生成)" "$(random_password)"); fi
  case "$transport" in
    ws) path=$(prompt "WebSocket Path" "/ws") ;;
    grpc) service=$(prompt "gRPC Service Name" "TunService") ;;
    *) return 1 ;;
  esac
  [ -n "$path" ] && [ "${path:0:1}" != "/" ] && path="/$path"
  tag=$(unique_tag "$name" in- "$NODE_DIR"); listen_addr=$(default_listen_addr)
  body=$(jq -n --arg proto "$proto" --arg tag "$tag" --arg name "$name" --arg listen "$listen_addr" --argjson port "$port"         --arg cred "$cred" --arg transport "$transport" --arg path "$path" --arg service "$service" '
   (if $proto=="vless" then {uuid:$cred} else {password:$cred} end) as $auth |
   {tag:$tag,name:$name,kind:($proto+"-"+$transport),port:$port,proto:"t",hopping:"",tls_mode:"acme",alpn:null,
    meta:($auth+{transport:$transport,path:$path,service_name:$service}),
    inbound:({type:$proto,tag:$tag,listen:$listen,listen_port:$port,users:[$auth],tls:{enabled:true},
      transport:{type:$transport}} | if $transport=="ws" then .transport.path=$path else .transport.service_name=$service end)}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_vless_transport(){ create_ws_grpc_node vless "$1"; }

create_trojan_transport(){ create_ws_grpc_node trojan "$1"; }

create_vmess(){
  local transport=${1:-tls} name port uuid tag body path service security
  ui_title "创建 VMess-${transport^^}"
  name=$(prompt "节点名称" "VMess")
  setup_certificate || return
  port=$(prompt_port t "")
  uuid=$(prompt_uuid)
  menu_item 1 "Auto"; menu_item 2 "AES-128-GCM"; menu_item 3 "ChaCha20-Poly1305"
  while :; do
    case $(prompt "加密方式" 1) in
      1) security=auto; break ;; 2) security=aes-128-gcm; break ;; 3) security=chacha20-poly1305; break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1
          ui_title "创建 VMess-${transport^^}"
         menu_item 1 "Auto"; menu_item 2 "AES-128-GCM"; menu_item 3 "ChaCha20-Poly1305" ;;
    esac
  done
  path=""; service=""
  case "$transport" in
    ws) path=$(prompt "WebSocket Path" "/ws") ;;
    grpc) service=$(prompt "gRPC Service Name" "TunService") ;;
    http) path=$(prompt "HTTP Path" "/") ;;
    tls) ;;
    *) return 1 ;;
  esac
  [ -n "$path" ] && [ "${path:0:1}" != "/" ] && path="/$path"
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --argjson port "$port" --arg uuid "$uuid" --arg security "$security" \
        --arg transport "$transport" --arg path "$path" --arg service "$service" '
   {tag:$tag,name:$name,kind:("vmess-"+$transport),port:$port,proto:"t",hopping:"",tls_mode:"acme",alpn:null,
    meta:{uuid:$uuid,security:$security,transport:$transport,path:$path,service_name:$service},
    inbound:({type:"vmess",tag:$tag,listen:$listen_addr,listen_port:$port,users:[{uuid:$uuid,alterId:0}],tls:{enabled:true},transport:{}}
      | if $transport=="ws" then .transport={type:"ws",path:$path}
        elif $transport=="grpc" then .transport={type:"grpc",service_name:$service}
        elif $transport=="http" then .transport={type:"http",path:$path}
        else del(.transport) end)}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_vless_reality(){
  local name port uuid target keypair private public short_id tag body default_sid
  ui_title "创建 VLESS-Reality"
  name=$(prompt "节点名称" "VLESS-Reality")
  port=$(prompt_port t "")
  uuid=$(prompt_uuid)
  while :; do
    target=$(sanitize_domain "$(prompt "握手目标域名" "www.microsoft.com")")
    [ -n "$target" ] || { tell_warn "域名无效"; continue; }
    probe_handshake_target "$target" && break
    prompt_yes "是否强制使用此域名" && break
  done
  keypair=$("$CORE" generate reality-keypair) || { tell_warn "密钥生成失败"; wait_key; return; }
  private=$(awk '/PrivateKey/{print $2}' <<<"$keypair")
  public=$(awk '/PublicKey/{print $2}' <<<"$keypair")
  [ -n "$private" ] && [ -n "$public" ] || { tell_warn "密钥生成失败"; wait_key; return; }
  default_sid=$(openssl rand -hex 8)
  while :; do
    short_id=$(prompt "short_id (留空自动生成 2-16位偶数十六进制)" "$default_sid")
    local sid_len=${#short_id}
    [ $((sid_len % 2)) -eq 0 ] 2>/dev/null || { tell_warn "short_id 必须为偶数长度的十六进制字符"; continue; }
    [[ $short_id =~ ^[0-9a-fA-F]{2,16}$ ]] || { tell_warn "short_id 必须为 2-16 位十六进制字符"; continue; }
    break
  done
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --argjson port "$port" --arg uuid "$uuid" \
        --arg target "$target" --arg private "$private" --arg public "$public" --arg sid "$short_id" '
   {tag:$tag,name:$name,kind:"vless-reality",port:$port,proto:"t",hopping:"",
    tls_mode:"reality",alpn:null,
    meta:{uuid:$uuid,target:$target,public_key:$public,short_id:$sid},
    inbound:{type:"vless",tag:$tag,listen:$listen_addr,listen_port:$port,
      users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],
      tls:{enabled:true,server_name:$target,
        reality:{enabled:true,private_key:$private,short_id:[$sid],
          handshake:{server:$target,server_port:443}}}}}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_vless_tls(){
  local name port uuid tag body
  ui_title "创建 VLESS-TLS"
  name=$(prompt "节点名称" "VLESS-TLS")
  setup_certificate || return
  port=$(prompt_port t "")
  uuid=$(prompt_uuid)
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --argjson port "$port" --arg uuid "$uuid" '
   {tag:$tag,name:$name,kind:"vless-tls",port:$port,proto:"t",hopping:"",
    tls_mode:"acme",alpn:null,
    meta:{uuid:$uuid},
    inbound:{type:"vless",tag:$tag,listen:$listen_addr,listen_port:$port,
      users:[{uuid:$uuid,flow:"xtls-rprx-vision"}]}}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_hysteria2(){
  local name port password hopping tag body up_mbps down_mbps obfs_type obfs_password bbr_profile
  local min_pkt max_pkt
  ui_title "创建 Hysteria2"
  name=$(prompt "节点名称" "Hysteria2")
  setup_certificate || return
  port=$(prompt_port u "")
  password=$(prompt "连接密码 (留空自动生成)" "$(random_password)")
  prompt_hy2_cc "创建 Hysteria2" 2 0 0 bbr_profile up_mbps down_mbps
  obfs_type=""; obfs_password=""; min_pkt=""; max_pkt=""
  if prompt_yes "是否配置协议混淆"; then
    menu_item 1 "Salamander"; menu_item 2 "Gecko"
    while :; do
      case $(prompt "请选择混淆算法" 2) in
        1) obfs_type="salamander"; break ;;
        2) obfs_type="gecko"; break ;;
        *) tell_warn "输入无效, 请重新选择"; sleep 1
           ui_title "创建 Hysteria2"
           menu_item 1 "Salamander"; menu_item 2 "Gecko" ;;
      esac
    done
    obfs_password=$(prompt "混淆密码 (留空与连接密码相同)" "$password")
    [ "$obfs_type" = "gecko" ] && prompt_gecko_pkt_range 512 1200 min_pkt max_pkt
  fi
  hopping=""
  if prompt_yes "是否配置并开启端口跳跃防封锁机制"; then
    local hop_rc=0
    hopping_node >/dev/null || hop_rc=$?
    if [ "$hop_rc" -eq 0 ]; then
      tell_warn "当前已有其它节点开启了跳跃规则"
    elif [ "$hop_rc" -ne 1 ]; then
      tell_warn "检测到损坏的节点配置文件, 已跳过端口跳跃配置"
    else
      while :; do
        hopping=$(prompt "设置跳跃端口范围 (例如 20000-30000, 留空跳过)")
        [ -z "$hopping" ] && break
        validate_range "$hopping" "$port" && break
      done
    fi
  fi
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --argjson port "$port" \
        --arg password "$password" --arg hopping "$hopping" \
        --argjson up "$up_mbps" --argjson down "$down_mbps" \
        --arg obfs_type "$obfs_type" --arg obfs_pw "$obfs_password" \
        --arg bbr "$bbr_profile" --arg min_pkt "$min_pkt" --arg max_pkt "$max_pkt" '
   {tag:$tag,name:$name,kind:"hysteria2",port:$port,proto:"u",hopping:$hopping,
    tls_mode:"acme",alpn:["h3"],
    meta:({password:$password, up_mbps:$up, down_mbps:$down, obfs_type:$obfs_type, obfs_password:$obfs_pw}
      | if $bbr != "" then .bbr_profile=$bbr else . end
      | if $obfs_type == "gecko" and $min_pkt != "" then .min_packet_size=($min_pkt|tonumber) else . end
      | if $obfs_type == "gecko" and $max_pkt != "" then .max_packet_size=($max_pkt|tonumber) else . end),
    inbound:({type:"hysteria2",tag:$tag,listen:$listen_addr,listen_port:$port,
      users:[{password:$password}]}
      | if $up > 0 then .up_mbps=$up else . end
      | if $down > 0 then .down_mbps=$down else . end
      | if $bbr != "" then .bbr_profile=$bbr | .ignore_client_bandwidth=true else . end
      | if $obfs_type != "" then .obfs={type:$obfs_type, password:$obfs_pw} else . end
      | if $obfs_type == "gecko" and $min_pkt != "" then .obfs.min_packet_size=($min_pkt|tonumber) else . end
      | if $obfs_type == "gecko" and $max_pkt != "" then .obfs.max_packet_size=($max_pkt|tonumber) else . end)}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_tuic(){
  local name port uuid password tag body congestion
  ui_title "创建 TUIC"
  name=$(prompt "节点名称" "TUIC")
  setup_certificate || return
  port=$(prompt_port u "")
  uuid=$(prompt_uuid)
  password=$(prompt "连接密码 (留空自动生成)" "$(random_password)")
  menu_item 1 "cubic"; menu_item 2 "New Reno"; menu_item 3 "bbr"
  while :; do
    case $(prompt "拥塞控制" 3) in
      1) congestion=cubic; break ;; 2) congestion=new_reno; break ;; 3) congestion=bbr; break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1
         ui_title "创建 TUIC"
         menu_item 1 "cubic"; menu_item 2 "New Reno"; menu_item 3 "bbr" ;;
    esac
  done
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --argjson port "$port" \
        --arg uuid "$uuid" --arg password "$password" --arg congestion "$congestion" '
   {tag:$tag,name:$name,kind:"tuic",port:$port,proto:"u",hopping:"",
    tls_mode:"acme",alpn:["h3"],
    meta:{uuid:$uuid,password:$password,congestion_control:$congestion},
    inbound:{type:"tuic",tag:$tag,listen:$listen_addr,listen_port:$port,
      users:[{uuid:$uuid,password:$password}],congestion_control:$congestion}}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_trojan(){
  local name port password tag body
  ui_title "创建 Trojan"
  name=$(prompt "节点名称" "Trojan")
  setup_certificate || return
  port=$(prompt_port t "")
  password=$(prompt "连接密码 (留空自动生成)" "$(random_password)")
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --argjson port "$port" --arg password "$password" '
   {tag:$tag,name:$name,kind:"trojan",port:$port,proto:"t",hopping:"",
    tls_mode:"acme",alpn:null,
    meta:{password:$password},
    inbound:{type:"trojan",tag:$tag,listen:$listen_addr,listen_port:$port,
      users:[{password:$password}]}}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_anytls(){
  local name port password tag body client_meta
  ui_title "创建 AnyTLS"
  name=$(prompt "节点名称" "AnyTLS")
  setup_certificate || return
  port=$(prompt_port t "")
  password=$(prompt "连接密码 (留空自动生成)" "$(random_password)")
  client_meta=$(prompt "客户端元数据 (留空则为空)" "")
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --argjson port "$port" --arg password "$password" --arg meta "$client_meta" '
   {tag:$tag,name:$name,kind:"anytls",port:$port,proto:"t",hopping:"",
    tls_mode:"acme",alpn:null,
    meta:({password:$password}
      | if $meta != "" then .client_metadata=$meta else . end),
    inbound:{type:"anytls",tag:$tag,listen:$listen_addr,listen_port:$port,
      users:[{password:$password}]}}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_socks(){
  local name username password port tag body
  ui_title "创建 SOCKS5"
  name=$(prompt "节点名称" "Socks5")
  port=$(prompt_port t "")
  username=$(prompt "鉴权账号" "admin")
  password=$(prompt "鉴权密码 (留空自动生成)" "$(random_password)")
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --argjson port "$port" \
        --arg username "$username" --arg password "$password" '
   {tag:$tag,name:$name,kind:"socks",port:$port,proto:"t",hopping:"",
    tls_mode:"none",alpn:null,
    meta:{username:$username,password:$password},
    inbound:{type:"socks",tag:$tag,listen:$listen_addr,listen_port:$port,
      users:[{username:$username,password:$password}]}}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

create_snell(){
  local name port psk mode tag body len
  ui_title "创建 Snell"
  name=$(prompt "节点名称" "Snell")
  port=$(prompt_port t "")
  while :; do
    psk=$(prompt "预共享密钥 (PSK, 12-255 字节)" "$(random_password)")
    len=${#psk}
    if [ "$len" -ge 12 ] && [ "$len" -le 255 ]; then break; fi
    tell_warn "PSK 长度必须为 12-255 字节, 当前 ${len} 字节"
  done
  menu_item 1 "Default"; menu_item 2 "Unshaped"; menu_item 3 "Unsafe Raw"
  while :; do
    case $(prompt "流量整形模式" 1) in
      1) mode="default"; break ;;
      2) mode="unshaped"; break ;;
      3) mode="unsafe-raw"; break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1
         ui_title "创建 Snell"
         menu_item 1 "Default"; menu_item 2 "Unshaped"; menu_item 3 "Unsafe Raw" ;;
    esac
  done
  tag=$(unique_tag "$name" in- "$NODE_DIR")
  local listen_addr; listen_addr=$(default_listen_addr)
  body=$(jq -n --arg tag "$tag" --arg name "$name" --arg listen_addr "$listen_addr" --argjson port "$port" \
        --arg psk "$psk" --arg mode "$mode" '
   {tag:$tag,name:$name,kind:"snell",port:$port,proto:"t",hopping:"",
    tls_mode:"none",alpn:null,
    meta:{psk:$psk,mode:$mode},
    inbound:{type:"snell",tag:$tag,listen:$listen_addr,listen_port:$port,
      version:6,psk:$psk,mode:$mode}}')
  save_node "$NODE_DIR/$tag.json" "$body"
}

# ------------------------------------------------------------------------------
# Module : 62_server_menus.sh
# Layer  : Server UI
# Purpose: Interactive server node creation, editing, domain switch, and management menus
# ------------------------------------------------------------------------------

menu_create_protocol(){
  while :; do
    ui_title "创建协议"
    menu_item 1 "VLESS"; menu_item 2 "Trojan"; menu_item 3 "Hysteria2"; menu_item 4 "TUIC"
    menu_item 5 "Shadowsocks"; menu_item 6 "VMess"; menu_item 7 "AnyTLS"; menu_item 8 "SOCKS5"; menu_item 9 "Snell"
    menu_item 0 "返回"; case $(prompt "请选择") in
      1) menu_create_vless ;; 2) menu_create_trojan ;; 3) create_hysteria2 ;;
      4) create_tuic ;; 5) menu_create_shadowsocks ;; 6) menu_create_vmess ;;
      7) create_anytls ;; 8) create_socks ;; 9) create_snell ;; 0) return ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

menu_create_vless(){
  while :; do
    ui_title "VLESS 搭配"
    menu_item 1 "Reality"; menu_item 2 "TLS"; menu_item 3 "WebSocket"; menu_item 4 "gRPC"; menu_item 0 "返回"
    case $(prompt "请选择") in
      1) create_vless_reality; return ;; 2) create_vless_tls; return ;;
      3) create_vless_transport ws; return ;; 4) create_vless_transport grpc; return ;;
      0) return ;; *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

menu_create_trojan(){
  while :; do
    ui_title "Trojan 搭配"
    menu_item 1 "TLS"; menu_item 2 "WebSocket"; menu_item 3 "gRPC"; menu_item 0 "返回"
    case $(prompt "请选择") in
      1) create_trojan; return ;; 2) create_trojan_transport ws; return ;;
      3) create_trojan_transport grpc; return ;; 0) return ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

menu_create_shadowsocks(){
  while :; do
    ui_title "Shadowsocks 加密"
    menu_item 1 "2022 · AES-128-GCM"; menu_item 2 "2022 · AES-256-GCM"
    menu_item 3 "2022 · ChaCha20-Poly1305"; menu_item 4 "AES-128-GCM"; menu_item 5 "AES-256-GCM"
    menu_item 6 "ChaCha20-IETF-Poly1305"; menu_item 7 "XChaCha20-IETF-Poly1305"; menu_item 0 "返回"
        case $(prompt "请选择") in
      1) create_shadowsocks 2022-blake3-aes-128-gcm; return ;;
      2) create_shadowsocks 2022-blake3-aes-256-gcm; return ;;
      3) create_shadowsocks 2022-blake3-chacha20-poly1305; return ;;
      4) create_shadowsocks aes-128-gcm; return ;; 5) create_shadowsocks aes-256-gcm; return ;;
      6) create_shadowsocks chacha20-ietf-poly1305; return ;; 7) create_shadowsocks xchacha20-ietf-poly1305; return ;;
      0) return ;; *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

menu_create_vmess(){
  while :; do
    ui_title "VMess 搭配"
    menu_item 1 "TLS"; menu_item 2 "WebSocket + TLS"; menu_item 3 "gRPC + TLS"; menu_item 4 "HTTP + TLS"; menu_item 0 "返回"
    case $(prompt "请选择") in
      1) create_vmess tls; return ;; 2) create_vmess ws; return ;;
      3) create_vmess grpc; return ;; 4) create_vmess http; return ;;
      0) return ;; *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

menu_delete_protocol(){
  while :; do
    local file was_acme status deleted=0
    select_node file "删除协议" || return
    local del_name; del_name=$(server_node_name "$file"); [ -n "$del_name" ] || del_name=$(basename "$file"); prompt_yes "确认删除 $del_name" || continue
    was_acme=$(server_node_tls_mode "$file") || was_acme=""
    if server_delete_node "$file"; then
      deleted=1
      tell_ok "已删除"
    else
      status=$?
      case $status in
        2) tell_warn "协议文件删除失败" ;;
        4) deleted=1; tell_warn "协议已删除, 但 sing-box 配置应用失败, 请检查服务状态" ;;
        *) tell_warn "协议删除失败, 请检查状态文件和权限" ;;
      esac
    fi
    if [ "$deleted" = 1 ] && [ "$was_acme" = "acme" ]; then
      local acme_count
      acme_count=$(server_acme_node_count)
      if [ "$acme_count" -eq 0 ] && [ -n "$(state_get domain)" ]; then
        printf "\n"
        if prompt_yes "是否连同域名和证书一起清理"; then
          state_set domain "" || true
          state_set email "" || true
          state_set challenge "http" || true
          state_set cf_token "" || true
          state_set ali_key "" || true
          state_set ali_secret "" || true
          state_set acmedns_url "" || true
          state_set acmedns_user "" || true
          state_set acmedns_pass "" || true
          state_set acmedns_sub "" || true
          find "$ACME_DIR" -mindepth 1 -delete 2>/dev/null
          tell_ok "相关配置已清理"
        fi
      fi
    fi
    wait_key
    set -- "$NODE_DIR"/*.json
    [ ! -e "$1" ] && break
  done
}

menu_server_info(){
  local file port proto status count=0 tcp_list udp_list exit_txt
  reload_net_cache
  tcp_list=$(singbox_listening_ports t); udp_list=$(singbox_listening_ports u)
  exit_txt=$(exit_label)
  ui_title "服务端信息"
  if systemctl is-active --quiet sing-box; then
    tell_ok "sing-box: 运行中 | 当前出口: ${YELLOW}${exit_txt}${PLAIN}"
  else
    tell_warn "sing-box: 未运行 | 当前出口: ${YELLOW}${exit_txt}${PLAIN}"
  fi
  for file in "$NODE_DIR"/*.json; do
    [ -e "$file" ] || continue
    count=$((count+1)); port=$(jq -r '.port // ""' "$file" 2>/dev/null) || { tell_warn "节点配置读取失败: $file"; continue; }; proto=$(jq -r '.proto // ""' "$file" 2>/dev/null) || { tell_warn "节点配置读取失败: $file"; continue; }
    if [ "$(server_node_kind "$file")" = shadowsocks ]; then
      { grep -qx "$port" <<<"$tcp_list" || grep -qx "$port" <<<"$udp_list"; } && status="${GREEN}正常监听${PLAIN}" || status="${RED}未在监听${PLAIN}"
    elif [ "$proto" = u ]; then
      grep -qx "$port" <<<"$udp_list" && status="${GREEN}正常监听${PLAIN}" || status="${RED}未在监听${PLAIN}"
    else
      grep -qx "$port" <<<"$tcp_list" && status="${GREEN}正常监听${PLAIN}" || status="${RED}未在监听${PLAIN}"
    fi
    tell ""; tell "${PURPLE}$(server_node_name "$file")${PLAIN} ${CYAN}[$(server_node_kind "$file")]${PLAIN} ${SKY}| 端口${PLAIN} ${YELLOW}${port}${PLAIN} ${status}"
    render_share_uri "$file"
  done
  [ "$count" = 0 ] && tell "\n暂无节点"
  render_certificate_status; wait_key
}

menu_change_domain(){
  local new_domain old_domain old_state file count=0 email mode had_new_assets=0 status v1 v2 v3 v4 reset_challenge=0
  ui_title "更换域名"
  old_domain=$(state_get domain || true)
  tell "当前域名: ${old_domain:-无}"; tell "绑定节点:"
  for file in "$NODE_DIR"/*.json; do
    [ -e "$file" ] || continue
    if [ "$(server_node_tls_mode "$file")" = acme ]; then tell "- $(server_node_name "$file") [$(server_node_kind "$file")]"; count=$((count+1)); fi
  done
  [ "$count" = 0 ] && { tell "当前没有绑定域名的协议节点, 请先创建需要证书的协议"; wait_key; return; }
  echo ""
  new_domain=$(sanitize_domain "$(prompt '新域名 (留空取消)')"); [ -z "$new_domain" ] && return
  old_state=$(state_snapshot) || { tell_warn "状态读取失败, 无法修改域名"; wait_key; return; }
  CERT_PRE_STATE="$old_state"
  acme_domain_assets_exist "$new_domain" && had_new_assets=1
  has_acme_support || { CERT_PRE_STATE=""; tell_warn "系统组件缺失, 无法进行自动签发"; wait_key; return; }
  if prompt_yes "同步重置验证机制"; then
    reset_challenge=1
    email=$(prompt "ACME 通知邮箱" "admin@$new_domain"); [ -n "$email" ] || { CERT_PRE_STATE=""; return; }
    prompt_acme_challenge "选择证书验证方式:" "$old_state" || { wait_key; return; }
    mode="$ACME_CHALLENGE_RESULT"
    state_set challenge "$mode" || { state_restore "$old_state" || true; CERT_PRE_STATE=""; wait_key; return; }
    state_set email "$email" || { state_restore "$old_state" || true; CERT_PRE_STATE=""; wait_key; return; }
  fi
  if [ -z "$(state_get email || true)" ]; then
    reset_challenge=1
    email=$(prompt "ACME 通知邮箱" "admin@$new_domain"); [ -n "$email" ] || { state_restore "$old_state" || true; CERT_PRE_STATE=""; return; }
    state_set email "$email" || { state_restore "$old_state" || true; CERT_PRE_STATE=""; wait_key; return; }
  fi
  if [ "$reset_challenge" = 0 ] && [ -n "$old_domain" ] && [ "${old_domain,,}" = "${new_domain,,}" ] && certificate_ready "$new_domain"; then
    CERT_PRE_STATE=""
    tell_ok "域名与验证方式未变更"
    wait_key
    return
  fi
  if ! validate_domain "$new_domain"; then
    prompt_yes "解析验证存在异常, 是否继续" || { state_restore "$old_state" || { tell_warn "状态恢复失败, 已停止域名切换"; wait_key; }; CERT_PRE_STATE=""; return; }
  fi
  if [ -n "$old_domain" ] && [ "${old_domain,,}" = "${new_domain,,}" ] && certificate_ready "$new_domain"; then
    state_set domain "$new_domain" || { state_restore "$old_state" || true; CERT_PRE_STATE=""; tell_warn "域名状态写入失败"; wait_key; return; }
    if apply_config; then
      CERT_PRE_STATE=""
      tell_ok "验证方式已更新(当前证书仍有效, 新验证方式将在下次自动续期时生效)"
      wait_key
      menu_server_info
    else
      state_restore "$old_state" || true
      CERT_PRE_STATE=""
      tell_warn "配置更新失败, 已恢复旧配置"
      wait_key
    fi
    return
  fi
  if server_change_domain_transaction "$new_domain" "$old_state" "$had_new_assets"; then
    CERT_PRE_STATE=""
    tell_ok "新域名证书已签发并完成校验"
    tell_ok "域名已正式切换为: $new_domain"
    tell_ok "所有已配置域名节点已同步使用新域名"
    wait_key
    menu_server_info
  else
    status=$?
    CERT_PRE_STATE=""
    case $status in
      2) tell_warn "新域名 ACME 配置生成失败" ;;
      3) tell_warn "新域名 ACME 配置校验失败" ;;
      4) tell_warn "证书未成功签发, 域名切换已回滚" ;;
      5) tell_warn "新域名正式切换失败, 已恢复旧配置" ;;
      *) tell_warn "域名切换失败, 已回滚" ;;
    esac
    wait_key
  fi
}

menu_server(){
  local previous
  while :; do
    ui_title "服务端管理"
    menu_item 1 "创建协议"; menu_item 2 "删除协议"; menu_item 3 "修改配置"; menu_item 4 "服务端信息"
    menu_item 5 "更换域名"; menu_item 6 "重启服务"; menu_item 7 "停止服务"; menu_item 0 "返回"
        case $(prompt "请选择") in
      1) menu_create_protocol ;; 2) menu_delete_protocol ;; 3) menu_modify_protocol ;;
      4) menu_server_info ;; 5) menu_change_domain ;;
      6)
         timeout 15 systemctl restart sing-box >/dev/null 2>&1
         sleep 1
         if ! systemctl is-failed --quiet sing-box 2>/dev/null && systemctl is-active --quiet sing-box; then
           sync_resolved_dns_route
           if sync_hopping_rules; then tell_ok "重启完成"; else tell_warn "服务已重启, 但跳跃规则同步失败"; fi
         else
           sync_resolved_dns_route
           tell_warn "sing-box 已停止"; tell_warn "重启失败"
         fi
         wait_key ;;
      7)
         previous=$(state_get exit) || { tell_warn "出口状态读取失败, 未停止服务"; wait_key; continue; }
          if [ "$previous" != direct ]; then
            prompt_yes "当前 $(exit_label) 正在接管网络, 停止服务将断开代理并恢复直连, 是否继续" || continue
          else
            prompt_yes "确认停止 sing-box 服务" || continue
          fi
         local wg_was_active=0
         if wg_cli_enabled; then
           wg_set_enabled false || { tell_warn "WireGuard 客户端停用失败, 未停止服务"; wait_key; continue; }
           wg_was_active=1
         fi
         state_set exit direct || {
           [ "$wg_was_active" = 1 ] && wg_set_enabled true || true
           tell_warn "出口状态更新失败, 未停止服务"; wait_key; continue
         }
         if timeout 15 systemctl stop sing-box 2>/dev/null; then
           local stop_tmp
           stop_tmp=$(mktemp) || {
              state_set exit "$previous" || true
              [ "$wg_was_active" = 1 ] && wg_set_enabled true || true
               timeout 15 systemctl start sing-box >/dev/null 2>&1 || true
             tell_warn "临时配置文件创建失败, 已恢复出口状态"
             wait_key; continue
           }
           register_cleanup "$stop_tmp"
           if build_config >"$stop_tmp" 2>/dev/null && [ -s "$stop_tmp" ] && json_write "$CONFIG" <"$stop_tmp"; then
             cleanup_release "$stop_tmp"
             wg_kernel_teardown_all
             tell_ok "停止完成"
              warp_registered && json_edit "$WARP_CONF" 'del(.started_at)' || true
              sync_resolved_dns_route
           else
             cleanup_release "$stop_tmp"
              state_set exit "$previous" || true
              [ "$wg_was_active" = 1 ] && wg_set_enabled true || true
               timeout 15 systemctl start sing-box >/dev/null 2>&1 || true
             tell_warn "配置同步失败, 已恢复出口状态"
           fi
         else
           state_set exit "$previous" || true
           [ "$wg_was_active" = 1 ] && wg_set_enabled true || true
           tell_warn "服务停止失败, 已恢复出口状态"
         fi
         wait_key ;;
      0) break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

protocol_set_anytls_metadata(){
  local file=$1 value=$2
  if [ -n "$value" ]; then
    json_edit "$file" '.meta.client_metadata=$v' --arg v "$value"
  else
    json_edit "$file" 'del(.meta.client_metadata)'
  fi
}

protocol_set_hysteria2_bbr(){
  local file=$1 profile=$2 up_mbps=$3 down_mbps=$4
  if [ -n "$profile" ]; then
    json_edit "$file" '
      .meta.up_mbps=0 | .meta.down_mbps=0 | .meta.bbr_profile=$b |
      del(.inbound.up_mbps,.inbound.down_mbps) |
      .inbound.bbr_profile=$b | .inbound.ignore_client_bandwidth=true
    ' --arg b "$profile"
  else
    json_edit "$file" '
      .meta.up_mbps=$up | .meta.down_mbps=$down | .meta.bbr_profile="" |
      if $up > 0 then .inbound.up_mbps=$up else del(.inbound.up_mbps) end |
      if $down > 0 then .inbound.down_mbps=$down else del(.inbound.down_mbps) end |
      del(.inbound.bbr_profile,.inbound.ignore_client_bandwidth)
    ' --argjson up "$up_mbps" --argjson down "$down_mbps"
  fi
}

protocol_set_hysteria2_obfs(){
  local file=$1 type=$2 password=$3 min_pkt=${4:-} max_pkt=${5:-}
  if [ "$type" = gecko ]; then
    json_edit "$file" \
      '.meta.obfs_type=$t | .meta.obfs_password=$p | .meta.min_packet_size=($mn|tonumber) | .meta.max_packet_size=($mx|tonumber) | .inbound.obfs={type:$t, password:$p, min_packet_size:($mn|tonumber), max_packet_size:($mx|tonumber)}' \
      --arg t "$type" --arg p "$password" --arg mn "$min_pkt" --arg mx "$max_pkt"
  elif [ -n "$type" ]; then
    json_edit "$file" \
      '.meta.obfs_type=$t | .meta.obfs_password=$p | del(.meta.min_packet_size,.meta.max_packet_size) | .inbound.obfs={type:$t, password:$p}' \
      --arg t "$type" --arg p "$password"
  else
    json_edit "$file" \
      'del(.meta.obfs_type,.meta.obfs_password,.meta.min_packet_size,.meta.max_packet_size) | del(.inbound.obfs)'
  fi
}

protocol_commit(){
  local file=$1 old_json=$2 apply_rc=0 rc=1
  if apply_config; then return 0; else apply_rc=$?; fi
  printf '%s\n' "$old_json" | json_write "$file" || rc=2
  if [ "$apply_rc" -eq 2 ]; then
    apply_config_quiet || true
    rc=2
  else
    sync_hopping_rules || rc=2
  fi
  return "$rc"
}

node_edit_or_fail(){ json_edit "$@" || { tell_warn "修改失败"; wait_key; return 1; }; }

protocol_edit_name(){
  local file=$1 value
  [ -n "$file" ] && [ -f "$file" ] || return 1
  value=$(prompt "新识别名称" "$(jq -r .name "$file" 2>/dev/null)")
  [ -n "$value" ] || return 1
  node_edit_or_fail "$file" '.name=$v' --arg v "$value"
}

protocol_edit_port(){
  local file=$1 value
  [ -n "$file" ] && [ -f "$file" ] || return 1
  value=$(prompt_port "$(jq -r .proto "$file" 2>/dev/null)" "$(jq -r .port "$file" 2>/dev/null)") || return 1
  node_edit_or_fail "$file" '.port=$v|.inbound.listen_port=$v' --argjson v "$value"
}

protocol_edit_option3(){
  local file=$1 kind=$2 value len
  [ -n "$file" ] && [ -f "$file" ] || return 1
  case $kind in
    socks)
      local old_user
      old_user=$(jq -r '.meta.username//""' "$file")
      value=$(prompt "鉴权账号" "$old_user")
      [ -n "$value" ] || return 1
      node_edit_or_fail "$file" '.meta.username=$v|.inbound.users[0].username=$v' --arg v "$value"
      ;;
    vless-reality|vless-tls|vless-ws|vless-grpc|vmess-tls|vmess-ws|vmess-grpc|vmess-http|tuic)
      local old_uuid
      old_uuid=$(jq -r '.meta.uuid//""' "$file")
      value=$(prompt "新通信 UUID (留空自动生成, 当前: $old_uuid)")
      while :; do
        [ -z "$value" ] && value=$(random_uuid) && break
        valid_uuid "$value" && break
        tell_warn "UUID 格式无效"
        value=$(prompt "新通信 UUID (留空自动生成, 当前: $old_uuid)")
      done
      node_edit_or_fail "$file" '.meta.uuid=$v|.inbound.users[0].uuid=$v' --arg v "$value"
      ;;
    snell)
      while :; do
        local old_psk
        old_psk=$(jq -r .meta.psk "$file")
        value=$(prompt "新 PSK (留空自动生成, 12-255字节, 当前: $old_psk)")
        [ -z "$value" ] && value=$(random_password)
        len=${#value}
        if [ "$len" -ge 12 ] && [ "$len" -le 255 ]; then break; fi
        tell_warn "PSK 长度必须为 12-255 字节, 当前 ${len} 字节"
      done
      node_edit_or_fail "$file" '.meta.psk=$v|.inbound.psk=$v' --arg v "$value"
      ;;
    *)
      local old_pw
      old_pw=$(jq -r '.meta.password//""' "$file")
      value=$(prompt "新连接密码 (留空自动生成, 当前: $old_pw)")
      [ -z "$value" ] && value=$(random_password)
      node_edit_or_fail "$file" '.meta.password=$v|.inbound.users[0].password=$v' --arg v "$value"
      ;;
  esac
}

prompt_hy2_cc(){
  local title=$1 def=$2 def_up=$3 def_dn=$4 ob=$5 ou=$6 od=$7 b="" u=0 d=0
  while :; do
    ui_title "$title"; tell "拥塞控制:"
    menu_item 1 "BBR Conservative"; menu_item 2 "BBR Standard"; menu_item 3 "BBR Aggressive"; menu_item 4 "Brutal(手动带宽)"
    case $(prompt "请选择拥塞控制" "$def") in
      1) b=conservative; u=0; d=0; break ;;
      2) b=standard; u=0; d=0; break ;;
      3) b=aggressive; u=0; d=0; break ;;
      4) b=""; while :; do
           u=$(prompt "上行带宽 (Mbps, 0为不限制)" "$def_up"); is_uint "$u" || { tell_warn "输入无效, 请重新输入"; continue; }
           d=$(prompt "下行带宽 (Mbps, 0为不限制)" "$def_dn"); is_uint "$d" || { tell_warn "输入无效, 请重新输入"; continue; }
           [ "$u" -gt 0 ] || [ "$d" -gt 0 ] && break
           tell_warn "Brutal 模式至少需要设置一个方向的带宽"
         done; break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
  printf -v "$ob" '%s' "$b"; printf -v "$ou" '%s' "$u"; printf -v "$od" '%s' "$d"
}

prompt_gecko_pkt_range(){
  local dmin=$1 dmax=$2 omin=$3 omax=$4 mn mx
  while :; do
    mn=$(prompt "最小包大小 (字节, 512-2048)" "$dmin")
    is_pos_int "$mn" && [ "$mn" -ge 512 ] && [ "$mn" -le 2048 ] && break
    tell_warn "最小包大小必须为 512-2048"
  done
  while :; do
    mx=$(prompt "最大包大小 (字节, 512-2048)" "$dmax")
    is_pos_int "$mx" && [ "$mx" -ge 512 ] && [ "$mx" -le 2048 ] && [ "$mx" -ge "$mn" ] && break
    tell_warn "最大包大小必须为 512-2048 且不小于最小包大小"
  done
  printf -v "$omin" '%s' "$mn"; printf -v "$omax" '%s' "$mx"
}

protocol_edit_vmess_security(){
  local file=$1 title_name=$2 current_sec default_sec security
  current_sec=$(jq -r '.meta.security//"auto"' "$file")
  case "$current_sec" in auto) default_sec=1;; aes-128-gcm) default_sec=2;; chacha20-poly1305) default_sec=3;; *) default_sec=1;; esac
  while :; do
    ui_title "$title_name"; menu_item 1 "Auto"; menu_item 2 "AES-128-GCM"; menu_item 3 "ChaCha20-Poly1305"
    case $(prompt "请选择" "$default_sec") in
      1|auto) security=auto; break;; 2|aes-128-gcm) security=aes-128-gcm; break;; 3|chacha20-poly1305) security=chacha20-poly1305; break;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
  node_edit_or_fail "$file" '.meta.security=$v' --arg v "$security"
}

protocol_edit_option4(){
  local file=$1 kind=$2 value current_hop other method current_method default_method
  local title_name; title_name=$(server_node_name "$file")
  [ -n "$file" ] && [ -f "$file" ] || return 1
  case $kind in
    shadowsocks)
      current_method=$(jq -r '.meta.method//""' "$file")
      case "$current_method" in 2022-blake3-aes-128-gcm) default_method=1;; 2022-blake3-aes-256-gcm) default_method=2;; 2022-blake3-chacha20-poly1305) default_method=3;; aes-128-gcm) default_method=4;; aes-256-gcm) default_method=5;; chacha20-ietf-poly1305) default_method=6;; xchacha20-ietf-poly1305) default_method=7;; *) default_method=2;; esac
      while :; do
        ui_title "$title_name"; menu_item 1 "2022-blake3-aes-128-gcm"; menu_item 2 "2022-blake3-aes-256-gcm"; menu_item 3 "2022-blake3-chacha20-poly1305"; menu_item 4 "aes-128-gcm"; menu_item 5 "aes-256-gcm"; menu_item 6 "chacha20-ietf-poly1305"; menu_item 7 "xchacha20-ietf-poly1305"
        case $(prompt "加密方式" "$default_method") in
          1) value=2022-blake3-aes-128-gcm; break ;; 2) value=2022-blake3-aes-256-gcm; break ;;
          3) value=2022-blake3-chacha20-poly1305; break ;; 4) value=aes-128-gcm; break ;;
          5) value=aes-256-gcm; break ;; 6) value=chacha20-ietf-poly1305; break ;; 7) value=xchacha20-ietf-poly1305; break ;;
          *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
        esac
      done
      method=$(jq -r '.meta.method//""' "$file")
      if [ "$method" != "$value" ] && [[ "$value" == 2022-* ]]; then
        local new_pw
        new_pw=$(ss_generate_key "$value") || { tell_warn "新加密方式的密钥生成失败"; wait_key; return 1; }
        node_edit_or_fail "$file" '.meta.method=$m|.inbound.method=$m|.meta.password=$p|.inbound.password=$p' --arg m "$value" --arg p "$new_pw"
      else
        node_edit_or_fail "$file" '.meta.method=$m|.inbound.method=$m' --arg m "$value"
      fi
      ;;
    vless-ws|vless-grpc|trojan-ws|trojan-grpc|vmess-tls|vmess-ws|vmess-grpc|vmess-http)
      case $kind in
        *-ws) value=$(prompt "WebSocket Path" "$(jq -r '.meta.path//"/ws"' "$file")")
              [ -n "$value" ] && [ "${value:0:1}" != "/" ] && value="/$value"
              node_edit_or_fail "$file" '.meta.path=$v|.inbound.transport.path=$v' --arg v "$value" ;;
        *-grpc) value=$(prompt "gRPC Service Name" "$(jq -r '.meta.service_name//"TunService"' "$file")"); node_edit_or_fail "$file" '.meta.service_name=$v|.inbound.transport.service_name=$v' --arg v "$value" ;;
        vmess-http) value=$(prompt "HTTP Path" "$(jq -r '.meta.path//"/"' "$file")")
              [ -n "$value" ] && [ "${value:0:1}" != "/" ] && value="/$value"
              node_edit_or_fail "$file" '.meta.path=$v|.inbound.transport.path=$v' --arg v "$value" ;;
        vmess-tls) protocol_edit_vmess_security "$file" "$title_name" ;;
      esac
      ;;
    tuic)
      value=$(prompt "连接密码" "$(jq -r '.meta.password//""' "$file")")
      [ -n "$value" ] || { tell_warn "密码不能为空"; wait_key; return 1; }
      node_edit_or_fail "$file" '.meta.password=$v|.inbound.users[0].password=$v' --arg v "$value"
      ;;
    socks)
      value=$(prompt "鉴权密码" "$(jq -r '.meta.password//""' "$file")")
      [ -n "$value" ] || return 1
      node_edit_or_fail "$file" '.meta.password=$v|.inbound.users[0].password=$v' --arg v "$value"
      ;;
    snell)
      while :; do
        ui_title "$title_name"
        menu_item 1 "Default"; menu_item 2 "Unshaped"; menu_item 3 "Unsafe Raw"
        local cur_sm def_sm; cur_sm=$(jq -r '.meta.mode//"default"' "$file"); case "$cur_sm" in default) def_sm=1;; unshaped) def_sm=2;; unsafe-raw) def_sm=3;; *) def_sm=1;; esac
        case $(prompt "流量整形模式" "$def_sm") in
          1|default) value=default; break ;; 2|unshaped) value=unshaped; break ;; 3|unsafe-raw) value=unsafe-raw; break ;;
          *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
        esac
      done
      node_edit_or_fail "$file" '.meta.mode=$v|.inbound.mode=$v' --arg v "$value"
      ;;
    anytls)
      local old_meta
      old_meta=$(jq -r '.meta.client_metadata//""' "$file")
      value=$(prompt "客户端元数据 (当前: ${old_meta:-无}, 留空清空)")
      protocol_set_anytls_metadata "$file" "$value" || { tell_warn "修改失败"; wait_key; return 1; }
      ;;
    hysteria2)
      current_hop=$(jq -r '.hopping//""' "$file")
      while :; do
        value=$(prompt "跳跃范围 (当前: ${current_hop:-未开启}, 0 关闭, 留空取消)")
        [ -n "$value" ] || return 1
        if [ "$value" = 0 ]; then value=""; break; fi
        validate_range "$value" "$(jq -r '.port//""' "$file")" || continue
        local hop_rc=0
        other=$(hopping_node) || hop_rc=$?
        if [ "$hop_rc" -eq 0 ] && [ "$other" != "$file" ]; then tell_warn "已有节点开启跳跃"; continue; fi
        if [ "$hop_rc" -gt 1 ]; then tell_warn "检测到损坏的节点配置文件, 无法开启跳跃"; continue; fi
        break
      done
      node_edit_or_fail "$file" '.hopping=$v' --arg v "$value"
      ;;
    *) return 1 ;;
  esac
}

protocol_edit_option5(){
  local file=$1 kind=$2 value bbr_profile up_mbps down_mbps current_bbr default_cc current_cc
  local title_name; title_name=$(server_node_name "$file")
  [ -n "$file" ] && [ -f "$file" ] || return 1
  case $kind in
    vless-reality)
      local old_target
      old_target=$(jq -r '.meta.target//""' "$file")
      while :; do
        value=$(sanitize_domain "$(prompt "新握手目标域名 (留空取消, 当前: $old_target)")")
        [ -n "$value" ] || return 1
        probe_handshake_target "$value" && break
        prompt_yes "检测异常, 强制加载" && break
      done
      node_edit_or_fail "$file" '.meta.target=$v|.inbound.tls.server_name=$v|.inbound.tls.reality.handshake.server=$v|.inbound.tls.reality.handshake.server_port=443' --arg v "$value"
      ;;
    vmess)
      protocol_edit_vmess_security "$file" "$title_name" ;;
    tuic)
  current_cc=$(jq -r '.meta.congestion_control//"bbr"' "$file")
  case "$current_cc" in cubic) default_cc=1;; new_reno) default_cc=2;; bbr) default_cc=3;; *) default_cc=3;; esac
  while :; do
    ui_title "$title_name"; menu_item 1 "cubic"; menu_item 2 "New Reno"; menu_item 3 "bbr"
    case $(prompt "请选择" "$default_cc") in
      1|cubic) value=cubic; break;; 2|new_reno) value=new_reno; break;; 3|bbr) value=bbr; break;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
  node_edit_or_fail "$file" '.meta.congestion_control=$v|.inbound.congestion_control=$v' --arg v "$value" ;;
    hysteria2)
      current_bbr=$(jq -r '.meta.bbr_profile//""' "$file")
      case "$current_bbr" in conservative) default_cc=1;; standard) default_cc=2;; aggressive) default_cc=3;; *) default_cc=4;; esac
      prompt_hy2_cc "$title_name" "$default_cc" "$(jq -r '.meta.up_mbps//0' "$file")" "$(jq -r '.meta.down_mbps//0' "$file")" bbr_profile up_mbps down_mbps
      protocol_set_hysteria2_bbr "$file" "$bbr_profile" "$up_mbps" "$down_mbps" || { tell_warn "修改失败"; wait_key; return 1; }
      ;;
    *) return 1 ;;
  esac
}

protocol_edit_option6(){
  local file=$1 kind=$2 value obfs_type obfs_password min_pkt max_pkt current_obfs default_obfs
  local title_name; title_name=$(server_node_name "$file")
  [ -n "$file" ] && [ -f "$file" ] || return 1
  if [ "$kind" = vless-reality ]; then
    local old_sid sid_len
    old_sid=$(jq -r '.meta.short_id//""' "$file")
    while :; do
      value=$(prompt "新 short_id (留空自动生成 2-16位偶数十六进制, 当前: $old_sid)")
      [ -z "$value" ] && value=$(openssl rand -hex 8)
      sid_len=${#value}
      if [ $((sid_len % 2)) -eq 0 ] && [[ $value =~ ^[0-9a-fA-F]{2,16}$ ]]; then break; fi
      tell_warn "short_id 必须为 2-16 位偶数长度十六进制字符"
    done
    node_edit_or_fail "$file" '.meta.short_id=$v|.inbound.tls.reality.short_id=[$v]' --arg v "$value"

  elif [ "$kind" = hysteria2 ]; then
    if prompt_yes "是否开启协议混淆" "$( [ -n "$(jq -r '.meta.obfs_type//""' "$file")" ] && printf y || printf n )"; then
      while :; do
        ui_title "$title_name"; menu_item 1 "Salamander"; menu_item 2 "Gecko"
        current_obfs=$(jq -r '.meta.obfs_type//""' "$file")
        case "$current_obfs" in salamander) default_obfs=1;; gecko) default_obfs=2;; *) default_obfs=2;; esac
        case $(prompt "请选择混淆算法 (当前: ${current_obfs:-无})" "$default_obfs") in
          1) obfs_type=salamander; break ;; 2) obfs_type=gecko; break ;; *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
        esac
      done
      obfs_password=$(prompt "混淆密码 (留空与连接密码相同)" "$(jq -r 'if (.meta.obfs_password//"")!="" then .meta.obfs_password else (.meta.password//"") end' "$file")")
      if [ "$obfs_type" = gecko ]; then
        prompt_gecko_pkt_range "$(jq -r '.meta.min_packet_size//512' "$file")" "$(jq -r '.meta.max_packet_size//1200' "$file")" min_pkt max_pkt
        protocol_set_hysteria2_obfs "$file" "$obfs_type" "$obfs_password" "$min_pkt" "$max_pkt"
      else
        protocol_set_hysteria2_obfs "$file" "$obfs_type" "$obfs_password"
      fi
    else
      protocol_set_hysteria2_obfs "$file" "" "" "" ""
    fi || { tell_warn "修改失败"; wait_key; return 1; }
  else
    return 1
  fi
}

protocol_edit_option7(){
  local file=$1 kind=$2 value
  [ -n "$file" ] && [ -f "$file" ] || return 1
  case $kind in
    shadowsocks)
      local old_pw method
      old_pw=$(jq -r '.meta.password//""' "$file")
      method=$(jq -r '.meta.method' "$file")
      while :; do
        value=$(prompt "连接密码 (留空自动生成, 当前: $old_pw)")
        if [ -z "$value" ]; then value=$(ss_generate_key "$method"); break; fi
        ss_valid_key "$method" "$value" && break
        tell_warn "密钥长度与加密方式不匹配"
      done
      node_edit_or_fail "$file" '.meta.password=$v|.inbound.password=$v' --arg v "$value" ;;
    *) return 1 ;;
  esac
}

menu_modify_protocol(){
  local choice kind name old_json file
  select_node file "修改配置" || return
  while :; do
    [ -n "$file" ] && [ -f "$file" ] || { tell_warn "节点文件不存在, 无法修改"; wait_key; return 1; }
    kind=$(jq -er '.kind // empty' "$file" 2>/dev/null) || { tell_warn "节点配置读取失败"; wait_key; return 1; }
    name=$(jq -er '.name // .tag // empty' "$file" 2>/dev/null) || { tell_warn "节点名称读取失败"; wait_key; return 1; }
    ui_title "$name"
    menu_item 1 "节点名称"; menu_item 2 "监听端口"
    case $kind in
      shadowsocks) menu_item 3 "加密方式"; menu_item 4 "连接密码" ;;
      vless-reality) menu_item 3 "通信 UUID"; menu_item 4 "握手目标域名"; menu_item 5 "short_id" ;;
      vless-tls) menu_item 3 "通信 UUID" ;;
      vless-ws) menu_item 3 "通信 UUID"; menu_item 4 "WebSocket Path" ;;
      vless-grpc) menu_item 3 "通信 UUID"; menu_item 4 "gRPC Service Name" ;;
      vmess-tls) menu_item 3 "通信 UUID"; menu_item 4 "加密方式" ;;
      vmess-ws) menu_item 3 "通信 UUID"; menu_item 4 "WebSocket Path"; menu_item 5 "加密方式" ;;
      vmess-grpc) menu_item 3 "通信 UUID"; menu_item 4 "gRPC Service Name"; menu_item 5 "加密方式" ;;
      vmess-http) menu_item 3 "通信 UUID"; menu_item 4 "HTTP Path"; menu_item 5 "加密方式" ;;
      trojan) menu_item 3 "连接密码" ;;
      trojan-ws) menu_item 3 "连接密码"; menu_item 4 "WebSocket Path" ;;
      trojan-grpc) menu_item 3 "连接密码"; menu_item 4 "gRPC Service Name" ;;
      tuic) menu_item 3 "通信 UUID"; menu_item 4 "连接密码"; menu_item 5 "拥塞控制" ;;
      socks) menu_item 3 "鉴权账号"; menu_item 4 "鉴权密码" ;;
      snell) menu_item 3 "预共享密钥"; menu_item 4 "流量整形模式" ;;
      anytls) menu_item 3 "连接密码"; menu_item 4 "客户端元数据" ;;
      hysteria2) menu_item 3 "连接密码"; menu_item 4 "端口跳跃机制"; menu_item 5 "拥塞控制"; menu_item 6 "混淆设置" ;;
      *) menu_item 3 "连接密码" ;;
    esac
    menu_item 0 "返回"
    choice=$(prompt "请选择")
    [ "$choice" = 0 ] && return
    local skip_reload=0
    old_json=$(cat "$file") || { tell_warn "节点文件读取失败"; wait_key; return 1; }
    case "$kind:$choice" in
      *:1) protocol_edit_name "$file" || continue; skip_reload=1 ;;
      *:2) protocol_edit_port "$file" || continue ;;
      shadowsocks:3) protocol_edit_option4 "$file" "$kind" || continue ;;
      shadowsocks:4) protocol_edit_option7 "$file" "$kind" || continue ;;
      *:3) protocol_edit_option3 "$file" "$kind" || continue ;;
      vless-reality:4) protocol_edit_option5 "$file" "$kind" || continue ;;
      vless-reality:5) protocol_edit_option6 "$file" "$kind" || continue ;;
      vless-ws:4|vless-grpc:4|vmess-tls:4|vmess-ws:4|vmess-grpc:4|vmess-http:4|trojan-ws:4|trojan-grpc:4) protocol_edit_option4 "$file" "$kind" || continue; [ "$kind" = vmess-tls ] && skip_reload=1 ;;
      vmess-ws:5|vmess-grpc:5|vmess-http:5) protocol_edit_option5 "$file" vmess || continue; skip_reload=1 ;;
      tuic:4|socks:4|snell:4|anytls:4|hysteria2:4) protocol_edit_option4 "$file" "$kind" || continue; [ "$kind" = anytls ] && skip_reload=1 ;;
      tuic:5|hysteria2:5) protocol_edit_option5 "$file" "$kind" || continue ;;
      hysteria2:6) protocol_edit_option6 "$file" "$kind" || continue ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1; continue ;;
    esac
    if [ "$skip_reload" = 1 ]; then
      tell_ok "修改完成"; printf "\n"; render_share_uri "$file"
    elif protocol_commit "$file" "$old_json"; then
      tell_ok "修改完成"; printf "\n"; render_share_uri "$file"
    else
      tell_warn "配置冲突或校验失败, 已回滚"
    fi
    wait_key
  done
}

# ------------------------------------------------------------------------------
# Module : 70_client.sh
# Layer  : Client Domain
# Purpose: Client outbound peer store, latency/exit-IP inspection, and client menus
# ------------------------------------------------------------------------------

client_peer_tag(){ jq -r '.tag // ""' "$1" 2>/dev/null; }

client_peer_name(){ jq -r '.name // .tag // ""' "$1" 2>/dev/null; }

client_peer_server(){ jq -r '.outbound.server // ""' "$1" 2>/dev/null; }

peer_delete_apply(){
  local file=$1 current tag rc=0
  [ -f "$file" ] || return 2
  current=$(state_get exit) || return 2
  tag=$(client_peer_tag "$file"); [ -n "$tag" ] || tag=$(basename "$file" .json)
  if [ "$tag" = "$current" ]; then
    state_set exit direct || return 3
  fi
  rm -f -- "$file" || rc=2
  if [ "$tag" = "$current" ]; then
    apply_config || { [ "$rc" -ne 0 ] && return 6; return 1; }
    [ "$rc" -ne 0 ] && return 5
  fi
  return "$rc"
}

peer_select_transaction(){
  local file=$1 tag target_name previous wg_was_active=0 apply_rc=0 restore_rc=0
  tag=$(client_peer_tag "$file"); target_name=$(client_peer_name "$file"); previous=$(state_get exit) || return 1
  [ -n "$tag" ] || { tell_warn "节点配置已损坏, 请先删除"; return 4; }
  if [ "$previous" = warp ]; then
    prompt_yes "当前 WARP 正在接管网络.
选择 ${target_name} 后, 网络出口将切换至 ${target_name}, 并停止 WARP.
是否切换" || return 3
  fi
  if wg_cli_enabled; then
    prompt_yes "当前 WireGuard 客户端正在接管网络.
启动 ${target_name} 后, 网络出口将切换至 ${target_name}.
是否切换" || return 3
    wg_set_enabled false || return 1
    wg_was_active=1
  fi
  state_set exit "$tag" || { [ "$wg_was_active" = 1 ] && wg_set_enabled true || true; return 1; }
  if apply_config; then
    [ "$previous" = warp ] && warp_registered && { json_edit "$WARP_CONF" 'del(.started_at)' || true; }
    tell_ok "已接管: $target_name"
    return 0
  else
    apply_rc=$?
  fi
  state_set exit "$previous" || { tell_warn "出口状态恢复失败, 请手动检查"; restore_rc=2; }
  if [ "$wg_was_active" = 1 ]; then
    wg_set_enabled true || { tell_warn "WireGuard 状态恢复失败, 请手动检查"; restore_rc=2; }
  fi
  [ "$apply_rc" -eq 2 ] && restore_rc=2
  return "$([ "$restore_rc" -ne 0 ] && echo 2 || echo 1)"
}

peer_stop_transaction(){
  local previous wg_was_active=0 apply_rc=0 restore_rc=0
  previous=$(state_get exit) || return 1
  if [ "$previous" = direct ] && ! wg_cli_enabled; then return 0; fi
  if wg_cli_enabled; then
    wg_set_enabled false || return 1
    wg_was_active=1
  fi
  state_set exit direct || { [ "$wg_was_active" = 1 ] && wg_set_enabled true || true; return 1; }
  if apply_config; then
    [ "$previous" = warp ] && warp_registered && { json_edit "$WARP_CONF" 'del(.started_at)' || true; }
    return 0
  else
    apply_rc=$?
  fi
  state_set exit "$previous" || { tell_warn "出口状态恢复失败, 请手动检查"; restore_rc=2; }
  if [ "$wg_was_active" = 1 ]; then wg_set_enabled true || { tell_warn "WireGuard 状态恢复失败, 请手动检查"; restore_rc=2; }; fi
  [ "$apply_rc" -eq 2 ] && restore_rc=2
  return "$([ "$restore_rc" -ne 0 ] && echo 2 || echo 1)"
}

peer_add(){
  local name uri tag outbound probe ip resolved_hosts local_ipv4 local_ipv6 server
  reload_net_cache
  ui_title "添加节点"
  name=$(prompt "识别名称" "RemoteNode"); [ -n "$name" ] || return
  uri=$(prompt "节点链接"); [ -n "$uri" ] || return
  local uri_context
  uri_context=$(parse_uri "$uri") || { tell_warn "节点链接格式无效"; wait_key; return; }
  tag=$(unique_tag "$name" out- "$PEER_DIR")
  outbound=$(uri_to_outbound "$tag" "$uri_context") || { tell_warn "无法解析"; wait_key; return; }
  server=$(jq -r '.server // empty' <<<"$outbound")
  [ -n "$server" ] || { tell_warn "无法从节点链接提取服务器地址"; wait_key; return; }
  local server_l; server_l=$(normalize_ip "$(trim_host "$server")")
  case "$server_l" in 127.*|localhost|localhost.|::1|0:0:0:0:0:0:0:1|::|::0|0:0:0:0:0:0:0:0|0.0.0.0|::ffff:127.*|::ffff:7f00:*)
    tell_warn "禁止自环接入"; wait_key; return ;;
  esac
  local_ipv4=$(ip -4 -o addr show 2>/dev/null | awk '{sub(/\/.*/,"",$4); print $4}')
  local_ipv6=$(ip -6 -o addr show 2>/dev/null | awk '{sub(/\/.*/,"",$4); print tolower($4)}')
  resolved_hosts=$(resolve_addresses "$server")
  local ip_l net_v6_l
  net_v6_l=$(normalize_ip "$(trim_host "$NET_IPV6")")
  for ip in $resolved_hosts; do
    ip_l=$(normalize_ip "$(trim_host "$ip")")
    case "$ip_l" in 127.*|::1|0:0:0:0:0:0:0:1|::|::0|0:0:0:0:0:0:0:0|0.0.0.0|::ffff:127.*|::ffff:7f00:*)
      tell_warn "禁止自环接入"; wait_key; return ;;
    esac
    if grep -Fqx "$ip_l" <<<"$local_ipv4" || grep -Fqx "$ip_l" <<<"$local_ipv6"; then tell_warn "禁止自环接入"; wait_key; return; fi
    [ -n "$NET_IPV4" ] && [ "$ip_l" = "$NET_IPV4" ] && { tell_warn "禁止自环接入(本机公网 IPv4)"; wait_key; return; }
    [ -n "$net_v6_l" ] && [ "$ip_l" = "$net_v6_l" ] && { tell_warn "禁止自环接入(本机公网 IPv6)"; wait_key; return; }
  done
  probe=$(mktemp) || { tell_warn "无法创建临时文件"; wait_key; return; }
  register_cleanup "$probe"
  if ! jq -n --argjson ob "$outbound" '{log:{level:"error"},dns:{servers:[{type:"udp",tag:"probe-dns",server:"1.1.1.1"}]},outbounds:[$ob,{type:"direct",tag:"direct"}],route:{final:"direct",default_domain_resolver:"probe-dns"}}' >"$probe"; then
    tell_warn "探测配置生成失败"
  elif "$CORE" check -c "$probe" >/dev/null 2>&1; then
    if ! json_save "$PEER_DIR/$tag.json" "$(jq -n --arg tag "$tag" --arg name "$name" --arg uri "$uri" --argjson ob "$outbound" '{tag:$tag,name:$name,uri:$uri,outbound:$ob}')"; then
      tell_warn "节点保存失败"
    else
      tell_ok "节点挂载完成: $name"
    fi
  else
    tell_warn "校验拦截:"; "$CORE" check -c "$probe" 2>&1 | sed 's/^/    /' | head -3 >&2
  fi
  cleanup_release "$probe"; wait_key
}

probe_peer_latency(){
  local file=$1 result=$2 latency_file=${3:-} server
  server=$(client_peer_server "$file") || { echo fail >"$result"; return; }
  [ -n "$server" ] || { echo fail >"$result"; return; }
  probe_target_latency "$server" "$result" "$latency_file"
}

list_peers(){
  local current i title=${1:-节点选择}
  current=$(state_get exit) || { tell_warn "出口状态读取失败"; wait_key; return 1; }
  local -a peer_tags=() peer_types=() peer_names=() peer_ports=() test_pids=()
  PEER_FILES_CACHE=()
  PEER_LIST_CACHE=""
  set -- "$PEER_DIR"/*.json
  [ "$#" -gt 0 ] || { ui_title "$title"; tell "暂无外部节点"; return 2; }
  ui_title "$title"
  tell "${DIM}正在检测节点延迟...${PLAIN}"
  local tmp_dir; tmp_dir=$(mktemp -d) || { tell_warn "无法创建临时目录"; wait_key; return 1; }
  register_cleanup "$tmp_dir"
  local idx=0 row file tag type name port line pid
  for file in "$@"; do
    [ -e "$file" ] || continue
    idx=$((idx+1))
    PEER_FILES_CACHE[$((idx-1))]="$file"
    if ! row=$(jq -c '{tag:(.tag//"-"),type:(.outbound.type//"-"),name:(.name//"-"),port:(.outbound.server_port // (if .outbound.server_ports then (.outbound.server_ports[0]|gsub(":";"-")) else null end) // "-")}' "$file" 2>/dev/null); then
      peer_tags[$((idx-1))]=""
      peer_types[$((idx-1))]="corrupt"
      peer_names[$((idx-1))]="$(basename "$file")"
      peer_ports[$((idx-1))]="-"
      continue
    fi
    tag=$(jq -r '.tag' <<<"$row"); type=$(jq -r '.type' <<<"$row"); name=$(jq -r '.name' <<<"$row"); port=$(jq -r '.port' <<<"$row")
    peer_tags[$((idx-1))]="$tag"; peer_types[$((idx-1))]="$type"; peer_names[$((idx-1))]="$name"; peer_ports[$((idx-1))]="$port"
    ( probe_peer_latency "$file" "$tmp_dir/res_$idx" "$tmp_dir/lat_$idx" ) 2>/dev/null &
    pid=$!
    test_pids+=("$pid")
    register_pid "$pid"
  done
  for pid in "${test_pids[@]}"; do
    wait "$pid" 2>/dev/null || true
    unregister_pid "$pid"
  done
  for i in $(seq 1 "$idx"); do
    local t="${peer_types[$((i-1))]}" n="${peer_names[$((i-1))]}" p="${peer_ports[$((i-1))]}"
    if [ "$t" = "corrupt" ]; then
      printf -v line '%b%d.%b %b%s-%b配置损坏%b' "$BOLD$CYAN" "$i" "$PLAIN" "$BOLD$WHITE" "$n" "$BOLD$RED" "$PLAIN"
      PEER_LIST_CACHE+="${line}"$'\n'
      continue
    fi
    local display_type name_display ms color status_text current_text=""
    case "$t" in
      vless) display_type="VLESS" ;; trojan) display_type="Trojan" ;; hysteria2) display_type="Hysteria2" ;;
      tuic) display_type="TUIC" ;; shadowsocks) display_type="Shadowsocks" ;; vmess) display_type="VMess" ;;
      anytls) display_type="AnyTLS" ;; socks) display_type="SOCKS5" ;; snell) display_type="Snell" ;; *) display_type="$t" ;;
    esac
    name_display=$(jq -rn --arg s "$n" 'if ($s|length)>20 then ($s|.[0:20])+"\u2026" else $s end')
    ms=$(cat "$tmp_dir/lat_$i" 2>/dev/null)
    if [ "$(cat "$tmp_dir/res_$i" 2>/dev/null)" = ok ] && [[ "$ms" =~ ^[0-9]+$ ]]; then
      if [ "$ms" -lt 100 ]; then color="$GREEN"; elif [ "$ms" -lt 150 ]; then color="$YELLOW"; else color="$BROWN"; fi
      status_text="${ms} ms"
    else
      color="$RED"; status_text="超时"
    fi
    [ "$title" != "删除节点" ] && [ "${peer_tags[$((i-1))]}" = "$current" ] && current_text=" <=当前"
    printf -v line '%b%d.%b %b%s-%s-%s-%b%s%b%s' "$BOLD$CYAN" "$i" "$PLAIN" "$BOLD$WHITE" "$display_type" "$name_display" "$p" "$BOLD$color" "$status_text" "$PLAIN" "$current_text"
    PEER_LIST_CACHE+="${line}"$'\n'
  done
  PEER_LIST_CACHE="${PEER_LIST_CACHE%$'\n'}"
  cleanup_release "$tmp_dir"
  return 0
}

select_peer(){
  local title=${1:-节点选择} target=$2 reuse=${3:-0} index list_rc=0
  [ -n "$target" ] || return 2
  if [ "$reuse" != 1 ] || [ "${#PEER_FILES_CACHE[@]}" -eq 0 ]; then
    list_peers "$title"; list_rc=$?
    if [ "$list_rc" -eq 2 ]; then wait_key; return 1; fi
    [ "$list_rc" -eq 0 ] || return 1
  fi
  while :; do
    ui_title "$title"
    printf '\n%s\n' "$PEER_LIST_CACHE"
    menu_item 0 "返回"
    index=$(prompt "请选择 (回车刷新)")
    if [ -z "$index" ]; then
      list_peers "$title"; list_rc=$?
      if [ "$list_rc" -eq 2 ]; then wait_key; return 1; fi
      [ "$list_rc" -eq 0 ] || return 1
      continue
    fi
    [ "$index" = 0 ] && return 1
    if is_pos_int "$index" && [ "$index" -le "${#PEER_FILES_CACHE[@]}" ]; then
      printf -v "$target" '%s' "${PEER_FILES_CACHE[$((index-1))]}"
      return 0
    fi
    tell_warn "输入无效, 请重新选择"; sleep 1
  done
}

peer_select(){
  local file _rc=0
  select_peer "接管/选择节点" file || return
  peer_select_transaction "$file" || _rc=$?
  [ "$_rc" -eq 3 ] && return 0
  if [ "$_rc" -ne 0 ] && [ "$_rc" -ne 4 ]; then
    tell_warn "切换失败, 已回滚"
  fi
  wait_key
}

peer_delete(){
  local reuse=0
  while :; do
    local file status
    select_peer "删除节点" file "$reuse" || return
    local p_name; p_name=$(client_peer_name "$file"); [ -n "$p_name" ] || p_name=$(basename "$file"); if ! prompt_yes "确认删除 $p_name"; then
      reuse=1
      continue
    fi
    reuse=0
    if peer_delete_apply "$file"; then
      tell_ok "节点删除完成"
    else
      status=$?
      case $status in
        2) tell_warn "节点文件删除失败" ;;
        3) tell_warn "切换直连失败, 节点未删除" ;;
        5) tell_warn "节点文件删除失败, 出口已切直连并同步运行配置" ;;
        6) tell_warn "节点文件删除失败, 出口已切直连但运行配置应用失败" ;;
        *) tell_warn "节点已删除, 但 sing-box 配置应用失败, 请检查服务状态" ;;
      esac
    fi
    wait_key
    set -- "$PEER_DIR"/*.json
    [ ! -e "$1" ] && break
  done
}

peer_stop(){
  ui_clear
  if peer_stop_transaction; then tell_ok "直连恢复完成"; else tell_warn "恢复直连失败, 已回滚"; fi
  wait_key
}

exit_label(){
  local selected; selected=$(state_get exit) || { echo "状态异常"; return 1; }
  case $selected in
    direct) echo "直连" ;;
    wireguard) echo "WireGuard 专线" ;;
    warp) echo "WARP" ;;
    *) [ -f "$PEER_DIR/$selected.json" ] && jq -er '.name // empty' "$PEER_DIR/$selected.json" 2>/dev/null || echo "$selected" ;;
  esac
}

get_ip_info(){
  local mode=$1 res ip country asn name org w
  case "$mode" in 4|6) ;; *) return 2 ;; esac
  res=$(curl -sS --noproxy '*' -"$mode" --connect-timeout 3 -m 4 https://ipwho.is/ 2>/dev/null) || res=""
  ip=$(jq -r 'select(.success != false) | .ip // empty' <<<"$res" 2>/dev/null)
  if [ -n "$ip" ]; then
    country=$(jq -r '.country // empty' <<<"$res" 2>/dev/null)
    asn=$(jq -r '.connection.asn // empty' <<<"$res" 2>/dev/null); [ -n "$asn" ] && asn="AS$asn"
    name=$(jq -r '.connection.org // empty' <<<"$res" 2>/dev/null)
    printf '%s\t%s\t%s\t%s\n' "$ip" "$country" "$asn" "$name"; return 0
  fi
  res=$(curl -sS --noproxy '*' -"$mode" --connect-timeout 3 -m 4 https://api.ip.sb/geoip 2>/dev/null) || res=""
  ip=$(jq -r '.ip // empty' <<<"$res" 2>/dev/null)
  if [ -n "$ip" ]; then
    country=$(jq -r '.country // empty' <<<"$res" 2>/dev/null)
    asn=$(jq -r '.asn // empty' <<<"$res" 2>/dev/null); [ -n "$asn" ] && asn="AS$asn"
    name=$(jq -r '.organization // .isp // empty' <<<"$res" 2>/dev/null)
    printf '%s\t%s\t%s\t%s\n' "$ip" "$country" "$asn" "$name"; return 0
  fi
  res=$(curl -sS --noproxy '*' -"$mode" --connect-timeout 3 -m 4 https://ipinfo.io/json 2>/dev/null) || res=""
  ip=$(jq -r '.ip // empty' <<<"$res" 2>/dev/null)
  if [ -n "$ip" ]; then
    country=$(jq -r '.country // empty' <<<"$res" 2>/dev/null)
    org=$(jq -r '.org // empty' <<<"$res" 2>/dev/null)
    asn=${org%% *}; [[ "$asn" == AS* ]] || asn=""
    name=${org#"$asn"}; name=${name# }
    printf '%s\t%s\t%s\t%s\n' "$ip" "$country" "$asn" "$name"; return 0
  fi
  res=$(warp_trace "$mode" 2>/dev/null) || return 1
  ip=$(cut -f1 <<<"$res"); country=$(cut -f2 <<<"$res"); w=$(cut -f4 <<<"$res")
  [ -n "$ip" ] || return 1
  if [ "$w" = on ] || [ "$w" = plus ]; then name="Cloudflare WARP"; asn="AS13335"; else name="未知"; asn=""; fi
  printf '%s\t%s\t%s\t%s\n' "$ip" "$country" "$asn" "$name"
}

fetch_client_ip_pair(){
  (
    local tmp4="" tmp6="" p4="" p6=""
    trap 'kill_tree "$p4"; kill_tree "$p6"; rm -f "$tmp4" "$tmp6"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    tmp4=$(mktemp) || exit 1; tmp6=$(mktemp) || exit 1
    get_ip_info 4 >"$tmp4" 2>/dev/null & p4=$!
    get_ip_info 6 >"$tmp6" 2>/dev/null & p6=$!
    wait "$p4" "$p6" 2>/dev/null || true
    printf '%s\n%s\n' "$(cat "$tmp4" 2>/dev/null)" "$(cat "$tmp6" 2>/dev/null)"
  )
}

render_client_ip_status(){
  local pair info4 info6 ip country asn name
  pair=$(fetch_client_ip_pair)
  info4=$(sed -n '1p' <<<"$pair")
  info6=$(sed -n '2p' <<<"$pair")
  if [ -n "$info4" ]; then
    IFS=$'\t' read -r ip country asn name <<<"$info4"
    tell "IPv4: ${GREEN}${ip}${PLAIN} | 地区: ${YELLOW}${country}${PLAIN}"
    tell "所属: ${CYAN}${name}${PLAIN} | ASN: ${PURPLE}${asn}${PLAIN}"
  else tell "IPv4: ${RED}无或不可用${PLAIN}"; fi
  if [ -n "$info6" ]; then
    IFS=$'\t' read -r ip country asn name <<<"$info6"
    tell "IPv6: ${GREEN}${ip}${PLAIN} | 地区: ${YELLOW}${country}${PLAIN}"
    tell "所属: ${CYAN}${name}${PLAIN} | ASN: ${PURPLE}${asn}${PLAIN}"
  else tell "IPv6: ${RED}无或不可用${PLAIN}"; fi
}

menu_client_status(){
  ui_title "客户端状态"
  local exit_node proxy_name="直连" protocol="" ip_block
  exit_node=$(state_get exit) || { tell_warn "出口状态读取失败"; wait_key; return 1; }
  if [ "$exit_node" = "wireguard" ]; then
    proxy_name="WireGuard"
  elif [ "$exit_node" = "warp" ]; then
    proxy_name="WARP"
  elif [ "$exit_node" != "direct" ] && [ -f "$PEER_DIR/$exit_node.json" ]; then
    proxy_name=$(client_peer_name "$PEER_DIR/$exit_node.json")
    [ -n "$proxy_name" ] || proxy_name="$exit_node"
    protocol=$(jq -r '.outbound.type // ""' "$PEER_DIR/$exit_node.json" 2>/dev/null)
    case "$protocol" in
      vless) protocol="VLESS" ;; vmess) protocol="VMess" ;; hysteria2) protocol="Hysteria2" ;;
      tuic) protocol="TUIC" ;; trojan) protocol="Trojan" ;; shadowsocks) protocol="Shadowsocks" ;;
      socks) protocol="SOCKS5" ;; anytls) protocol="AnyTLS" ;; snell) protocol="Snell" ;;
      *) protocol="${protocol:-未知}" ;;
    esac
    proxy_name="$proxy_name $protocol"
  fi
  tell "网络接管: ${YELLOW}${proxy_name}${PLAIN}"; tell ""
  tell "${DIM}正在检测出口 IP...${PLAIN}"
  ip_block=$(render_client_ip_status)
  ui_title "客户端状态"
  tell "网络接管: ${YELLOW}${proxy_name}${PLAIN}"; tell ""
  [ -n "$ip_block" ] && printf '%s\n' "$ip_block"
  wait_key
}

menu_client(){
  while :; do
    ui_title "客户端管理"
    tell "当前出口: ${YELLOW}$(exit_label)${PLAIN}"; tell ""
    menu_item 1 "添加节点"; menu_item 2 "节点选择"; menu_item 3 "删除节点"; menu_item 4 "停止代理"; menu_item 5 "客户端状态"; menu_item 0 "返回"
        case $(prompt "请选择") in
      1) peer_add ;; 2) peer_select ;; 3) peer_delete ;; 4) peer_stop ;; 5) menu_client_status ;;
      0) break ;; *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}


# ------------------------------------------------------------------------------
# Module : 80_wg_kernel.sh
# Layer  : WG Kernel
# Purpose: Kernel WireGuard interface management and Linux policy-routing / fwmark engine
# ------------------------------------------------------------------------------

wg_kernel_supported(){
  command -v wg >/dev/null 2>&1 || return 1
  if ! ip link add dev sbmwgtest type wireguard >/dev/null 2>&1; then
    modprobe wireguard >/dev/null 2>&1 || true
    ip link add dev sbmwgtest type wireguard >/dev/null 2>&1 || return 1
  fi
  ip link del dev sbmwgtest >/dev/null 2>&1 || true
  return 0
}

wg_kernel_clear_rules_family(){
  local fam=$1 pref
  for pref in 100 105 108 110 120 130 200; do
    while ip -"$fam" rule del pref "$pref" 2>/dev/null; do :; done
  done
  ip -"$fam" route flush table "$WG_TABLE_CLI" 2>/dev/null || true
  ip -"$fam" route flush table "$WG_TABLE_WARP" 2>/dev/null || true
}

wg_tc_clear_warp_ipv6(){
  local dev
  for dev in $(ip -o link show 2>/dev/null | awk -F': ' '{sub(/@.*/,"",$2); print $2}'); do
    [ "$dev" = "lo" ] && continue
    is_managed_virtual_iface "$dev" && continue
    tc filter del dev "$dev" egress pref 51821 2>/dev/null || true
    tc filter del dev "$dev" ingress pref 51821 2>/dev/null || true
  done
}

wg_kernel_clear_routing(){
  wg_kernel_clear_rules_family 4
  wg_kernel_clear_rules_family 6
  wg_tc_clear_warp_ipv6
  nft delete table inet "$WG_NFT_TABLE" 2>/dev/null || true
}

wg_kernel_iface_down(){
  local iface=$1
  ip link show "$iface" >/dev/null 2>&1 && ip link del dev "$iface" 2>/dev/null || true
}

wg_kernel_teardown_all(){
  wg_kernel_clear_routing
  wg_kernel_iface_down "$WG_SRV_IF"
  wg_kernel_iface_down "$WG_CLI_IF"
  wg_kernel_iface_down "$WARP_IF"
}

_wg_cli_probe_tunnel(){
  local peer4=$1 peer6=$2
  if [ -n "$peer4" ] && ping -4 -I "$WG_CLI_IF" -c 1 -W 1 "$peer4" >/dev/null 2>&1; then
    return 0
  fi
  if [ -n "$peer6" ] && ping -6 -I "$WG_CLI_IF" -c 1 -W 1 "$peer6" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

_wg_cli_wait_handshake(){
  local peer4=$1 peer6=$2 hs="" i
  _wg_cli_probe_tunnel "$peer4" "$peer6" || true
  for i in 1 2 3 4 5 6 7 8 9 10; do
    hs=$(wg show "$WG_CLI_IF" latest-handshakes 2>/dev/null | awk 'NR==1{print $2+0}')
    [ "${hs:-0}" -gt 0 ] && return 0
    sleep 0.2
  done
  return 1
}

wg_extract_ep_ip(){
  sed -E 's/^\[([^]]+)\]:[0-9]+$/\1/; t; s/:[0-9]+$//' <<<"$1"
}

wg_cli_failover_ep(){
  [ -f "$WG_CLI_CONF" ] && ip link show "$WG_CLI_IF" >/dev/null 2>&1 || return 0
  reload_net_cache; detect_phys_stack
  [ "$PHYS_STACK" = both ] || return 0
  local host port pkey peer4 peer6 cur_ep cur_ip ips ip4 ip6 alt_ip alt_fmt
  host=$(jq -r '.peer_host // empty' "$WG_CLI_CONF" 2>/dev/null)
  host=${host#\[}; host=${host%\]}
  if [ -z "$host" ] || [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ "$host" == *:* ]]; then return 0; fi
  peer4=$(jq -r '.peer_ip // empty' "$WG_CLI_CONF" 2>/dev/null)
  peer6=$(jq -r '.peer_ip6 // empty' "$WG_CLI_CONF" 2>/dev/null)
  _wg_cli_wait_handshake "$peer4" "$peer6" && return 0
  ips=$(resolve_addresses "$host" 2>/dev/null || true)
  ip4=$(grep -E '^[0-9]+(\.[0-9]+){3}$' <<<"$ips" | head -1)
  ip6=$(grep ':' <<<"$ips" | head -1)
  [ -n "$ip4" ] && [ -n "$ip6" ] || return 0
  cur_ep=$(wg show "$WG_CLI_IF" endpoints 2>/dev/null | awk 'NR==1{print $2}')
  cur_ip=$(wg_extract_ep_ip "$cur_ep")
  if [[ "$cur_ip" == *:* ]]; then alt_ip="$ip4"; else alt_ip="$ip6"; fi
  port=$(jq -r '.peer_port // 0' "$WG_CLI_CONF" 2>/dev/null)
  pkey=$(jq -r '.peer_public_key // empty' "$WG_CLI_CONF" 2>/dev/null)
  [ -n "$alt_ip" ] && [ -n "$pkey" ] && is_pos_int "$port" || return 0
  alt_fmt="$alt_ip"; [[ "$alt_fmt" == *:* ]] && alt_fmt="[${alt_fmt}]"
  wg set "$WG_CLI_IF" peer "$pkey" endpoint "${alt_fmt}:${port}" 2>/dev/null || return 0
  wg_kernel_sync_routing || true
  if ! _wg_cli_wait_handshake "$peer4" "$peer6" && [ -n "$cur_ep" ]; then
    wg set "$WG_CLI_IF" peer "$pkey" endpoint "$cur_ep" 2>/dev/null || true
    wg_kernel_sync_routing || true
  fi
}

wg_kernel_resolve_ep(){
  local host=$1 phys_stack=${2:-both} ips="" ip=""
  host=${host#\[}; host=${host%\]}
  if [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ "$host" =~ ^[0-9A-Fa-f:]+$ && "$host" == *:* ]]; then
    printf '%s' "$host"; return 0
  fi
  ips=$(resolve_addresses "$host" 2>/dev/null || true)
  if [ "$phys_stack" = v6 ]; then
    ip=$(grep ':' <<<"$ips" | head -1)
    [ -n "$ip" ] || ip=$(grep -E '^[0-9]+(\.[0-9]+){3}$' <<<"$ips" | head -1)
  else
    ip=$(grep -E '^[0-9]+(\.[0-9]+){3}$' <<<"$ips" | head -1)
    [ -n "$ip" ] || ip=$(grep ':' <<<"$ips" | head -1)
  fi
  [ -n "$ip" ] && printf '%s' "$ip" || printf '%s' "$host"
}

wg_kernel_apply_iface(){
  local iface=$1 mtu=$2 addr4=$3 addr6=$4 conf_text=$5 tmp_conf
  wg_kernel_supported || { tell_warn "当前系统内核不支持 WireGuard 模块" >&2; return 1; }
  tmp_conf=$(mktemp) || return 1
  chmod 600 "$tmp_conf"
  printf '%s
' "$conf_text" >"$tmp_conf"
  if ! ip link show "$iface" >/dev/null 2>&1; then
    ip link add dev "$iface" type wireguard || { rm -f "$tmp_conf"; return 1; }
  fi
  local wg_err=""
  if ! wg_err=$(wg setconf "$iface" "$tmp_conf" 2>&1); then
    APPLY_LAST_ERR="wg setconf($iface): ${wg_err%%$'\n'*}"
    rm -f "$tmp_conf"
    wg_kernel_iface_down "$iface"
    return 1
  fi
  rm -f "$tmp_conf"
  ip -4 addr flush dev "$iface" 2>/dev/null || true
  ip -6 addr flush dev "$iface" scope global 2>/dev/null || true
  if [ -n "$addr4" ]; then
    ip -4 addr add "$addr4" dev "$iface" 2>/dev/null || { wg_kernel_iface_down "$iface"; return 1; }
  fi
  if [ -n "$addr6" ] && kernel_ipv6_enabled; then
    sysctl -w "net.ipv6.conf.${iface}.disable_ipv6=0" >/dev/null 2>&1 || true
    ip -6 addr add "$addr6" dev "$iface" 2>/dev/null || { wg_kernel_iface_down "$iface"; return 1; }
  fi
  sysctl -w "net.ipv4.conf.${iface}.rp_filter=2" >/dev/null 2>&1 || true
  ip link set dev "$iface" mtu "$mtu" up || { wg_kernel_iface_down "$iface"; return 1; }
  return 0
}

wg_kernel_sync_ifaces(){
  local selected priv port a4 a6 conf peers_ini peer_host ep_ip peer_port peer_key
  local warp_params w_priv w_peer w_a4 w_a6 w_ep w_port w_allowed ep_fmt
  reload_net_cache
  selected=$(state_get exit 2>/dev/null || printf 'direct')
  detect_phys_stack

  if wg_srv_enabled; then
    priv=$(jq -r '.private_key // empty' "$WG_SRV_CONF")
    port=$(jq -r '.listen_port // 0' "$WG_SRV_CONF")
    a4=$(jq -r '.address[0] // empty' "$WG_SRV_CONF")
    a6=$(jq -r '.address[1] // empty' "$WG_SRV_CONF")
    [ -n "$priv" ] && is_pos_int "$port" || return 1
    peers_ini=$(jq -r '(.clients // [])[] | select(.public_key != null and .public_key != "") |
      "[Peer]
PublicKey = " + .public_key + "
AllowedIPs = " +
      (([((.ipv4 // "") | split("/")[0] | select(length>0) | . + "/32"),
         ((.ipv6 // "") | split("/")[0] | select(length>0) | . + "/128")] | join(", ")))' "$WG_SRV_CONF" 2>/dev/null)
    conf="[Interface]
PrivateKey = ${priv}
ListenPort = ${port}
FwMark = ${WG_FWMARK_OUTER}
${peers_ini}"
    wg_kernel_apply_iface "$WG_SRV_IF" 1420 "$a4" "$a6" "$conf" || return 1
  else
    wg_kernel_iface_down "$WG_SRV_IF"
  fi

  if [ "$selected" = wireguard ] && wg_cli_enabled; then
    priv=$(jq -r '.private_key // empty' "$WG_CLI_CONF")
    a4=$(jq -r '.address[0] // empty' "$WG_CLI_CONF")
    a6=$(jq -r '.address[1] // empty' "$WG_CLI_CONF")
    peer_host=$(jq -r '.peer_host // empty' "$WG_CLI_CONF")
    peer_port=$(jq -r '.peer_port // 0' "$WG_CLI_CONF")
    peer_key=$(jq -r '.peer_public_key // empty' "$WG_CLI_CONF")
    [ -n "$priv" ] && [ -n "$peer_host" ] && is_pos_int "$peer_port" && [ -n "$peer_key" ] || return 1
    ep_ip=$(wg_kernel_resolve_ep "$peer_host" "$PHYS_STACK")
    ep_fmt="$ep_ip"; [[ "$ep_fmt" == *:* ]] && ep_fmt="[${ep_fmt}]"
    conf="[Interface]
PrivateKey = ${priv}
FwMark = ${WG_FWMARK_OUTER}

[Peer]
PublicKey = ${peer_key}
Endpoint = ${ep_fmt}:${peer_port}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25"
    wg_kernel_apply_iface "$WG_CLI_IF" 1420 "$a4" "$a6" "$conf" || return 1
  else
    wg_kernel_iface_down "$WG_CLI_IF"
  fi

  if [ "$selected" = warp ]; then
    warp_params=$(warp_resolve_params) || return 1
    w_priv=$(jq -r '.private_key' <<<"$warp_params")
    w_peer=$(jq -r '.peer_public_key' <<<"$warp_params")
    w_a4=$(jq -r '.addr4 // empty' <<<"$warp_params")
    w_a6=$(jq -r '.addr6 // empty' <<<"$warp_params")
    w_ep=$(jq -r '.endpoint_host' <<<"$warp_params")
    w_port=$(jq -r '.port' <<<"$warp_params")
    w_allowed=$(jq -r '.allowed_csv' <<<"$warp_params")
    ep_fmt="$w_ep"; [[ "$ep_fmt" == *:* ]] && ep_fmt="[${ep_fmt}]"
    conf="[Interface]
PrivateKey = ${w_priv}
FwMark = ${WG_FWMARK_OUTER}

[Peer]
PublicKey = ${w_peer}
Endpoint = ${ep_fmt}:${w_port}
AllowedIPs = ${w_allowed}
PersistentKeepalive = 25"
    wg_kernel_apply_iface "$WARP_IF" 1280 "$w_a4" "$w_a6" "$conf" || return 1
  else
    wg_kernel_iface_down "$WARP_IF"
  fi
  return 0
}

wg_kernel_install_family_rules(){
  local fam=$1 iface=$2 table=$3 ep_ip=${4:-} phys_ip="" cidr_len="32"
  [ "$fam" = 6 ] && cidr_len="128"
  ip -"$fam" route replace default dev "$iface" table "$table" || return 1
  ip -"$fam" rule add pref 100 lookup main suppress_prefixlength 0 || return 1
  while IFS= read -r phys_ip; do
    [ -n "$phys_ip" ] || continue
    ip -"$fam" rule add pref 105 from "${phys_ip}/${cidr_len}" lookup main || return 1
  done < <(ip -"$fam" -o addr show scope global 2>/dev/null | awk -v t1="$TUN_IF" -v t2="$WG_SRV_IF" -v t3="$WG_CLI_IF" -v t4="$WARP_IF" '$2!="lo" && $2!=t1 && $2!=t2 && $2!=t3 && $2!=t4 && !/tentative|dadfailed/ {split($4,a,"/"); print a[1]}' | sort -u)
  if [ -n "$ep_ip" ]; then
    if { [ "$fam" = 4 ] && [[ "$ep_ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; } || { [ "$fam" = 6 ] && [[ "$ep_ip" == *:* ]]; }; then
      ip -"$fam" rule add pref 108 to "${ep_ip}/${cidr_len}" lookup main || return 1
    fi
  fi
  ip -"$fam" rule add pref 110 fwmark "$WG_FWMARK_BYPASS" lookup main || return 1
  ip -"$fam" rule add pref 120 fwmark "$WG_FWMARK_OUTER" lookup main || return 1
  ip -"$fam" rule add pref 130 oif "$iface" lookup "$table" || return 1
  ip -"$fam" rule add pref 200 lookup "$table" || return 1
  return 0
}

wg_kernel_sync_routing(){
  local selected has_srv=0 exit_if="" exit_table="" need_v4=0 need_v6=0 w_mode="" if6="" nft_script="" nft_err=""
  local wg_peer4="" wg_peer6="" icmp_v4_cond="" icmp_v6_cond=""
  reload_net_cache
  exec 9>"$WG_ROUTE_LOCK" || return 1
  flock -w 15 9 || { exec 9>&-; return 1; }
  selected=$(state_get exit 2>/dev/null || printf 'direct')
  wg_kernel_clear_routing

  if ip link show "$WG_SRV_IF" >/dev/null 2>&1; then
    has_srv=1
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    if kernel_ipv6_enabled; then
      if6=${NET_IF_V6:-$(default_iface 6)}
      [ -n "$if6" ] && sysctl -w "net.ipv6.conf.${if6}.accept_ra=2" >/dev/null 2>&1 || true
      sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
    fi
  fi

  if [ "$selected" = wireguard ] && ip link show "$WG_CLI_IF" >/dev/null 2>&1; then
    exit_if="$WG_CLI_IF"; exit_table="$WG_TABLE_CLI"
    need_v4=1
    kernel_ipv6_enabled && need_v6=1
    if [ -f "$WG_CLI_CONF" ]; then
      wg_peer4=$(jq -r '.peer_ip // empty' "$WG_CLI_CONF" 2>/dev/null)
      wg_peer6=$(jq -r '.peer_ip6 // empty' "$WG_CLI_CONF" 2>/dev/null)
    fi
  elif [ "$selected" = warp ] && ip link show "$WARP_IF" >/dev/null 2>&1; then
    exit_if="$WARP_IF"; exit_table="$WG_TABLE_WARP"
    w_mode=$(warp_mode_get)
    case "$w_mode" in
      ipv4) need_v4=1 ;;
      ipv6) kernel_ipv6_enabled && need_v6=1 ;;
      dual) need_v4=1; kernel_ipv6_enabled && need_v6=1 ;;
    esac
  fi

  if [ "$has_srv" = 0 ] && [ -z "$exit_if" ]; then
    flock -u 9; exec 9>&-; return 0
  fi

  local if4="" exit_ep_raw="" exit_ep_ip="" exit_ep_port="" warp_res_hex=""
  if4=${NET_IF_V4:-$(default_iface 4)}
  sysctl -w net.ipv4.conf.all.src_valid_mark=1 net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.default.rp_filter=2 >/dev/null 2>&1 || true
  [ -n "$if4" ] && sysctl -w "net.ipv4.conf.${if4}.rp_filter=2" >/dev/null 2>&1 || true
  if [ -n "$exit_if" ]; then
    exit_ep_raw=$(wg show "$exit_if" endpoints 2>/dev/null | awk 'NR==1{print $2}')
    exit_ep_ip=$(wg_extract_ep_ip "$exit_ep_raw")
    exit_ep_port=$(sed -E 's/.*:([0-9]+)$/\1/' <<<"$exit_ep_raw")
  fi
  [ "$need_v4" = 1 ] && { wg_kernel_install_family_rules 4 "$exit_if" "$exit_table" "$exit_ep_ip" || { APPLY_LAST_ERR="ip -4 rule/route 安装失败"; flock -u 9; exec 9>&-; return 1; }; }
  [ "$need_v6" = 1 ] && { wg_kernel_install_family_rules 6 "$exit_if" "$exit_table" "$exit_ep_ip" || { APPLY_LAST_ERR="ip -6 rule/route 安装失败"; flock -u 9; exec 9>&-; return 1; }; }

  [ -n "$wg_peer4" ] && icmp_v4_cond="ip daddr != ${wg_peer4} "
  [ -n "$wg_peer6" ] && icmp_v6_cond="ip6 daddr != ${wg_peer6} "

  nft_script="add table inet ${WG_NFT_TABLE}
flush table inet ${WG_NFT_TABLE}
add chain inet ${WG_NFT_TABLE} input_guard { type filter hook input priority filter; policy accept; }
add rule inet ${WG_NFT_TABLE} input_guard iifname != { \"lo\", \"${WG_SRV_IF}\" } meta l4proto { tcp, udp } th dport ${WG_DNS_PORT} drop
add chain inet ${WG_NFT_TABLE} prerouting_mangle { type filter hook prerouting priority mangle; policy accept; }
add rule inet ${WG_NFT_TABLE} prerouting_mangle iifname != { \"lo\", \"${TUN_IF}\", \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } ct direction original ct mark != ${WG_FWMARK_BYPASS} ct mark set ${WG_FWMARK_BYPASS}
add chain inet ${WG_NFT_TABLE} output_mangle { type route hook output priority mangle; policy accept; }
add rule inet ${WG_NFT_TABLE} output_mangle ct mark ${WG_FWMARK_BYPASS} meta mark set ct mark
add chain inet ${WG_NFT_TABLE} forward_guard { type filter hook forward priority filter; policy accept; }
add chain inet ${WG_NFT_TABLE} forward_mss { type filter hook forward priority mangle; policy accept; }
add rule inet ${WG_NFT_TABLE} forward_mss oifname { \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } tcp flags syn / syn,rst tcp option maxseg size set rt mtu
add rule inet ${WG_NFT_TABLE} forward_mss iifname { \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } tcp flags syn / syn,rst tcp option maxseg size set rt mtu
add chain inet ${WG_NFT_TABLE} postrouting_mss { type filter hook postrouting priority mangle; policy accept; }
add rule inet ${WG_NFT_TABLE} postrouting_mss oifname { \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } tcp flags syn / syn,rst tcp option maxseg size set rt mtu
add chain inet ${WG_NFT_TABLE} postrouting_nat { type nat hook postrouting priority srcnat; policy accept; }
"
  if [ -n "$exit_if" ]; then
    nft_script+="add rule inet ${WG_NFT_TABLE} output_mangle ${icmp_v4_cond}meta l4proto icmp meta mark set ${WG_FWMARK_BYPASS}
add rule inet ${WG_NFT_TABLE} output_mangle ${icmp_v6_cond}meta l4proto icmpv6 meta mark set ${WG_FWMARK_BYPASS}
"
  fi
  if [ "$has_srv" = 1 ]; then
    if [ "$selected" = warp ]; then
      case "$(warp_mode_get)" in
        ipv4) nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard meta nfproto ipv4 iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${WARP_IF}\" } drop
" ;;
        ipv6) nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard meta nfproto ipv6 iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${WARP_IF}\" } drop
" ;;
        dual) nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${WARP_IF}\" } drop
" ;;
      esac
    elif [ "$selected" = wireguard ]; then
      nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${WG_CLI_IF}\" } drop
"
    elif [ "$selected" != direct ]; then
      nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${TUN_IF}\" } drop
"
    fi
    nft_script+="add chain inet ${WG_NFT_TABLE} prerouting_dns { type nat hook prerouting priority dstnat; policy accept; }
add rule inet ${WG_NFT_TABLE} prerouting_dns iifname \"${WG_SRV_IF}\" meta l4proto { tcp, udp } th dport 53 redirect to :${WG_DNS_PORT}
add rule inet ${WG_NFT_TABLE} postrouting_nat iifname \"${WG_SRV_IF}\" oifname != \"${WG_SRV_IF}\" masquerade
"
  fi
  if [ -n "$exit_if" ]; then
    nft_script+="add chain inet ${WG_NFT_TABLE} output_dns { type nat hook output priority -100; policy accept; }
add rule inet ${WG_NFT_TABLE} output_dns meta mark & ${WG_FWMARK_BYPASS} == ${WG_FWMARK_BYPASS} return
add rule inet ${WG_NFT_TABLE} output_dns meta mark ${WG_FWMARK_OUTER} return
add rule inet ${WG_NFT_TABLE} output_dns meta mark ${WG_FWMARK_TUN_DNS} return
add rule inet ${WG_NFT_TABLE} output_dns meta l4proto { tcp, udp } th dport 53 redirect to :${WG_DNS_PORT}
add rule inet ${WG_NFT_TABLE} postrouting_nat oifname \"${exit_if}\" masquerade
add rule inet ${WG_NFT_TABLE} postrouting_nat meta mark ${WG_FWMARK_BYPASS} oifname != { \"lo\", \"${TUN_IF}\", \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } masquerade
"
    if [ "$exit_if" = "$WARP_IF" ] && [ -n "$exit_ep_ip" ] && is_pos_int "$exit_ep_port"; then
      warp_res_hex=$(warp_reserved_hex)
      if [ -n "$warp_res_hex" ]; then
        if [[ "$exit_ep_ip" != *:* ]]; then
          nft_script+="add chain inet ${WG_NFT_TABLE} warp_egress { type filter hook output priority 0; policy accept; }
add rule inet ${WG_NFT_TABLE} warp_egress meta mark ${WG_FWMARK_OUTER} ip daddr ${exit_ep_ip} udp dport ${exit_ep_port} @th,72,24 set 0x${warp_res_hex} udp checksum set 0
add chain inet ${WG_NFT_TABLE} warp_ingress { type filter hook input priority -100; policy accept; }
add rule inet ${WG_NFT_TABLE} warp_ingress ip saddr ${exit_ep_ip} udp sport ${exit_ep_port} @th,72,24 set 0 udp checksum set 0
"
        else
          local ep_dev="" r_hi=${warp_res_hex:0:2} r_lo=${warp_res_hex:2:4} tc_err=""
          ep_dev=$(ip -6 route get "$exit_ep_ip" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
          [ -n "$ep_dev" ] && ! is_managed_virtual_iface "$ep_dev" && [ "$ep_dev" != "lo" ] || ep_dev=${NET_IF_V6:-$(default_iface 6)}
          if [ -z "$ep_dev" ]; then
            APPLY_LAST_ERR="未找到 IPv6 WARP 出口物理网卡"
            flock -u 9; exec 9>&-; return 1
          fi
          tc qdisc show dev "$ep_dev" clsact 2>/dev/null | grep -q clsact || tc_err=$(tc qdisc add dev "$ep_dev" clsact 2>&1) || {
            APPLY_LAST_ERR="tc clsact($ep_dev): ${tc_err%%$'\n'*}"
            flock -u 9; exec 9>&-; return 1
          }
          if ! tc_err=$(tc filter add dev "$ep_dev" egress pref 51821 protocol ipv6 flower ip_proto udp dst_ip "$exit_ep_ip" dst_port "$exit_ep_port" \
              action pedit ex munge offset 49 u8 set "0x${r_hi}" munge offset 50 u16 set "0x${r_lo}" pipe action csum udp 2>&1); then
            APPLY_LAST_ERR="tc egress($ep_dev): ${tc_err%%$'\n'*}"
            flock -u 9; exec 9>&-; return 1
          fi
          if ! tc_err=$(tc filter add dev "$ep_dev" ingress pref 51821 protocol ipv6 flower ip_proto udp src_ip "$exit_ep_ip" src_port "$exit_ep_port" \
              action pedit ex munge offset 49 u8 set 0 munge offset 50 u16 set 0 pipe action csum udp 2>&1); then
            wg_tc_clear_warp_ipv6
            APPLY_LAST_ERR="tc ingress($ep_dev): ${tc_err%%$'\n'*}"
            flock -u 9; exec 9>&-; return 1
          fi
        fi
      fi
    fi
  fi
  if ! nft_err=$(nft -f - <<<"$nft_script" 2>&1); then
    wg_tc_clear_warp_ipv6
    APPLY_LAST_ERR="nft: ${nft_err%%$'\n'*}"
    flock -u 9; exec 9>&-; return 1
  fi
  flock -u 9; exec 9>&-
  return 0
}

# ------------------------------------------------------------------------------
# Module : 81_wg_store.sh
# Layer  : WG Store
# Purpose: WireGuard config store, keypair/IP validation, transactions, and status views
# ------------------------------------------------------------------------------

wg_srv_exists(){ [ -f "$WG_SRV_CONF" ]; }

wg_srv_enabled(){ [ -f "$WG_SRV_CONF" ] && [ "$(jq -r '.enabled//false' "$WG_SRV_CONF")" = true ]; }

wg_cli_exists(){ [ -f "$WG_CLI_CONF" ]; }

wg_cli_enabled(){ [ -f "$WG_CLI_CONF" ] && [ "$(jq -r '.enabled//false' "$WG_CLI_CONF")" = true ]; }

wg_config_peer_host(){
  [ -f "$WG_CLI_CONF" ] || return 0
  jq -r '.peer_host // empty' "$WG_CLI_CONF" 2>/dev/null
}

wg_set_enabled(){
  local enabled=$1
  case "$enabled" in
    true|false) ;;
    *) return 2 ;;
  esac
  [ -f "$WG_CLI_CONF" ] || return 1
  json_edit "$WG_CLI_CONF" ".enabled=$enabled"
}

wg_config_listen_port(){
  [ -f "$WG_SRV_CONF" ] || return 0
  jq -r '.listen_port // 0' "$WG_SRV_CONF" 2>/dev/null | grep -E '^[1-9][0-9]*$'
}

wg_tunnel_state(){
  local peer_ip4=$1 peer_ip6=$2 out ms probed=0
  systemctl is-active --quiet sing-box && ip link show "$WG_CLI_IF" >/dev/null 2>&1 && [ "$(state_get exit 2>/dev/null)" = wireguard ] || { echo disconnected; return; }
  if [ -n "$peer_ip6" ]; then
    probed=1
    out=$(ping -6 -I "$WG_CLI_IF" -c 1 -W 2 "$peer_ip6" 2>/dev/null)
    if [ $? -eq 0 ]; then
      ms=$(awk -F'time=' '/time=/{gsub(/ ms.*/,"",$2); printf "%.0f\n",$2; exit}' <<<"$out")
      [[ "$ms" =~ ^[0-9]+$ ]] && { printf 'ok|%s\n' "$ms"; return; }
    fi
  fi
  if [ -n "$peer_ip4" ]; then
    probed=1
    out=$(ping -4 -I "$WG_CLI_IF" -c 1 -W 2 "$peer_ip4" 2>/dev/null)
    if [ $? -eq 0 ]; then
      ms=$(awk -F'time=' '/time=/{gsub(/ ms.*/,"",$2); printf "%.0f\n",$2; exit}' <<<"$out")
      [[ "$ms" =~ ^[0-9]+$ ]] && { printf 'ok|%s\n' "$ms"; return; }
    fi
  fi
  [ "$probed" -eq 1 ] && echo unreachable || echo unknown
}

wg_actual_listen_port(){
  local configured=${1:-} actual=""
  ip link show "$WG_SRV_IF" >/dev/null 2>&1 || { printf '%s' ""; return; }
  [[ "$configured" =~ ^[1-9][0-9]*$ ]] || return 0
  actual=$(wg show "$WG_SRV_IF" listen-port 2>/dev/null | tr -d '[:space:]')
  [ "$actual" = "$configured" ] && printf '%s' "$actual"
}

wg_keypair(){
  local keypair private public
  keypair=$("$CORE" generate wg-keypair 2>/dev/null) || return 1
  private=$(awk '/PrivateKey/{print $2}' <<<"$keypair")
  public=$(awk '/PublicKey/{print $2}' <<<"$keypair")
  [ -n "$private" ] && [ -n "$public" ] || return 1
  printf '%s|%s\n' "$private" "$public"
}

wg_default_address(){
  case "$1" in
    server) printf '%s\n' '10.10.0.1/24|fd00:10::1/64' ;;
    client)
      if wg_srv_exists; then
        printf '%s\n' '10.20.0.2/24|fd00:20::2/64|10.20.0.1|fd00:20::1'
      else
        printf '%s\n' '10.10.0.2/24|fd00:10::2/64|10.10.0.1|fd00:10::1'
      fi ;;
  esac
}

wg_valid_address(){
  local value=$1 prefix ip octet
  [[ $value == */* ]] || return 1
  ip=${value%/*}; prefix=${value#*/}
  is_pos_int "$prefix" || return 1
  if [[ $ip == *:* ]]; then
    [ "$prefix" -le 128 ] || return 1
    [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    getent ahostsv6 "$ip" >/dev/null 2>&1
  else
    [ "$prefix" -le 32 ] || return 1
    [[ "$ip" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    IFS=. read -r -a octet <<<"$ip"
    for value in "${octet[@]}"; do
      [ "$value" -le 255 ] || return 1
    done
  fi
}

wg_valid_pubkey(){
  local k=$1
  [[ "$k" =~ ^[A-Za-z0-9+/]{43}=$ ]] && [ "$(printf '%s' "$k" | base64 -d 2>/dev/null | wc -c)" -eq 32 ]
}

wg_norm_v4(){
  local v; v=$(trim_host "$1")
  [ -n "$v" ] || return 0
  [[ "$v" == */* ]] || v="${v}/24"
  printf '%s' "$v"
}

wg_norm_v6(){
  local v; v=$(trim_host "$1")
  [ -n "$v" ] || return 0
  [[ "$v" == */* ]] || v="${v}/64"
  printf '%s' "$v"
}

wg_prompt_address(){
  local conf_file=$1 current4 current6 value edit4 edit6
  current4=$(jq -r '(.address[0] // "") | split("/")[0]' "$conf_file")
  current6=$(jq -r '(.address[1] // "") | split("/")[0]' "$conf_file")
  while :; do
    value=$(wg_norm_v4 "$(prompt "IPv4" "$current4")")
    { wg_valid_address "$value" && [[ "$value" != *:*/* ]]; } || { tell_warn "IPv4 地址无效" >&2; continue; }
    edit4="$value"; break
  done
  while :; do
    value=$(wg_norm_v6 "$(prompt "IPv6" "$current6")")
    { wg_valid_address "$value" && [[ "$value" == *:*/* ]]; } || { tell_warn "IPv6 地址无效" >&2; continue; }
    edit6="$value"; break
  done
  printf '%s|%s\n' "$edit4" "$edit6"
}

wg_file_apply_transaction(){
  local conf_file=$1 body=$2 force_apply=${3:-false} old_body="" had_file=0 is_en=0
  mkdir -p "$WG_DIR" && chmod 700 "$WG_DIR" || return 1
  if [ -f "$conf_file" ]; then
    had_file=1
    old_body=$(cat "$conf_file") || return 1
  fi
  json_save "$conf_file" "$body" || return 1
  [ "$(jq -r '.enabled//false' "$conf_file" 2>/dev/null)" = true ] && is_en=1
  if [ "$is_en" = 1 ] || [ "$force_apply" = true ]; then
    if ! apply_config; then
      if [ "$had_file" = 1 ]; then
        printf '%s\n' "$old_body" | json_write "$conf_file" || return 2
      else
        rm -f "$conf_file" || return 2
      fi
      return 1
    fi
  fi
  return 0
}

wg_build_server_config(){
  local private=$1 public=$2 ipv4=$3 ipv6=$4 port=$5
  jq -n \
    --arg private "$private" --arg public "$public" \
    --arg a4 "$ipv4" --arg a6 "$ipv6" \
    --argjson port "$port" \
    '{role:"server",enabled:false,private_key:$private,public_key:$public,
      address:[$a4,$a6],listen_port:$port,clients:[]}'
}

wg_build_client_config(){
  local private=$1 public=$2 ipv4=$3 ipv6=$4 peer4=$5 peer6=$6 host=$7 peer_key=$8 port=$9
  jq -n \
    --arg private "$private" --arg public "$public" \
    --arg a4 "$ipv4" --arg a6 "$ipv6" \
    --arg peer4 "$peer4" --arg peer6 "$peer6" \
    --arg host "$host" --arg peer_key "$peer_key" --argjson port "$port" \
    '{role:"client",enabled:false,private_key:$private,public_key:$public,
      address:[$a4,$a6],listen_port:0,
      peer_public_key:$peer_key,peer_ip:$peer4,peer_ip6:$peer6,peer_host:$host,peer_port:$port}'
}

wg_status_server(){
  local file=$WG_SRV_CONF enabled public ipv4 ipv6 peer_count idx=0 peer_name peer_ipv4 peer_ipv6 peer_pub actual_port configured_port
  ui_title "WireGuard 服务端状态"
  [ -f "$file" ] || { tell "${DIM}WireGuard 服务端尚未配置.${PLAIN}"; return; }
  { IFS= read -r enabled; IFS= read -r public; IFS= read -r ipv4; IFS= read -r ipv6; IFS= read -r configured_port; IFS= read -r peer_count; } < <(
    jq -r '(.enabled//false|tostring),(.public_key//""),(.address[0]//""),(.address[1]//""),(.listen_port//0|tostring),((.clients//[])|length|tostring)' "$file" 2>/dev/null
  )
  peer_count=${peer_count:-0}
  actual_port=$(wg_actual_listen_port "$configured_port")
  if [ "$enabled" = true ] && systemctl is-active --quiet sing-box && [ -n "$actual_port" ]; then
    tell "运行模式: 服务端 状态: ${GREEN}运行中${PLAIN}"
  elif [ "$enabled" = true ] && ! systemctl is-active --quiet sing-box && ! systemctl is-failed --quiet sing-box 2>/dev/null; then
    tell "运行模式: 服务端 状态: ${YELLOW}已停止${PLAIN}"
  elif [ "$enabled" = true ]; then
    tell "运行模式: 服务端 状态: ${RED}异常${PLAIN}"
  else
    tell "运行模式: 服务端 状态: ${YELLOW}已停止${PLAIN}"
  fi
  tell "${SKY}接口名称: ${PLAIN}${GREEN}${WG_SRV_IF}${PLAIN}"
  tell "${SKY}隧道 IPv4: ${PLAIN}${CYAN}${ipv4}${PLAIN}"
  tell "${SKY}隧道 IPv6: ${PLAIN}${CYAN}${ipv6}${PLAIN}"
  tell ""
  if [ "$enabled" = true ] && [ -n "$actual_port" ]; then
    tell "监听端口: $actual_port ${GREEN}已监听${PLAIN}"
  elif [ "$configured_port" -gt 0 ] 2>/dev/null; then
    tell "监听端口: $configured_port ${RED}未监听${PLAIN}"
  fi
  tell "${SKY}本机公钥: ${PLAIN}${PURPLE}${public}${PLAIN}"
  tell ""
  tell "${SKY}客户端数量: ${PLAIN}${YELLOW}${peer_count}${PLAIN}"
  while IFS=$'\t' read -r peer_name peer_ipv4 peer_ipv6 peer_pub; do
    idx=$((idx + 1))
    [ -n "$peer_name" ] || peer_name="客户端 $idx"
    tell ""
    tell "${PURPLE}客户端 ${idx}: ${PLAIN}${WHITE}${peer_name}${PLAIN}"
    tell "${SKY}IPv4: ${PLAIN}${CYAN}${peer_ipv4}${PLAIN}"
    tell "${SKY}IPv6: ${PLAIN}${CYAN}${peer_ipv6}${PLAIN}"
    tell "${SKY}公钥: ${PLAIN}${PURPLE}${peer_pub}${PLAIN}"
  done < <(jq -r '(.clients // [])[] | [(.name // ""), (.ipv4 // ""), (.ipv6 // ""), (.public_key // "")] | @tsv' "$file" 2>/dev/null)
  tell ""
}

wg_status_client(){
  local file=$WG_CLI_CONF enabled public ipv4 ipv6 peer_ip peer_ip6 peer_host peer_host_display peer_port peer_key endpoint_ips state ms color
  ui_title "WireGuard 客户端状态"
  [ -f "$file" ] || { tell "${DIM}WireGuard 客户端尚未配置.${PLAIN}"; return; }
  { IFS= read -r enabled; IFS= read -r public; IFS= read -r ipv4; IFS= read -r ipv6; IFS= read -r peer_ip; IFS= read -r peer_ip6; IFS= read -r peer_host; IFS= read -r peer_port; IFS= read -r peer_key; } < <(
    jq -r '(.enabled//false|tostring),(.public_key//""),(.address[0]//""),(.address[1]//""),(.peer_ip//""),(.peer_ip6//""),(.peer_host//""),(.peer_port//""|tostring),(.peer_public_key//"")' "$file" 2>/dev/null
  )
  state="disconnected"
  if [ "$enabled" = true ] && { systemctl is-active --quiet sing-box && ip link show "$WG_CLI_IF" >/dev/null 2>&1 && [ "$(state_get exit 2>/dev/null)" = wireguard ]; }; then
    state=$(wg_tunnel_state "$peer_ip" "$peer_ip6")
    if [[ "$state" == ok\|* ]]; then
      tell "运行模式: 客户端 状态: ${GREEN}已连接${PLAIN}"
    elif [ "$state" = unknown ]; then
      tell "运行模式: 客户端 状态: ${YELLOW}无法探测${PLAIN}"
    else
      tell "运行模式: 客户端 状态: ${YELLOW}探测失败${PLAIN}"
    fi
  elif [ "$enabled" = true ]; then
    tell "运行模式: 客户端 状态: ${RED}异常${PLAIN}"
  else
    tell "运行模式: 客户端 状态: ${YELLOW}已停止${PLAIN}"
  fi
  tell "${SKY}接口名称: ${PLAIN}${GREEN}${WG_CLI_IF}${PLAIN}"
  tell "${SKY}隧道 IPv4: ${PLAIN}${CYAN}${ipv4}${PLAIN}"
  tell "${SKY}隧道 IPv6: ${PLAIN}${CYAN}${ipv6}${PLAIN}"
  tell ""
  peer_host_display="$peer_host"; [[ "$peer_host_display" == *:* ]] && peer_host_display="[${peer_host_display}]"
  tell "${SKY}服务器: ${PLAIN}${YELLOW}${peer_host_display}:${peer_port}${PLAIN}"
  ms=${state#*|}
  if [[ "$state" == ok\|* ]] && [[ "$ms" =~ ^[0-9]+$ ]]; then
    if [ "$ms" -lt 100 ]; then color="$GREEN"; elif [ "$ms" -lt 150 ]; then color="$YELLOW"; else color="$BROWN"; fi
    tell "服务器延迟: ${color}${ms} ms${PLAIN}"
  elif [ "$state" = disconnected ]; then
    tell "服务器延迟: ${YELLOW}未连接${PLAIN}"
  elif [ "$state" = unknown ]; then
    tell "服务器延迟: ${YELLOW}无法探测${PLAIN}"
  else
    tell "服务器延迟: ${YELLOW}探测失败${PLAIN}"
  fi
  tell "${SKY}服务器公钥: ${PLAIN}${PURPLE}${peer_key}${PLAIN}"
  tell "${SKY}本机公钥: ${PLAIN}${PURPLE}${public}${PLAIN}"
  tell ""
  tell "${PURPLE}Endpoint: ${PLAIN}"
  endpoint_ips=$(resolve_addresses "$peer_host" 2>/dev/null || true)
  if grep -q ':' <<<"$endpoint_ips"; then tell "IPv6: ${GREEN}正常${PLAIN}"; else tell "IPv6: ${YELLOW}不可用${PLAIN}"; fi
  if grep -Eq '^[0-9]+(\.[0-9]+){3}$' <<<"$endpoint_ips"; then tell "IPv4: ${GREEN}正常${PLAIN}"; else tell "IPv4: ${YELLOW}不可用${PLAIN}"; fi
  tell ""
}

wg_status_all(){
  local a4 a6 lp pub ph pp
  ui_title "WireGuard 全部状态"
  tell "${PURPLE}[ 服务端 ]${PLAIN}"
  tell "${SKY}状态: ${PLAIN}$(wg_srv_status_brief)"
  if wg_srv_exists; then
    { IFS= read -r a4; IFS= read -r a6; IFS= read -r lp; IFS= read -r pub; } < <(jq -r '(.address[0]//""),(.address[1]//""),(.listen_port//0|tostring),(.public_key//"")' "$WG_SRV_CONF" 2>/dev/null)
    tell "${SKY}隧道 IPv4: ${PLAIN}${CYAN}${a4}${PLAIN}"
    tell "${SKY}隧道 IPv6: ${PLAIN}${CYAN}${a6}${PLAIN}"
    tell "${SKY}监听端口: ${PLAIN}${YELLOW}${lp}${PLAIN}"
    tell "${SKY}本机公钥: ${PLAIN}${PURPLE}${pub}${PLAIN}"
  fi
  tell ""
  tell "${PURPLE}[ 客户端 ]${PLAIN}"
  tell "${SKY}状态: ${PLAIN}$(wg_cli_status_brief)"
  if wg_cli_exists; then
    { IFS= read -r a4; IFS= read -r a6; IFS= read -r ph; IFS= read -r pp; IFS= read -r pub; } < <(jq -r '(.address[0]//""),(.address[1]//""),(.peer_host//""),(.peer_port//0|tostring),(.public_key//"")' "$WG_CLI_CONF" 2>/dev/null)
    [[ "$ph" == *:* ]] && ph="[${ph}]"
    tell "${SKY}隧道 IPv4: ${PLAIN}${CYAN}${a4}${PLAIN}"
    tell "${SKY}隧道 IPv6: ${PLAIN}${CYAN}${a6}${PLAIN}"
    tell "${SKY}服务器: ${PLAIN}${YELLOW}${ph}:${pp}${PLAIN}"
    tell "${SKY}本机公钥: ${PLAIN}${PURPLE}${pub}${PLAIN}"
  fi
  tell ""
  wait_key
}

# ------------------------------------------------------------------------------
# Module : 82_wg_menus.sh
# Layer  : WG UI
# Purpose: WireGuard server/client interactive initialization, peer CRUD, and menus
# ------------------------------------------------------------------------------

wg_srv_status_brief(){
  if ! wg_srv_exists; then
    printf '%b未配置%b' "$DIM" "$PLAIN"
  elif ! wg_srv_enabled; then
    printf '%b已停止%b' "$YELLOW" "$PLAIN"
  else
    local port actual cnt
    port=$(jq -r '.listen_port // 0' "$WG_SRV_CONF" 2>/dev/null)
    actual=$(wg_actual_listen_port "$port")
    cnt=$(jq '(.clients // []) | length' "$WG_SRV_CONF" 2>/dev/null); cnt=${cnt:-0}
    if systemctl is-active --quiet sing-box && [ -n "$actual" ]; then
      printf '%b运行中%b | %b%s | %s个%b' "$GREEN" "$PLAIN" "$SKY" "$actual" "$cnt" "$PLAIN"
    elif ! systemctl is-active --quiet sing-box && ! systemctl is-failed --quiet sing-box 2>/dev/null; then
      printf '%b已停止%b' "$YELLOW" "$PLAIN"
    else
      printf '%b异常%b' "$RED" "$PLAIN"
    fi
  fi
}

wg_cli_status_brief(){
  if ! wg_cli_exists; then
    printf '%b未配置%b' "$DIM" "$PLAIN"
  elif ! wg_cli_enabled; then
    printf '%b已停止%b' "$YELLOW" "$PLAIN"
  elif ! { systemctl is-active --quiet sing-box && ip link show "$WG_CLI_IF" >/dev/null 2>&1 && [ "$(state_get exit 2>/dev/null)" = wireguard ]; }; then
    printf '%b异常%b' "$RED" "$PLAIN"
  else
    local peer4 peer6 state ms color
    peer4=$(jq -r '.peer_ip // empty' "$WG_CLI_CONF" 2>/dev/null)
    peer6=$(jq -r '.peer_ip6 // empty' "$WG_CLI_CONF" 2>/dev/null)
    state=$(wg_tunnel_state "$peer4" "$peer6")
    ms=${state#*|}
    if [[ "$state" == ok\|* ]] && [[ "$ms" =~ ^[0-9]+$ ]]; then
      if [ "$ms" -lt 100 ]; then color="$GREEN"; elif [ "$ms" -lt 150 ]; then color="$YELLOW"; else color="$BROWN"; fi
      printf '%b已连接%b | %b%s ms%b' "$GREEN" "$PLAIN" "$color" "$ms" "$PLAIN"
    elif [ "$state" = unknown ]; then
      printf '%b无法探测%b' "$YELLOW" "$PLAIN"
    else
      printf '%b探测失败%b' "$YELLOW" "$PLAIN"
    fi
  fi
}

menu_wg_server(){
  local refresh=1 status_line=""
  while :; do
    if [ "$refresh" = 1 ]; then
      status_line=$(wg_srv_status_brief)
      refresh=0
    fi
    ui_title "WireGuard 服务端"
    tell "${SKY}当前状态: ${PLAIN}${status_line}"
    tell ""
    menu_item 1 "初始化配置"
    menu_item 2 "客户端管理"
    menu_item 3 "修改配置"
    menu_item 4 "启用 / 停用"
    menu_item 5 "查看状态"
    menu_item 6 "删除配置"
    menu_item 0 "返回"
    case $(prompt "请选择") in
      1) wg_init_server ; refresh=1 ;;
      2) wg_srv_exists && wg_server_clients || { tell_warn "请先初始化服务端"; wait_key; } ; refresh=1 ;;
      3) wg_srv_exists && wg_edit_server || { tell_warn "请先初始化服务端"; wait_key; } ; refresh=1 ;;
      4) wg_toggle_server ; refresh=1 ;;
      5) wg_status_server ; wait_key ; refresh=1 ;;
      6) wg_delete_server ; refresh=1 ;;
      0) return ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

menu_wg_client(){
  local refresh=1 status_line=""
  while :; do
    if [ "$refresh" = 1 ]; then
      status_line=$(wg_cli_status_brief)
      refresh=0
    fi
    ui_title "WireGuard 客户端"
    tell "${SKY}当前状态: ${PLAIN}${status_line}"
    tell ""
    menu_item 1 "初始化配置"
    menu_item 2 "修改配置"
    menu_item 3 "启用 / 停用"
    menu_item 4 "查看状态"
    menu_item 5 "删除配置"
    menu_item 0 "返回"
    case $(prompt "请选择") in
      1) wg_init_client ; refresh=1 ;;
      2) wg_cli_exists && wg_edit_client || { tell_warn "请先初始化客户端"; wait_key; } ; refresh=1 ;;
      3) wg_toggle_client ; refresh=1 ;;
      4) wg_status_client ; wait_key ; refresh=1 ;;
      5) wg_delete_client ; refresh=1 ;;
      0) return ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

menu_wireguard(){
  local refresh=1 srv_line="" cli_line=""
  while :; do
    if [ "$refresh" = 1 ]; then
      srv_line=$(wg_srv_status_brief)
      cli_line=$(wg_cli_status_brief)
      refresh=0
    fi
    ui_title "WireGuard"
    tell "${SKY}服务端: ${PLAIN}${srv_line}"
    tell "${SKY}客户端: ${PLAIN}${cli_line}"
    tell ""
    menu_item 1 "服务端管理"
    menu_item 2 "客户端管理"
    menu_item 3 "全部状态"
    menu_item 0 "返回"
    case $(prompt "请选择") in
      1) menu_wg_server ; refresh=1 ;;
      2) menu_wg_client ; refresh=1 ;;
      3) wg_status_all ; refresh=1 ;;
      0) return ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

wg_init_server(){
  local port body value private public ipv4 ipv6 cur_wg_port=""
  ui_title "WireGuard 服务端引导配置"
  local keypair
  keypair=$(wg_keypair) || { tell_warn "密钥生成失败"; wait_key; return; }
  private=${keypair%%|*}; public=${keypair#*|}
  cur_wg_port=$(wg_config_listen_port)
  port=$(prompt_port u "$cur_wg_port" "${cur_wg_port:-51820}") || return
  IFS='|' read -r ipv4 ipv6 <<<"$(wg_default_address server)"
  while :; do
    value=$(wg_norm_v4 "$(prompt "服务端隧道 IPv4" "${ipv4%/*}")")
    { wg_valid_address "$value" && [[ "$value" != *:*/* ]]; } || { tell_warn "IPv4 地址无效"; continue; }
    ipv4="$value"; break
  done
  while :; do
    value=$(wg_norm_v6 "$(prompt "服务端隧道 IPv6" "${ipv6%/*}")")
    { wg_valid_address "$value" && [[ "$value" == *:*/* ]]; } || { tell_warn "IPv6 地址无效"; continue; }
    ipv6="$value"; break
  done
  body=$(wg_build_server_config "$private" "$public" "$ipv4" "$ipv6" "$port" | jq '.enabled=true') || { tell_warn "配置生成失败"; wait_key; return; }
  if ! wg_file_apply_transaction "$WG_SRV_CONF" "$body" true; then
    tell_warn "服务端启动失败, 已恢复旧配置"
    wait_key; return
  fi
  tell_ok "服务端启动完成"
  tell "${SKY}服务端公钥: ${PLAIN}${PURPLE}${public}${PLAIN}"
  tell ""
  if prompt_yes "是否立即添加第一个客户端" "y"; then
    wg_client_add
  fi
  wg_status_server
  wait_key
}

wg_init_client(){
  local host port peer_key body private public ipv4 ipv6 peer4 peer6 value def_p4 def_p6 enable_now=0 previous=""
  ui_title "WireGuard 客户端引导配置"
  local keypair
  keypair=$(wg_keypair) || { tell_warn "密钥生成失败"; wait_key; return; }
  private=${keypair%%|*}; public=${keypair#*|}
  tell "${SKY}本机公钥: ${PLAIN}${PURPLE}${public}${PLAIN}"
  tell "${DIM}可先复制上方本机公钥到服务端添加客户端${PLAIN}"
  echo ""
  while :; do
    host=$(trim_host "$(prompt '服务端地址 (IP/域名)')")
    [ -n "$host" ] && break
    tell_warn "服务端地址不能为空"
  done
  while :; do
    port=$(prompt "服务端端口" "51820")
    is_pos_int "$port" && [ "$port" -le 65535 ] && break
    tell_warn "端口格式无效"
  done
  while :; do
    peer_key=$(prompt "服务端公钥")
    [ -n "$peer_key" ] && wg_valid_pubkey "$peer_key" && [ "$peer_key" != "$public" ] && break
    tell_warn "服务端公钥无效或与本机相同"
  done
  IFS='|' read -r ipv4 ipv6 peer4 peer6 <<<"$(wg_default_address client)"
  while :; do
    value=$(wg_norm_v4 "$(prompt "本机隧道 IPv4" "${ipv4%/*}")")
    { wg_valid_address "$value" && [[ "$value" != *:*/* ]]; } && { ipv4="$value"; break; }
    tell_warn "IPv4 地址无效"
  done
  while :; do
    value=$(wg_norm_v6 "$(prompt "本机隧道 IPv6" "${ipv6%/*}")")
    { wg_valid_address "$value" && [[ "$value" == *:*/* ]]; } && { ipv6="$value"; break; }
    tell_warn "IPv6 地址无效"
  done
  def_p4="${ipv4%.*}.1"
  [ "$def_p4" = "${ipv4%/*}" ] && def_p4="${peer4%/*}"
  while :; do
    value=$(trim_host "$(prompt "服务端隧道 IPv4" "$def_p4")"); value=${value%/*}; value=$(trim_host "$value")
    { [ -n "$value" ] && wg_valid_address "${value}/32" && [[ "$value" != *:* ]]; } || { tell_warn "服务端隧道 IPv4 地址无效"; continue; }
    [ "$value" != "${ipv4%/*}" ] || { tell_warn "服务端隧道 IPv4 不能与本机相同"; continue; }
    peer4="$value"; break
  done
  def_p6="${ipv6%%/*}"; def_p6="${def_p6%:*}:1"
  [ "${def_p6,,}" = "${ipv6%%/*}" ] && def_p6="${peer6%/*}"
  while :; do
    local self6_l=${ipv6%/*}; self6_l=${self6_l,,}
    value=$(trim_host "$(prompt "服务端隧道 IPv6" "$def_p6")"); value=${value%/*}; value=$(trim_host "$value")
    { [ -n "$value" ] && wg_valid_address "${value}/128" && [[ "$value" == *:* ]]; } || { tell_warn "服务端隧道 IPv6 地址无效"; continue; }
    [ "${value,,}" != "$self6_l" ] || { tell_warn "服务端隧道 IPv6 不能与本机相同"; continue; }
    peer6="$value"; break
  done
  if prompt_yes "是否立即启用 WireGuard 出口" "y"; then enable_now=1; fi
  body=$(wg_build_client_config "$private" "$public" "$ipv4" "$ipv6" "$peer4" "$peer6" "$host" "$peer_key" "$port") || { tell_warn "配置生成失败"; wait_key; return; }
  previous=$(state_get exit 2>/dev/null || printf 'direct')
  if [ "$enable_now" = 1 ]; then
    body=$(jq '.enabled=true' <<<"$body") || { tell_warn "配置生成失败"; wait_key; return; }
    state_set exit wireguard || { tell_warn "出口状态写入失败"; wait_key; return; }
    if ! wg_file_apply_transaction "$WG_CLI_CONF" "$body" true; then
      state_set exit "$previous" || true
      apply_config_quiet || true
      tell_warn "WireGuard 出口启用失败, 已恢复原出口"
      wait_key; return
    fi
    [ "$previous" = warp ] && warp_registered && { json_edit "$WARP_CONF" 'del(.started_at)' || true; }
    wg_cli_failover_ep
    tell_ok "客户端配置完成并已启用"
  else
    if ! wg_file_apply_transaction "$WG_CLI_CONF" "$body" false; then
      tell_warn "配置保存失败"
      wait_key; return
    fi
    tell_ok "客户端配置完成(未启用)"
  fi
  wg_status_client
  wait_key
}

wg_edit_address(){
  local conf_file=$1 role=$2 edit4 edit6 body ip4 ip6 peer4 peer6
  [ -f "$conf_file" ] || { tell_warn "请先初始化配置"; wait_key; return; }
  ui_title "修改隧道内网地址"
  tell "IPv4: $(jq -r '.address[0] // ""' "$conf_file")"
  tell "IPv6: $(jq -r '.address[1] // ""' "$conf_file")"
  IFS='|' read -r edit4 edit6 <<<"$(wg_prompt_address "$conf_file")"
  ip4=${edit4%/*}; ip6=${edit6%/*}
  if [ "$role" = server ]; then
    if jq -e --arg ip "$ip4" 'any(.clients[]?; ((.ipv4 // "") | split("/")[0]) == $ip)' "$conf_file" >/dev/null 2>&1; then
      tell_warn "服务端 IPv4 与现有客户端冲突"; wait_key; return
    fi
    if jq -e --arg ip "$ip6" 'any(.clients[]?; ((.ipv6 // "") | split("/")[0] | ascii_downcase) == ($ip | ascii_downcase))' "$conf_file" >/dev/null 2>&1; then
      tell_warn "服务端 IPv6 与现有客户端冲突"; wait_key; return
    fi
  else
    peer4=$(jq -r '.peer_ip // ""' "$conf_file"); peer6=$(jq -r '.peer_ip6 // ""' "$conf_file")
    [ -n "$peer4" ] && [ "$ip4" = "$peer4" ] && { tell_warn "本机 IPv4 不能与服务端隧道 IP 冲突"; wait_key; return; }
    [ -n "$peer6" ] && [ "${ip6,,}" = "${peer6,,}" ] && { tell_warn "本机 IPv6 不能与服务端隧道 IP 冲突"; wait_key; return; }
  fi
  body=$(jq --arg a4 "$edit4" --arg a6 "$edit6" '.address=[$a4,$a6]' "$conf_file") || { tell_warn "地址生成失败"; wait_key; return; }
  if wg_file_apply_transaction "$conf_file" "$body"; then
    tell_ok "地址修改完成"
  else
    tell_warn "保存或应用失败, 已恢复旧配置"
  fi
  wait_key
}

wg_next_client_address(){
  local server4 server6 mask4 mask6 ip4 ip6 o1 o2 o3 o4 ip_int host_bits host_mask net_int bcast_int h scanned=0
  local used4 used6 cand4="" cand6="" base6 n cand_ip6 ip6_l c4 c6_l
  server4=$(jq -r '.address[0] // "10.10.0.1/24"' "$WG_SRV_CONF" 2>/dev/null)
  server6=$(jq -r '.address[1] // "fd00:10::1/64"' "$WG_SRV_CONF" 2>/dev/null)
  ip4=${server4%/*}; mask4=${server4#*/}
  ip6=${server6%/*}; mask6=${server6#*/}
  is_pos_int "$mask4" && [ "$mask4" -le 30 ] || return 1
  is_pos_int "$mask6" && [ "$mask6" -le 128 ] || return 1
  used4=$(jq -r '.clients[]?.ipv4 // empty' "$WG_SRV_CONF" 2>/dev/null | cut -d/ -f1)
  used6=$(jq -r '.clients[]?.ipv6 // empty' "$WG_SRV_CONF" 2>/dev/null | cut -d/ -f1 | tr '[:upper:]' '[:lower:]')
  IFS=. read -r o1 o2 o3 o4 <<<"$ip4"
  ip_int=$(( (o1<<24) | (o2<<16) | (o3<<8) | o4 ))
  host_bits=$((32 - mask4))
  if [ "$host_bits" -eq 31 ]; then host_mask=2147483647; else host_mask=$(( (1 << host_bits) - 1 )); fi
  net_int=$(( ip_int - (ip_int & host_mask) ))
  bcast_int=$(( net_int + host_mask ))
  for ((h=net_int+1; h<bcast_int && scanned<254; h++, scanned++)); do
    c4="$(( (h>>24)&255 )).$(( (h>>16)&255 )).$(( (h>>8)&255 )).$(( h&255 ))"
    [ "$c4" = "$ip4" ] && continue
    grep -Fqx "$c4" <<<"$used4" && continue
    cand4="$c4/$mask4"; break
  done
  [ -n "$cand4" ] || return 1
  ip6_l=$(printf '%s' "$ip6" | tr '[:upper:]' '[:lower:]')
  base6=${ip6%:*}
  for n in $(seq 2 254); do
    cand_ip6="$base6:$n"
    c6_l=$(printf '%s' "$cand_ip6" | tr '[:upper:]' '[:lower:]')
    [ "$c6_l" = "$ip6_l" ] && continue
    grep -Fqx "$c6_l" <<<"$used6" && continue
    cand6="$cand_ip6/$mask6"; break
  done
  [ -n "$cand6" ] || return 1
  printf '%s|%s\n' "$cand4" "$cand6"
}

wg_pick_client_index(){
  local title=$1 out_var=$2 count i row choice
  count=$(jq '(.clients // []) | length' "$WG_SRV_CONF" 2>/dev/null); count=${count:-0}
  [ "$count" -gt 0 ] || { tell_warn "暂无客户端"; wait_key; return 1; }
  while :; do
    ui_title "$title"
    for ((i=0; i<count; i++)); do
      row=$(jq -r --argjson i "$i" '.clients[$i] | "\(.name) | \(.ipv4) | \(.ipv6)"' "$WG_SRV_CONF" 2>/dev/null)
      menu_item "$((i+1))" "$row"
    done
    menu_item 0 "返回"
    choice=$(prompt "请选择")
    [ "$choice" = 0 ] && return 1
    if is_pos_int "$choice" && [ "$choice" -le "$count" ]; then
      printf -v "$out_var" '%d' "$((choice-1))"; return 0
    fi
    tell_warn "输入无效, 请重新选择"; sleep 1
  done
}

wg_prompt_client_v4(){
  local exclude_idx=$1 def=${2%/*} out_var=$3 v4 ip4 srv4
  srv4=$(jq -r '(.address[0]//"")|split("/")[0]' "$WG_SRV_CONF" 2>/dev/null)
  while :; do
    v4=$(wg_norm_v4 "$(prompt "隧道 IPv4" "$def")")
    { wg_valid_address "$v4" && [[ "$v4" != *:*/* ]]; } || { tell_warn "IPv4 地址无效"; continue; }
    ip4=${v4%/*}
    [ -n "$srv4" ] && [ "$ip4" = "$srv4" ] && { tell_warn "客户端 IPv4 与服务端隧道 IP 冲突"; continue; }
    jq -e --arg ip "$ip4" --argjson i "$exclude_idx" 'any((.clients//[])|to_entries[]; .key!=$i and ((.value.ipv4//"")|split("/")[0])==$ip)' "$WG_SRV_CONF" >/dev/null 2>&1 && { tell_warn "IPv4 地址已被其他客户端使用"; continue; }
    printf -v "$out_var" '%s' "$v4"; return 0
  done
}

wg_prompt_client_v6(){
  local exclude_idx=$1 def=${2%/*} out_var=$3 v6 ip6 srv6
  srv6=$(jq -r '(.address[1]//"")|split("/")[0]' "$WG_SRV_CONF" 2>/dev/null)
  while :; do
    v6=$(wg_norm_v6 "$(prompt "隧道 IPv6" "$def")")
    { wg_valid_address "$v6" && [[ "$v6" == *:*/* ]]; } || { tell_warn "IPv6 地址无效"; continue; }
    ip6=${v6%/*}
    [ -n "$srv6" ] && [ "${ip6,,}" = "${srv6,,}" ] && { tell_warn "客户端 IPv6 与服务端隧道 IP 冲突"; continue; }
    jq -e --arg ip "$ip6" --argjson i "$exclude_idx" 'any((.clients//[])|to_entries[]; .key!=$i and ((.value.ipv6//"")|split("/")[0]|ascii_downcase)==($ip|ascii_downcase))' "$WG_SRV_CONF" >/dev/null 2>&1 && { tell_warn "IPv6 地址已被其他客户端使用"; continue; }
    printf -v "$out_var" '%s' "$v6"; return 0
  done
}

wg_prompt_client_pub(){
  local exclude_idx=$1 def=$2 out_var=$3 pk self_pub
  self_pub=$(jq -r '.public_key//""' "$WG_SRV_CONF" 2>/dev/null)
  while :; do
    pk=$(prompt "客户端公钥" "$def")
    [ -n "$pk" ] && wg_valid_pubkey "$pk" && [ "$pk" != "$self_pub" ] || { tell_warn "客户端公钥无效或与本机相同"; continue; }
    jq -e --arg k "$pk" --argjson i "$exclude_idx" 'any((.clients//[])|to_entries[]; .key!=$i and .value.public_key==$k)' "$WG_SRV_CONF" >/dev/null 2>&1 && { tell_warn "客户端公钥已被其他客户端使用"; continue; }
    printf -v "$out_var" '%s' "$pk"; return 0
  done
}

wg_client_add(){
  local name def_name next_addr next_ipv4 next_ipv6 ipv4 ipv6 pub body
  ui_title "添加客户端"
  def_name="client$(( $(jq '(.clients // []) | length' "$WG_SRV_CONF" 2>/dev/null || printf 0) + 1 ))"
  name=$(prompt "客户端名称" "$def_name")
  [ -n "$name" ] || { tell_warn "客户端名称不能为空"; wait_key; return; }
  next_addr=$(wg_next_client_address) || { tell_warn "没有可用的客户端隧道地址"; wait_key; return; }
  IFS='|' read -r next_ipv4 next_ipv6 <<<"$next_addr"
  wg_prompt_client_v4 -1 "$next_ipv4" ipv4
  wg_prompt_client_v6 -1 "$next_ipv6" ipv6
  wg_prompt_client_pub -1 "" pub
  body=$(jq --arg name "$name" --arg ipv4 "$ipv4" --arg ipv6 "$ipv6" --arg pub "$pub"     '.clients = ((.clients // []) + [{name:$name,ipv4:$ipv4,ipv6:$ipv6,public_key:$pub}])' "$WG_SRV_CONF") || { tell_warn "配置生成失败"; wait_key; return; }
  wg_file_apply_transaction "$WG_SRV_CONF" "$body" || { wait_key; return; }
  tell_ok "客户端已添加"; wait_key
}

wg_client_edit(){
  local index name def4 def6 def_pub val body
  wg_pick_client_index "修改客户端" index || return
  while :; do
    { IFS= read -r name; IFS= read -r def4; IFS= read -r def6; IFS= read -r def_pub; } < <(
      jq -r --argjson i "$index" '.clients[$i] | (.name//""),(.ipv4//""),(.ipv6//""),(.public_key//"")' "$WG_SRV_CONF" 2>/dev/null
    )
    ui_title "修改客户端"
    tell "${SKY}名称: ${PLAIN}${WHITE}${name}${PLAIN}"
    tell "${SKY}IPv4: ${PLAIN}${CYAN}${def4}${PLAIN}"
    tell "${SKY}IPv6: ${PLAIN}${CYAN}${def6}${PLAIN}"
    tell "${SKY}公钥: ${PLAIN}${PURPLE}${def_pub}${PLAIN}"
    tell ""
    menu_item 1 "名称"
    menu_item 2 "隧道 IPv4"
    menu_item 3 "隧道 IPv6"
    menu_item 4 "公钥"
    menu_item 0 "返回"
    case $(prompt "请选择") in
      1)
        val=$(prompt "客户端名称" "$name")
        [ -n "$val" ] || { tell_warn "客户端名称不能为空"; wait_key; continue; }
        body=$(jq --argjson i "$index" --arg v "$val" '.clients[$i].name=$v' "$WG_SRV_CONF") || continue
        json_save "$WG_SRV_CONF" "$body" && tell_ok "修改完成" || tell_warn "修改失败"
        wait_key ;;
      2)
        wg_prompt_client_v4 "$index" "$def4" val
        body=$(jq --argjson i "$index" --arg v "$val" '.clients[$i].ipv4=$v' "$WG_SRV_CONF") || continue
        wg_apply_edit "$WG_SRV_CONF" "$body" ;;
      3)
        wg_prompt_client_v6 "$index" "$def6" val
        body=$(jq --argjson i "$index" --arg v "$val" '.clients[$i].ipv6=$v' "$WG_SRV_CONF") || continue
        wg_apply_edit "$WG_SRV_CONF" "$body" ;;
      4)
        wg_prompt_client_pub "$index" "$def_pub" val
        body=$(jq --argjson i "$index" --arg v "$val" '.clients[$i].public_key=$v' "$WG_SRV_CONF") || continue
        wg_apply_edit "$WG_SRV_CONF" "$body" ;;
      0) return ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

wg_client_delete(){
  local index body status count
  while :; do
    wg_pick_client_index "删除客户端" index || return
    prompt_yes "确认删除客户端 $(jq -r ".clients[$index].name" "$WG_SRV_CONF")" || continue
    body=$(jq --argjson i "$index" 'del(.clients[$i])' "$WG_SRV_CONF") || { tell_warn "配置生成失败"; wait_key; continue; }
    if wg_file_apply_transaction "$WG_SRV_CONF" "$body"; then tell_ok "客户端删除完成"
    else status=$?; [ "$status" -eq 2 ] || tell_warn "客户端删除未完成"; fi
    wait_key
    count=$(jq '(.clients // []) | length' "$WG_SRV_CONF" 2>/dev/null)
    [ "${count:-0}" -eq 0 ] && break
  done
}

wg_client_list(){
  local count
  ui_title "客户端列表"
  count=$(jq '(.clients // []) | length' "$WG_SRV_CONF" 2>/dev/null); count=${count:-0}
  if [ "$count" -eq 0 ]; then
    tell "暂无客户端"
  else
    jq -r '.clients | to_entries[] | "\(.key+1). \(.value.name)\nIPv4: \(.value.ipv4)\nIPv6: \(.value.ipv6)\n公钥: \(.value.public_key)"' "$WG_SRV_CONF" 2>/dev/null
  fi
  wait_key
}

wg_server_clients(){
  while :; do
    ui_title "客户端管理"
    menu_item 1 "添加客户端"
    menu_item 2 "修改客户端"
    menu_item 3 "删除客户端"
    menu_item 4 "查看客户端"
    menu_item 0 "返回"
    case $(prompt "请选择") in
      1) wg_client_add ;;
      2) wg_client_edit ;;
      3) wg_client_delete ;;
      4) wg_client_list ;;
      0) return ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

wg_apply_edit(){
  if wg_file_apply_transaction "$1" "$2"; then tell_ok "修改完成"; else tell_warn "修改失败, 已恢复旧配置"; fi
  wait_key
}

wg_edit_server(){
  local value body
  while :; do
    ui_title "修改服务端配置"
    menu_item 1 "监听端口"; menu_item 2 "隧道内网地址"; menu_item 0 "返回"
    case $(prompt "请选择") in
      1)
        value=$(prompt_port u "$(jq -r '.listen_port' "$WG_SRV_CONF")") || continue
        body=$(jq --argjson port "$value" '.listen_port=$port' "$WG_SRV_CONF") || continue
        wg_apply_edit "$WG_SRV_CONF" "$body" ;;
      2) wg_edit_address "$WG_SRV_CONF" server ;;
      0) return ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

wg_edit_client(){
  local value value6 body self_pub self4 self6
  while :; do
    ui_title "修改客户端配置"
    menu_item 1 "服务端地址"; menu_item 2 "服务端端口"; menu_item 3 "服务端公钥"
    menu_item 4 "本机隧道地址"; menu_item 5 "服务端隧道 IP"; menu_item 0 "返回"
    case $(prompt "请选择") in
      1)
        value=$(trim_host "$(prompt '服务端地址' "$(jq -r '.peer_host // ""' "$WG_CLI_CONF")")")
        [ -n "$value" ] || { tell_warn "服务端地址不能为空"; wait_key; continue; }
        body=$(jq --arg host "$value" '.peer_host=$host' "$WG_CLI_CONF") || continue
        wg_apply_edit "$WG_CLI_CONF" "$body" ;;
      2)
        value=$(prompt "服务端端口" "$(jq -r '.peer_port' "$WG_CLI_CONF")")
        is_pos_int "$value" && [ "$value" -le 65535 ] || { tell_warn "端口格式无效"; wait_key; continue; }
        body=$(jq --argjson port "$value" '.peer_port=$port' "$WG_CLI_CONF") || continue
        wg_apply_edit "$WG_CLI_CONF" "$body" ;;
      3)
        value=$(prompt "服务端公钥" "$(jq -r '.peer_public_key // ""' "$WG_CLI_CONF")")
        self_pub=$(jq -r '.public_key // ""' "$WG_CLI_CONF")
        [ -n "$value" ] && wg_valid_pubkey "$value" && [ "$value" != "$self_pub" ] || { tell_warn "服务端公钥无效或与本机相同"; wait_key; continue; }
        body=$(jq --arg key "$value" '.peer_public_key=$key' "$WG_CLI_CONF") || continue
        wg_apply_edit "$WG_CLI_CONF" "$body" ;;
      4) wg_edit_address "$WG_CLI_CONF" client ;;
      5)
        value=$(trim_host "$(prompt "服务端隧道 IPv4" "$(jq -r '.peer_ip // ""' "$WG_CLI_CONF")")"); value=${value%/*}; value=$(trim_host "$value")
        { [ -n "$value" ] && wg_valid_address "${value}/32" && [[ "$value" != *:* ]]; } || { tell_warn "服务端隧道 IPv4 无效"; wait_key; continue; }
        value6=$(trim_host "$(prompt "服务端隧道 IPv6" "$(jq -r '.peer_ip6 // ""' "$WG_CLI_CONF")")"); value6=${value6%/*}; value6=$(trim_host "$value6")
        { [ -n "$value6" ] && wg_valid_address "${value6}/128" && [[ "$value6" == *:* ]]; } || { tell_warn "服务端隧道 IPv6 无效"; wait_key; continue; }
        { IFS= read -r self4; IFS= read -r self6; } < <(jq -r '((.address[0]//"")|split("/")[0]),((.address[1]//"")|split("/")[0])' "$WG_CLI_CONF")
        [ "$value" != "$self4" ] || { tell_warn "服务端隧道 IPv4 不能与本机相同"; wait_key; continue; }
        [ "${value6,,}" != "${self6,,}" ] || { tell_warn "服务端隧道 IPv6 不能与本机相同"; wait_key; continue; }
        body=$(jq --arg ip4 "$value" --arg ip6 "$value6" '.peer_ip=$ip4|.peer_ip6=$ip6' "$WG_CLI_CONF") || continue
        wg_apply_edit "$WG_CLI_CONF" "$body" ;;
      0) return ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

wg_toggle_server(){
  local target=true action="启动" body
  [ -f "$WG_SRV_CONF" ] || { tell_warn "请先初始化服务端"; wait_key; return; }
  wg_srv_enabled && { target=false; action="停用"; }
  body=$(jq --argjson e "$target" '.enabled=$e' "$WG_SRV_CONF") || { tell_warn "配置生成失败"; wait_key; return; }
  if wg_file_apply_transaction "$WG_SRV_CONF" "$body" true; then tell_ok "服务端已${action}"; else tell_warn "${action}失败, 已回滚"; fi
  wait_key
}

wg_toggle_client(){
  local enabled previous body
  [ -f "$WG_CLI_CONF" ] || { tell_warn "请先初始化客户端"; wait_key; return; }
  previous=$(state_get exit) || { tell_warn "出口状态读取失败"; wait_key; return; }
  enabled=$(wg_cli_enabled && printf true || printf false)
  if [ "$enabled" = true ]; then
    body=$(jq '.enabled=false' "$WG_CLI_CONF") || { tell_warn "配置生成失败"; wait_key; return; }
    [ "$previous" = wireguard ] && { state_set exit direct || { tell_warn "出口状态更新失败"; wait_key; return; }; }
    if wg_file_apply_transaction "$WG_CLI_CONF" "$body" true; then
      tell_ok "客户端已停用"
    else
      [ "$previous" = wireguard ] && state_set exit "$previous" || true
      tell_warn "停用失败, 已回滚"
    fi
  else
    [ -n "$(jq -r '.peer_public_key // ""' "$WG_CLI_CONF")" ] || { tell_warn "请先配置服务端公钥"; wait_key; return; }
    if [ "$previous" != direct ] && [ "$previous" != wireguard ]; then
      prompt_yes "当前 $(exit_label) 正在接管网络.
启动 WireGuard 客户端后, 网络出口将切换至 WireGuard, 并停止当前接管.
是否切换" || return
    fi
    body=$(jq '.enabled=true' "$WG_CLI_CONF") || { tell_warn "配置生成失败"; wait_key; return; }
    state_set exit wireguard || { tell_warn "出口状态更新失败"; wait_key; return; }
    if wg_file_apply_transaction "$WG_CLI_CONF" "$body" true; then
      [ "$previous" = warp ] && warp_registered && { json_edit "$WARP_CONF" 'del(.started_at)' || true; }
      wg_cli_failover_ep
      tell_ok "客户端已启动"
    else
      state_set exit "$previous" || true
      tell_warn "启动失败, 已回滚"
    fi
  fi
  wait_key
}

wg_delete_server(){
  local was_active=0
  ui_clear
  [ -f "$WG_SRV_CONF" ] || { tell_warn "未配置 WireGuard 服务端"; wait_key; return; }
  wg_srv_enabled && was_active=1
  prompt_yes "确认删除 WireGuard 服务端配置" || return
  rm -f "$WG_SRV_CONF" || { tell_warn "服务端配置删除失败"; wait_key; return; }
  if [ "$was_active" = 1 ]; then
    apply_config || { tell_warn "配置已删除, 但应用更新失败"; wait_key; return; }
  fi
  tell_ok "服务端配置删除完成"
  wait_key
}

wg_delete_client(){
  local was_active=0 previous_exit=""
  ui_clear
  [ -f "$WG_CLI_CONF" ] || { tell_warn "未配置 WireGuard 客户端"; wait_key; return; }
  wg_cli_enabled && was_active=1
  prompt_yes "确认删除 WireGuard 客户端配置" || return
  previous_exit=$(state_get exit) || { tell_warn "出口状态读取失败, 取消删除"; wait_key; return; }
  if [ "$previous_exit" = wireguard ]; then
    state_set exit direct || { tell_warn "出口状态更新失败, 未删除配置"; wait_key; return; }
  fi
  rm -f "$WG_CLI_CONF" || { tell_warn "客户端配置删除失败"; wait_key; return; }
  if [ "$previous_exit" = wireguard ] || [ "$was_active" = 1 ]; then
    apply_config || { tell_warn "配置已删除, 但应用更新失败"; wait_key; return; }
  fi
  tell_ok "客户端配置删除完成"
  wait_key
}

# ------------------------------------------------------------------------------
# Module : 85_warp.sh
# Layer  : WARP Domain
# Purpose: Cloudflare WARP API, account registration/rollback, tunnel trace, and menu
# ------------------------------------------------------------------------------

WARP_HTTP_CODE=000
WARP_API_INTERFACE=""
WARP_API_FAMILY=""
WARP_TUNNEL_ADDRESS=""
WARP_LAST_TRACE=""
WARP_START_ERROR=""

warp_registered(){
  [ -s "$WARP_CONF" ] && jq -e '.id and .token and .private_key and .config.peers[0].public_key and .config.peers[0].endpoint.host and (.config.interface.addresses.v4 or .config.interface.addresses.v6)' "$WARP_CONF" >/dev/null 2>&1
}

warp_normalize_endpoint(){
  local file=$1 tmp
  [ -s "$file" ] || return 1
  tmp="${file}.norm"
  if jq 'if (.config.peers[0].endpoint.host // "") != "" and (.config.peers[0].endpoint.port // null) == null and (.config.peers[0].endpoint.host|test(":\\d+$")) then
        .config.peers[0].endpoint as $e |
        ($e.host | capture("^(?<host>.*):(?<port>[0-9]+)$")) as $hp |
        .config.peers[0].endpoint.host=($hp.host | gsub("^\\[|\\]$"; "")) |
        .config.peers[0].endpoint.port=($hp.port|tonumber)
      else . end' "$file" >"$tmp" 2>/dev/null && mv -f "$tmp" "$file"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

warp_transport_select(){
  if probe_network_stack; then save_net_cache || true; fi
  WARP_API_INTERFACE=""
  WARP_API_FAMILY=""
  if [ -n "$NET_IPV4" ] && [ -n "$NET_IF_V4" ]; then
    WARP_API_FAMILY=4
    WARP_API_INTERFACE="$NET_IF_V4"
  elif [ -n "$NET_IPV6" ] && [ -n "$NET_IF_V6" ]; then
    WARP_API_FAMILY=6
    WARP_API_INTERFACE="$NET_IF_V6"
  else
    return 1
  fi
  return 0
}

warp_api_alternate_transport(){
  if [ "$WARP_API_FAMILY" = 4 ] && [ -n "$NET_IPV6" ] && [ -n "$NET_IF_V6" ]; then
    WARP_API_FAMILY=6
    WARP_API_INTERFACE="$NET_IF_V6"
    return 0
  fi
  if [ "$WARP_API_FAMILY" = 6 ] && [ -n "$NET_IPV4" ] && [ -n "$NET_IF_V4" ]; then
    WARP_API_FAMILY=4
    WARP_API_INTERFACE="$NET_IF_V4"
    return 0
  fi
  return 1
}

warp_tunnel_select(){
  local host=$1 prefer resolved resolved4="" resolved6="" ep4 ep6
  prefer=$(warp_config_get '.tunnel_family // empty')
  WARP_TUNNEL_ADDRESS=""
  if [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    resolved4="$host"
  elif [[ "$host" == *:* ]]; then
    resolved6="$host"
  else
    resolved=$(resolve_addresses "$host" 2>/dev/null || true)
    resolved4=$(awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/{print;exit}' <<<"$resolved")
    resolved6=$(awk '/:/{print;exit}' <<<"$resolved")
  fi
  if [ -z "$resolved4" ]; then
    ep4=$(warp_config_get '.config.peers[0].endpoint.v4 // empty'); ep4=${ep4%:*}
    [[ "$ep4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && resolved4="$ep4"
  fi
  if [ -z "$resolved6" ]; then
    ep6=$(warp_config_get '.config.peers[0].endpoint.v6 // empty'); ep6=${ep6%]:*}; ep6=${ep6#\[}
    [[ "$ep6" == *:* ]] && resolved6="$ep6"
  fi
  if [ "$prefer" = 6 ]; then
    if [ -n "$resolved6" ] && [ -n "$NET_IPV6" ] && [ -n "$NET_IF_V6" ]; then
      WARP_TUNNEL_ADDRESS="$resolved6"; return 0
    elif [ -n "$resolved4" ] && [ -n "$NET_IPV4" ] && [ -n "$NET_IF_V4" ]; then
      WARP_TUNNEL_ADDRESS="$resolved4"; return 0
    fi
  else
    if [ -n "$resolved4" ] && [ -n "$NET_IPV4" ] && [ -n "$NET_IF_V4" ]; then
      WARP_TUNNEL_ADDRESS="$resolved4"; return 0
    elif [ -n "$resolved6" ] && [ -n "$NET_IPV6" ] && [ -n "$NET_IF_V6" ]; then
      WARP_TUNNEL_ADDRESS="$resolved6"; return 0
    fi
  fi
  return 1
}

warp_api_request_once(){
  local method=$1 url=$2 token=${3:-} body=${4:-} out=$5 code curl_rc api_ip=""
  WARP_HTTP_CODE=000
  [ -n "$out" ] || return 2
  if [ -n "$WARP_API_FAMILY" ]; then
    api_ip=$(resolve_addresses "api.cloudflareclient.com" 2>/dev/null | if [ "$WARP_API_FAMILY" = 4 ]; then awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/{print;exit}'; else awk '/:/{print;exit}'; fi)
    [ -n "$api_ip" ] && {
      if [ "$WARP_API_FAMILY" = 6 ]; then api_ip="[${api_ip}]"; fi
    }
  fi
  if [ "$method" = POST ]; then
    local args=(-sS --location --tlsv1.3 --connect-timeout 8 --max-time 20 -o "$out" -w '%{http_code}' -X POST "$url" \
      -H 'User-Agent: okhttp/3.12.1' -H 'CF-Client-Version: a-6.10-2158' \
      -H 'Content-Type: application/json' --data "$body")
    [ -n "$WARP_API_FAMILY" ] && args=("-$WARP_API_FAMILY" "${args[@]}")
    [ -n "$WARP_API_INTERFACE" ] && args+=( --interface "$WARP_API_INTERFACE" )
    [ -n "$api_ip" ] && args+=( --resolve "api.cloudflareclient.com:443:${api_ip}" )
    code=$(curl "${args[@]}" 2>/dev/null); curl_rc=$?
  else
    local args=(-sS --location --tlsv1.3 --connect-timeout 8 --max-time 15 -o "$out" -w '%{http_code}' -X "$method" "$url" \
      -H 'User-Agent: okhttp/3.12.1' -H 'CF-Client-Version: a-6.10-2158')
    [ -n "$token" ] && args+=( -H "Authorization: Bearer $token" )
    [ -n "$WARP_API_FAMILY" ] && args=("-$WARP_API_FAMILY" "${args[@]}")
    [ -n "$WARP_API_INTERFACE" ] && args+=( --interface "$WARP_API_INTERFACE" )
    [ -n "$api_ip" ] && args+=( --resolve "api.cloudflareclient.com:443:${api_ip}" )
    code=$(curl "${args[@]}" 2>/dev/null); curl_rc=$?
  fi
  [ "$curl_rc" -eq 0 ] || { WARP_HTTP_CODE=000; return 1; }
  WARP_HTTP_CODE=$code
  [[ "$code" =~ ^2[0-9][0-9]$ ]]
}

warp_api_request(){
  local saved_family=$WARP_API_FAMILY saved_interface=$WARP_API_INTERFACE
  if warp_api_request_once "$@"; then return 0; fi
  if warp_api_alternate_transport; then
    if warp_api_request_once "$@"; then return 0; fi
  fi
  WARP_API_FAMILY=$saved_family
  WARP_API_INTERFACE=$saved_interface
  return 1
}

warp_make_body(){
  local public=$1 install_id=${2:-} fcm tos
  [ "${#install_id}" -eq 22 ] || return 1
  fcm="${install_id}:APA91b$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 134)"
  tos=$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')
  jq -n --arg key "$public" --arg iid "$install_id" --arg fcm "$fcm" --arg tos "$tos" \
    '{key:$key,install_id:$iid,fcm_token:$fcm,tos:$tos,model:"PC",serial_number:$iid,locale:"zh_CN"}'
}

warp_refresh(){
  warp_registered || return 1
  local id token tmp current mode registered_at private public iid old_tf
  mode=$(warp_mode_get)
  warp_transport_select || return 1
  id=$(warp_config_get '.id'); token=$(warp_config_get '.token')
  [ -n "$id" ] && [ -n "$token" ] || return 1
  tmp=$(mktemp) || return 1
  register_cleanup "$tmp"
  if ! warp_api_request GET "$WARP_API/$id" "$token" '' "$tmp"; then
    cleanup_release "$tmp"; return 1
  fi
  warp_normalize_endpoint "$tmp" || true
  jq -e --arg id "$id" '.id==$id and .config.peers[0].public_key and .config.peers[0].endpoint.host and (.config.peers[0].endpoint.port|tonumber) and (.config.interface.addresses.v4 or .config.interface.addresses.v6)' "$tmp" >/dev/null 2>&1 || { cleanup_release "$tmp"; return 1; }
  current=$(cat "$WARP_CONF") || { cleanup_release "$tmp"; return 1; }
  registered_at=$(jq -r '.registered_at // empty' <<<"$current")
  private=$(jq -r '.private_key // empty' <<<"$current")
  public=$(jq -r '.public_key // empty' <<<"$current")
  iid=$(jq -r '.install_id // empty' <<<"$current")
  old_tf=$(jq -r '.tunnel_family // empty' <<<"$current")
  register_cleanup "$tmp.new"
  jq --arg pk "$private" --arg pub "$public" --arg iid "$iid" --arg mode "$mode" --arg registered "$registered_at" --arg token "$token" --arg tf "$old_tf" \
    '. + {token:$token,private_key:$pk,public_key:$pub,install_id:$iid,warp_mode:$mode,registered_at:$registered} | if $tf != "" then .tunnel_family = $tf else . end' "$tmp" >"$tmp.new" 2>/dev/null || { cleanup_release "$tmp" "$tmp.new"; return 1; }
  install -m600 "$tmp.new" "$WARP_CONF" || { cleanup_release "$tmp" "$tmp.new"; return 1; }
  cleanup_release "$tmp" "$tmp.new"
}

warp_mode_get(){
  local mode; mode=$(warp_config_get '.warp_mode // "dual"')
  case "$mode" in ipv4|ipv6|dual) printf '%s' "$mode" ;; *) printf '%s' dual ;; esac
}

warp_mode_label(){ case "$(warp_mode_get)" in ipv4) printf 'IPv4' ;; ipv6) printf 'IPv6' ;; *) printf '双栈' ;; esac; }

warp_config_get(){ jq -r "$1" "$WARP_CONF" 2>/dev/null; }

warp_reserved_hex(){
  local client_id cid_b64 cid_pad hex=""
  client_id=$(warp_config_get '.config.client_id // empty')
  [ -n "$client_id" ] || return 0
  cid_b64=$(printf '%s' "$client_id" | tr -d '[:space:]' | tr '_-' '/+')
  cid_pad=$(( (4 - ${#cid_b64}%4) % 4 ))
  [ "$cid_pad" -gt 0 ] && cid_b64="${cid_b64}$(printf '%*s' "$cid_pad" '' | tr ' ' '=')"
  hex=$(printf '%s' "$cid_b64" | base64 -d 2>/dev/null | od -An -tx1 -N3 2>/dev/null | tr -d ' \n')
  [[ "$hex" =~ ^[0-9a-fA-F]{6}$ ]] && [ "$hex" != "000000" ] && printf '%s' "$hex"
}

warp_resolve_params(){
  local mode private peer addr4 addr6 host endpoint_host port a4="" a6="" allowed_csv=""
  mode=$(warp_mode_get)
  private=$(warp_config_get '.private_key')
  peer=$(warp_config_get '.config.peers[0].public_key')
  addr4=$(warp_config_get '.config.interface.addresses.v4')
  addr6=$(warp_config_get '.config.interface.addresses.v6')
  host=$(warp_config_get '.config.peers[0].endpoint.host')
  port=$(warp_config_get '.config.peers[0].endpoint.port')
  [ -n "$private" ] && [ -n "$peer" ] && [ -n "$host" ] && is_pos_int "$port" || return 1
  host=${host#\[}; host=${host%\]}
  warp_tunnel_select "$host" || return 1
  endpoint_host="$WARP_TUNNEL_ADDRESS"
  [ -n "$endpoint_host" ] || return 1
  case "$mode" in
    ipv4) [ -n "$addr4" ] || return 1; a4="${addr4}/32"; allowed_csv="0.0.0.0/0" ;;
    ipv6) [ -n "$addr6" ] || return 1; a6="${addr6}/128"; allowed_csv="::/0" ;;
    dual) [ -n "$addr4" ] && [ -n "$addr6" ] || return 1; a4="${addr4}/32"; a6="${addr6}/128"; allowed_csv="0.0.0.0/0, ::/0" ;;
    *) return 1 ;;
  esac
  jq -cn --arg mode "$mode" --arg private "$private" --arg peer "$peer" \
    --arg a4 "$a4" --arg a6 "$a6" --arg host "$endpoint_host" --argjson port "$port" --arg allowed "$allowed_csv" \
    '{mode:$mode,private_key:$private,peer_public_key:$peer,addr4:$a4,addr6:$a6,endpoint_host:$host,port:$port,allowed_csv:$allowed}'
}

warp_status(){
  if ! warp_registered; then echo unconfigured; return; fi
  if [ "$(state_get exit 2>/dev/null)" = warp ] && systemctl is-active --quiet sing-box 2>/dev/null && ip link show "$WARP_IF" >/dev/null 2>&1; then
    echo running
  else
    echo stopped
  fi
}

warp_register(){
  local new_ip_target=${1:-}
  case "$new_ip_target" in ipv4|ipv6|dual) ;; *) return 1 ;; esac
  warp_transport_select || { tell_warn "没有可用的 WARP 上游网络"; return 1; }
  local old_id old_token keypair private public body response_file refresh_file registration_id registration_token api_error
  local register_ok=0 attempt=1 warp_install_id
  WARP_PENDING_DELETE_ID=""
  WARP_PENDING_DELETE_TOKEN=""
  mkdir -p "$WARP_DIR" && chmod 700 "$WARP_DIR" || { tell_warn "目录创建失败"; return 1; }
  old_id=$(warp_config_get '.id'); old_token=$(warp_config_get '.token')
  keypair=$(wg_keypair) || { tell_warn "WireGuard 密钥生成失败"; return 1; }
  private=${keypair%%|*}; public=${keypair#*|}
  response_file=$(mktemp) || { tell_warn "临时文件创建失败"; return 1; }
  register_cleanup "$response_file"
  warp_install_id=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 22)
  [ "${#warp_install_id}" -eq 22 ] || { cleanup_release "$response_file"; tell_warn "安装 ID 生成失败"; return 1; }
  while [ "$attempt" -le 8 ]; do
    body=$(warp_make_body "$public" "$warp_install_id") || { attempt=$((attempt+1)); continue; }
    : >"$response_file"
    tell "注册 ${attempt}/8 ..."
    if warp_api_request POST "$WARP_API" '' "$body" "$response_file"; then
      registration_id=$(jq -r '.id // empty' "$response_file" 2>/dev/null)
      registration_token=$(jq -r '.token // empty' "$response_file" 2>/dev/null)
      if [ -n "$registration_id" ] && [ -n "$registration_token" ]; then
        warp_normalize_endpoint "$response_file" || true
        if ! jq -e '.config.peers[0].public_key and .config.peers[0].endpoint.host and (.config.peers[0].endpoint.port|tonumber) and (.config.interface.addresses.v4 or .config.interface.addresses.v6)' "$response_file" >/dev/null 2>&1; then
          refresh_file=$(mktemp)
          register_cleanup "$refresh_file"
          if warp_api_request GET "$WARP_API/$registration_id" "$registration_token" '' "$refresh_file"; then
            warp_normalize_endpoint "$refresh_file" || true
            if jq -e --arg id "$registration_id" '.id==$id and .config.peers[0].public_key and .config.peers[0].endpoint.host and (.config.peers[0].endpoint.port|tonumber) and (.config.interface.addresses.v4 or .config.interface.addresses.v6)' "$refresh_file" >/dev/null 2>&1; then
              jq --arg token "$registration_token" '.token=$token' "$refresh_file" >"$response_file.new" 2>/dev/null && mv -f "$response_file.new" "$response_file"
            fi
          fi
          cleanup_release "$refresh_file"
          rm -f "$response_file.new"
        fi
        if jq -e '.account and .id and .token and .config.peers[0].public_key and .config.peers[0].endpoint.host and (.config.peers[0].endpoint.port|tonumber) and (.config.interface.addresses.v4 or .config.interface.addresses.v6)' "$response_file" >/dev/null 2>&1; then
          register_ok=1
          break
        fi
      fi
    fi
    if [ "$attempt" -lt 8 ]; then sleep $((attempt < 4 ? attempt : 3)); fi
    attempt=$((attempt+1))
  done
  if [ "$register_ok" != 1 ]; then
    api_error=$(jq -r 'if .error.message then .error.message elif .errors and (.errors|type=="array") then ([.errors[]? | if .message then ((.code|tostring)+" "+.message) else tostring end] | join("; ")) elif .message then .message else empty end' "$response_file" 2>/dev/null)
    cleanup_release "$response_file"
    if [ "$WARP_HTTP_CODE" = 000 ]; then
      tell_warn "注册失败: 无法连接 Cloudflare"
    elif [ -n "$api_error" ]; then
      tell_warn "注册失败: HTTP $WARP_HTTP_CODE $api_error"
    else
      tell_warn "注册失败: HTTP $WARP_HTTP_CODE"
    fi
    return 1
  fi
  if [ -f "$WARP_CONF" ]; then
    cp -p "$WARP_CONF" "${WARP_CONF}.warp_pre_register.bak"
    WARP_PRE_REG_BAK="${WARP_CONF}.warp_pre_register.bak"
  fi
  if ! jq --arg pk "$private" --arg pub "$public" --arg iid "$warp_install_id" --arg mode "$new_ip_target" '{id:.id,token:.token,private_key:$pk,public_key:$pub,install_id:$iid,account:.account,config:.config,warp_mode:$mode,registered_at:(now|todateiso8601)}' "$response_file" | json_write "$WARP_CONF"; then
    cleanup_release "$response_file"
    if [ -n "$WARP_PRE_REG_BAK" ] && [ -f "$WARP_PRE_REG_BAK" ]; then
      cp -p "$WARP_PRE_REG_BAK" "$WARP_CONF" 2>/dev/null || true
      rm -f "$WARP_PRE_REG_BAK"
    fi
    WARP_PRE_REG_BAK=""
    tell_warn "配置保存失败"; return 1
  fi
  cleanup_release "$response_file"
  if [ -n "$old_id" ] && [ -n "$old_token" ] && [ "$old_id" != "$(warp_config_get '.id')" ]; then
    WARP_PENDING_DELETE_ID="$old_id"
    WARP_PENDING_DELETE_TOKEN="$old_token"
  fi
  tell_ok "注册成功"
}

warp_trace(){
  local family=$1 res ip loc colo warp
  case "$family" in
    4) res=$(curl -4 --noproxy '*' -fsS --connect-timeout 5 --max-time 8 "$WARP_TRACE" 2>/dev/null) || return 1 ;;
    6) res=$(curl -6 --noproxy '*' -fsS --connect-timeout 5 --max-time 8 "$WARP_TRACE" 2>/dev/null) || return 1 ;;
    *) return 2 ;;
  esac
  res=${res//$'\r'/}
  ip=$(awk -F= '$1=="ip"{print $2;exit}' <<<"$res"); loc=$(awk -F= '$1=="loc"{print $2;exit}' <<<"$res"); colo=$(awk -F= '$1=="colo"{print $2;exit}' <<<"$res"); warp=$(awk -F= '$1=="warp"{print $2;exit}' <<<"$res")
  [ -n "$ip" ] || return 1; printf '%s\t%s\t%s\t%s\n' "$ip" "$loc" "$colo" "$warp"
}

warp_exit_ok(){
  local mode=${1:-$(warp_mode_get)} info4 info6 w4 w6 dual_out attempt=0
  WARP_LAST_TRACE=""
  while [ "$attempt" -lt 3 ]; do
    case "$mode" in
      ipv4)
        info4=$(warp_trace 4) || info4=
        w4=$(cut -f4 <<<"$info4")
        if [ "$w4" = on ] || [ "$w4" = plus ]; then return 0; fi
        if [ -n "$info4" ]; then WARP_LAST_TRACE="IPv4 未走 WARP (warp=${w4:-off})"; else WARP_LAST_TRACE="IPv4 探测超时, 请检查宿主机 UDP 2408 或 journalctl -u sing-box"; fi
        ;;
      ipv6)
        info6=$(warp_trace 6) || info6=
        w6=$(cut -f4 <<<"$info6")
        if [ "$w6" = on ] || [ "$w6" = plus ]; then return 0; fi
        if [ -n "$info6" ]; then WARP_LAST_TRACE="IPv6 未走 WARP (warp=${w6:-off})"; else WARP_LAST_TRACE="IPv6 探测超时, 请检查宿主机 UDP 2408 或 journalctl -u sing-box"; fi
        ;;
      dual)
        dual_out=$(
          t4=""; t6=""; p4=""; p6=""
          trap 'kill_tree "$p4"; kill_tree "$p6"; rm -f "$t4" "$t6"' EXIT
          t4=$(mktemp) || exit 1; t6=$(mktemp) || exit 1
          trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
          warp_trace 4 >"$t4" 2>/dev/null & p4=$!
          warp_trace 6 >"$t6" 2>/dev/null & p6=$!
          wait "$p4" "$p6" 2>/dev/null || true
          printf '%s\n%s\n' "$(cut -f4 "$t4" 2>/dev/null)" "$(cut -f4 "$t6" 2>/dev/null)"
        )
        w4=$(sed -n '1p' <<<"$dual_out"); w6=$(sed -n '2p' <<<"$dual_out")
        if { [ "$w4" = on ] || [ "$w4" = plus ]; } && { [ "$w6" = on ] || [ "$w6" = plus ]; }; then return 0; fi
        WARP_LAST_TRACE="IPv4=${w4:-超时}, IPv6=${w6:-超时}"
        ;;
      *) return 1 ;;
    esac
    attempt=$((attempt+1))
    [ "$attempt" -lt 3 ] && sleep 2
  done
  return 1
}

warp_show_exit(){
  local mode trace_both info4 info6 ip4 ip6 loc4 loc6 colo4 colo6 warp4 warp6
  mode=$(warp_mode_get)
  trace_both=$(
    t4=""; t6=""; p4=""; p6=""
    trap 'kill_tree "$p4"; kill_tree "$p6"; rm -f "$t4" "$t6"' EXIT
    t4=$(mktemp) || exit 1; t6=$(mktemp) || exit 1
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    warp_trace 4 >"$t4" 2>/dev/null & p4=$!
    warp_trace 6 >"$t6" 2>/dev/null & p6=$!
    wait "$p4" "$p6" 2>/dev/null || true
    printf '%s\n%s\n' "$(cat "$t4" 2>/dev/null)" "$(cat "$t6" 2>/dev/null)"
  )
  info4=$(sed -n '1p' <<<"$trace_both")
  info6=$(sed -n '2p' <<<"$trace_both")
  ip4=$(cut -f1 <<<"$info4"); loc4=$(cut -f2 <<<"$info4"); colo4=$(cut -f3 <<<"$info4"); warp4=$(cut -f4 <<<"$info4")
  ip6=$(cut -f1 <<<"$info6"); loc6=$(cut -f2 <<<"$info6"); colo6=$(cut -f3 <<<"$info6"); warp6=$(cut -f4 <<<"$info6")
  tell "${SKY}当前出口: ${PLAIN}${YELLOW}$(warp_mode_label)${PLAIN}"
  case "$mode" in
    ipv4) tell "${SKY}IPv4: ${PLAIN}${CYAN}${ip4:-获取失败}${PLAIN} ${SKY}|${PLAIN} ${WHITE}${loc4:-??}${PLAIN} ${SKY}|${PLAIN} ${PURPLE}${colo4:-未知}${PLAIN} ${SKY}|${PLAIN} ${GREEN}CF WARP=${warp4:-off}${PLAIN}"; tell "${SKY}IPv6: ${PLAIN}${CYAN}${ip6:-获取失败}${PLAIN} ${SKY}|${PLAIN} ${WHITE}${loc6:-??}${PLAIN} ${SKY}|${PLAIN} ${PURPLE}${colo6:-未知}${PLAIN} ${SKY}|${PLAIN} ${YELLOW}本机直连${PLAIN}" ;;
    ipv6) tell "${SKY}IPv4: ${PLAIN}${CYAN}${ip4:-获取失败}${PLAIN} ${SKY}|${PLAIN} ${WHITE}${loc4:-??}${PLAIN} ${SKY}|${PLAIN} ${PURPLE}${colo4:-未知}${PLAIN} ${SKY}|${PLAIN} ${YELLOW}本机直连${PLAIN}"; tell "${SKY}IPv6: ${PLAIN}${CYAN}${ip6:-获取失败}${PLAIN} ${SKY}|${PLAIN} ${WHITE}${loc6:-??}${PLAIN} ${SKY}|${PLAIN} ${PURPLE}${colo6:-未知}${PLAIN} ${SKY}|${PLAIN} ${GREEN}CF WARP=${warp6:-off}${PLAIN}" ;;
    dual) tell "${SKY}IPv4: ${PLAIN}${CYAN}${ip4:-获取失败}${PLAIN} ${SKY}|${PLAIN} ${WHITE}${loc4:-??}${PLAIN} ${SKY}|${PLAIN} ${PURPLE}${colo4:-未知}${PLAIN} ${SKY}|${PLAIN} ${GREEN}CF WARP=${warp4:-off}${PLAIN}"; tell "${SKY}IPv6: ${PLAIN}${CYAN}${ip6:-获取失败}${PLAIN} ${SKY}|${PLAIN} ${WHITE}${loc6:-??}${PLAIN} ${SKY}|${PLAIN} ${PURPLE}${colo6:-未知}${PLAIN} ${SKY}|${PLAIN} ${GREEN}CF WARP=${warp6:-off}${PLAIN}" ;;
  esac
  if [ -n "$ip4$ip6" ]; then tell_ok "已获取出口 IP"; else tell_warn "出口 IP 获取失败"; fi
}

warp_fetch_exit(){
  ui_title "WARP 出口"
  local choice mode old_response was_running=0 cur_exit rc=0
  if ! warp_registered; then
    tell "当前状态: ${DIM}未注册${PLAIN}"
    tell ""
    prompt_yes "开始注册" "y" || return
  else
    if [ "$(warp_status)" = running ]; then
      was_running=1
      warp_show_exit
      tell ""
      prompt_yes "是否重新获取出口" "n" || return
    else
      tell "当前状态: ${YELLOW}未启用${PLAIN}"
      tell ""
    fi
  fi
  menu_item 1 "IPv4"
  menu_item 2 "IPv6"
  menu_item 3 "双栈"
  menu_item 0 "返回"
  tell ""
  while :; do
    choice=$(prompt "请选择")
    case "$choice" in
      1) mode=ipv4; break ;;
      2)
        if ! kernel_ipv6_enabled; then tell_warn "当前系统内核未启用 IPv6, 仅支持 WARP IPv4 模式"; sleep 1
        else mode=ipv6; break; fi ;;
      3)
        if ! kernel_ipv6_enabled; then tell_warn "当前系统内核未启用 IPv6, 仅支持 WARP IPv4 模式"; sleep 1
        else mode=dual; break; fi ;;
      0) return 0 ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
    ui_title "WARP 出口"
    menu_item 1 "IPv4"; menu_item 2 "IPv6"; menu_item 3 "双栈"; menu_item 0 "返回"
    tell ""
  done
  cur_exit=$(state_get exit 2>/dev/null || echo direct)
  if [ "$cur_exit" != direct ] && [ "$cur_exit" != warp ]; then
    prompt_yes "当前 $(exit_label) 正在接管网络.
获取并启动 WARP 后, 网络出口将切换至 WARP, 并停止当前接管.
是否切换" || return 0
  fi
  tell "正在获取新的 WARP $(case "$mode" in ipv4) printf 'IPv4';; ipv6) printf 'IPv6';; dual) printf '双栈';; esac) 出口..."
  if warp_register "$mode"; then
    tell "正在获取 WARP 出口 IP..."
    warp_start_apply force skip_confirm
    rc=$?
    if [ "$rc" -eq 0 ]; then
      ui_title "WARP 出口"
      tell ""
      tell_ok "已获取新的 WARP $(warp_mode_label) 出口 IP"
      tell ""
      warp_show_exit
      rm -f "${WARP_CONF}.warp_pre_register.bak"
      WARP_PRE_REG_BAK=""
      if [ -n "$WARP_PENDING_DELETE_ID" ] && [ -n "$WARP_PENDING_DELETE_TOKEN" ]; then
        old_response=$(mktemp) || old_response=
        if [ -n "$old_response" ]; then
          register_cleanup "$old_response"
          warp_api_request DELETE "$WARP_API/$WARP_PENDING_DELETE_ID" "$WARP_PENDING_DELETE_TOKEN" '' "$old_response" || true
          cleanup_release "$old_response"
        fi
        WARP_PENDING_DELETE_ID=""
        WARP_PENDING_DELETE_TOKEN=""
      fi
    else
      tell_warn "${WARP_START_ERROR:-新 WARP 出口启用失败}"
      if [ -f "${WARP_CONF}.warp_pre_register.bak" ]; then
        cp -p "${WARP_CONF}.warp_pre_register.bak" "$WARP_CONF" && tell "已回滚至旧 WARP 配置"
        rm -f "${WARP_CONF}.warp_pre_register.bak"
        WARP_PRE_REG_BAK=""; WARP_PENDING_DELETE_ID=""; WARP_PENDING_DELETE_TOKEN=""
        if [ "$was_running" = 1 ]; then
          if state_set exit warp && apply_config_quiet; then
            tell_ok "已恢复原 WARP 出口"
          else
            tell_warn "旧 WARP 配置已还原, 但自动恢复失败, 请手动启用"
          fi
        fi
      else
        WARP_PRE_REG_BAK=""; WARP_PENDING_DELETE_ID=""; WARP_PENDING_DELETE_TOKEN=""
      fi
      [ "$was_running" != 1 ] && [ "$(state_get exit 2>/dev/null)" = warp ] && { state_set exit direct || true; apply_config_quiet || true; }
    fi
  else
    tell_warn "获取新的 WARP 出口 IP 失败"
    wait_key
    return
  fi
  wait_key
}

warp_stop(){
  local previous
  ui_title "WARP"; tell "正在停止..."
  previous=$(state_get exit) || previous=direct
  if [ "$previous" = warp ]; then
    state_set exit direct || { tell_warn "出口状态更新失败"; wait_key; return 1; }
    if ! apply_config_quiet; then
      state_set exit warp || true
      tell_warn "sing-box 停止 WARP 失败, 已恢复状态"; wait_key; return 1
    fi
  fi
  warp_registered && { json_edit "$WARP_CONF" 'del(.started_at)' || true; }
  tell_ok "已停止"
  wait_key
}

warp_start_apply(){
  local force=${1:-} skip_confirm=${2:-}
  WARP_START_ERROR=""
  warp_registered || { WARP_START_ERROR="请先注册 WARP"; return 1; }
  if [ "$force" != force ]; then
    if ! warp_refresh; then WARP_START_ERROR="WARP 注册信息刷新失败, 已停止启动(拒绝使用过期配置)"; return 1; fi
  fi
  local previous mode previous_wg=0 old_started old_tf apply_rc=0 alt_tf
  mode=$(warp_mode_get)
  if ! kernel_ipv6_enabled && [ "$mode" != ipv4 ]; then
    WARP_START_ERROR="当前系统内核未启用 IPv6, 无法启用 WARP $(warp_mode_label) 模式"
    return 1
  fi
  warp_transport_select || { WARP_START_ERROR="没有可用的 WARP 上游网络, 无法启用 WARP"; return 1; }
  previous=$(state_get exit) || { WARP_START_ERROR="出口状态读取失败"; return 1; }
  if [ "$previous" = warp ] && { [ "$force" != force ] || [ ! -f "${WARP_CONF}.warp_pre_register.bak" ]; }; then previous=direct; fi
  if [ "$previous" != direct ] && [ "$previous" != warp ]; then
    if [ "$skip_confirm" != skip_confirm ]; then
      prompt_yes "当前 $(exit_label) 正在接管网络.
启动 WARP 后, 网络出口将切换至 WARP, 并停止当前接管.
是否切换" || { WARP_START_ERROR="已取消出口切换"; return 3; }
    fi
    if [ "$previous" = wireguard ] && wg_cli_enabled; then
      wg_set_enabled false || { WARP_START_ERROR="WireGuard 状态更新失败, 未启动 WARP"; return 1; }
      previous_wg=1
    fi
  fi
  old_started=$(warp_config_get '.started_at // empty')
  old_tf=$(warp_config_get '.tunnel_family // empty')
  WARP_ROLLBACK_PREV="$previous"; WARP_ROLLBACK_WG="$previous_wg"
  WARP_ROLLBACK_STARTED="$old_started"; WARP_ROLLBACK_TF="$old_tf"
  WARP_ROLLBACK_APPLIED=0; APPLY_CONFIG_INSTALLED=0; WARP_ROLLBACK_ACTIVE=1
  state_set exit warp || { [ "$previous_wg" = 1 ] && wg_set_enabled true || true; WARP_ROLLBACK_ACTIVE=0; WARP_ROLLBACK_APPLIED=0; APPLY_CONFIG_INSTALLED=0; WARP_START_ERROR="出口状态更新失败"; return 1; }
  json_edit "$WARP_CONF" '.started_at=$started' --arg started "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" || true
  if ! apply_config_quiet; then
    apply_rc=$?
    local restore_rc=0
    state_set exit "$previous" || restore_rc=2
    if [ "$previous_wg" = 1 ]; then wg_set_enabled true || restore_rc=2; fi
    if [ -n "$old_started" ]; then json_edit "$WARP_CONF" '.started_at=$s' --arg s "$old_started" || true; else json_edit "$WARP_CONF" 'del(.started_at)' || true; fi
    [ "$apply_rc" -eq 2 ] && restore_rc=2
    WARP_ROLLBACK_ACTIVE=0; WARP_ROLLBACK_APPLIED=0; APPLY_CONFIG_INSTALLED=0
    if [ "$restore_rc" -ne 0 ]; then
      WARP_START_ERROR="sing-box WARP 配置启动失败, 且恢复原出口失败, 请立即检查配置与服务状态"
      return 2
    fi
    WARP_START_ERROR="sing-box WARP 配置启动失败${APPLY_LAST_ERR:+ (${APPLY_LAST_ERR})}, 已恢复原出口"
    return 1
  fi
  WARP_ROLLBACK_APPLIED=1
  sleep 2
  if ! warp_exit_ok "$mode"; then
    local verified=0
    if [ -n "$NET_IPV4" ] && [ -n "$NET_IPV6" ] && [ -n "$NET_IF_V4" ] && [ -n "$NET_IF_V6" ]; then
      local cur_ep_host
      cur_ep_host=$(wg_extract_ep_ip "$(wg show "$WARP_IF" endpoints 2>/dev/null | awk 'NR==1{print $2}')")
      if [[ "$cur_ep_host" == *:* ]]; then alt_tf=4; else alt_tf=6; fi
      if json_edit "$WARP_CONF" '.tunnel_family=$tf' --arg tf "$alt_tf" && apply_config_quiet; then
        sleep 2
        if warp_exit_ok "$mode"; then verified=1; fi
      fi
    fi
    if [ "$verified" != 1 ]; then
      local restore_rc=0
      if [ -n "$old_tf" ]; then json_edit "$WARP_CONF" '.tunnel_family=$tf' --arg tf "$old_tf" || true; else json_edit "$WARP_CONF" 'del(.tunnel_family)' || true; fi
      if [ -n "$old_started" ]; then json_edit "$WARP_CONF" '.started_at=$s' --arg s "$old_started" || true; else json_edit "$WARP_CONF" 'del(.started_at)' || true; fi
      if [ "$previous" != warp ]; then
        state_set exit "$previous" || restore_rc=2
        if [ "$previous_wg" = 1 ]; then wg_set_enabled true || restore_rc=2; fi
        apply_config_quiet || restore_rc=2
      fi
      WARP_ROLLBACK_ACTIVE=0; WARP_ROLLBACK_APPLIED=0; APPLY_CONFIG_INSTALLED=0
      if [ "$restore_rc" -ne 0 ]; then
        WARP_START_ERROR="WARP 出口验证失败, 且恢复原出口失败, 请立即检查配置与服务状态"
        return 2
      fi
      local rollback_note=""
      [ "$previous" != warp ] && rollback_note="; 已恢复原出口"
      WARP_START_ERROR="WARP 出口验证失败, 未确认 Cloudflare WARP 已接管 $(warp_mode_label) 出口${WARP_LAST_TRACE:+($WARP_LAST_TRACE)}${rollback_note}"
      return 1
    fi
  fi
  WARP_ROLLBACK_ACTIVE=0; WARP_ROLLBACK_APPLIED=0; APPLY_CONFIG_INSTALLED=0
  return 0
}

warp_start(){
  local rc
  ui_title "WARP"
  tell "正在启动..."
  warp_start_apply
  rc=$?
  if [ "$rc" -eq 3 ]; then
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    tell_warn "${WARP_START_ERROR:-WARP 启动失败}"
    wait_key
    return "$rc"
  fi
  tell_ok "启动成功, 当前为 WARP $(case "$(warp_mode_get)" in ipv4) echo "单 IPv4 出口";; ipv6) echo "单 IPv6 出口";; dual) echo "双栈出口";; esac)"
  warp_show_exit
  wait_key
}

warp_status_view(){
  ui_title "WARP 状态"
  case "$(warp_status)" in unconfigured) tell "状态: ${DIM}未配置${PLAIN}"; wait_key; return;; stopped) tell "状态: ${YELLOW}未启用${PLAIN}"; wait_key; return;; esac
  tell "${DIM}正在检测 WARP 状态...${PLAIN}"
  local mode trace_both info4 info6 ip4 ip6 loc4 loc6 colo4 colo6 warp4 warp6 started now created up_secs up_h up_m confirmed=0
  mode=$(warp_mode_get)
  trace_both=$(
    t4=""; t6=""; p4=""; p6=""
    trap 'kill_tree "$p4"; kill_tree "$p6"; rm -f "$t4" "$t6"' EXIT
    t4=$(mktemp) || exit 1; t6=$(mktemp) || exit 1
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    warp_trace 4 >"$t4" 2>/dev/null & p4=$!
    warp_trace 6 >"$t6" 2>/dev/null & p6=$!
    wait "$p4" "$p6" 2>/dev/null || true
    printf '%s\n%s\n' "$(cat "$t4" 2>/dev/null)" "$(cat "$t6" 2>/dev/null)"
  )
  info4=$(sed -n '1p' <<<"$trace_both")
  info6=$(sed -n '2p' <<<"$trace_both")
  ip4=$(cut -f1 <<<"$info4"); loc4=$(cut -f2 <<<"$info4"); colo4=$(cut -f3 <<<"$info4"); warp4=$(cut -f4 <<<"$info4")
  ip6=$(cut -f1 <<<"$info6"); loc6=$(cut -f2 <<<"$info6"); colo6=$(cut -f3 <<<"$info6"); warp6=$(cut -f4 <<<"$info6")
  case "$mode" in
    ipv4) [ "$warp4" = on ] || [ "$warp4" = plus ] && confirmed=1 ;;
    ipv6) [ "$warp6" = on ] || [ "$warp6" = plus ] && confirmed=1 ;;
    dual) { [ "$warp4" = on ] || [ "$warp4" = plus ]; } && { [ "$warp6" = on ] || [ "$warp6" = plus ]; } && confirmed=1 ;;
  esac
  ui_title "WARP 状态"
  if [ "$confirmed" = 1 ]; then tell "WARP: ${GREEN}Cloudflare 已确认${PLAIN}"; else tell "WARP: ${YELLOW}尚未确认${PLAIN}"; fi
  tell "状态: ${GREEN}已启用${PLAIN}"; tell "接管: $(warp_mode_label)"; tell ""
  tell "${SKY}IPv4: ${PLAIN}${CYAN}${ip4:-获取失败}${PLAIN} ${SKY}|${PLAIN} ${WHITE}${loc4:-??}${PLAIN} ${SKY}|${PLAIN} ${PURPLE}${colo4:-未知}${PLAIN} ${SKY}|${PLAIN} ${GREEN}WARP=${warp4:-off}${PLAIN}"
  tell "${SKY}IPv6: ${PLAIN}${CYAN}${ip6:-获取失败}${PLAIN} ${SKY}|${PLAIN} ${WHITE}${loc6:-??}${PLAIN} ${SKY}|${PLAIN} ${PURPLE}${colo6:-未知}${PLAIN} ${SKY}|${PLAIN} ${GREEN}WARP=${warp6:-off}${PLAIN}"
  tell "WARP 公钥: $(warp_config_get '.public_key')"; tell "账户状态: ${GREEN}已注册${PLAIN}"
  started=$(warp_config_get '.started_at'); if [ -n "$started" ]; then now=$(date +%s); created=$(date -d "$started" +%s 2>/dev/null || echo 0); up_secs=$((now-created)); [ "$up_secs" -lt 0 ] && up_secs=0; up_h=$((up_secs/3600)); up_m=$(((up_secs%3600)/60)); tell "运行时间: ${up_h}h ${up_m}m"; fi
  wait_key
}

warp_delete(){
  ui_title "删除 WARP 配置"
  tell "当前状态: $(case "$(warp_status)" in running) echo -e "${GREEN}已启用${PLAIN}";; stopped) echo -e "${YELLOW}未启用${PLAIN}";; *) echo -e "${DIM}未配置${PLAIN}";; esac)"
  tell ""; tell "${YELLOW}⚠ 将删除 WARP 配置及注册信息${PLAIN}"; tell ""; prompt_yes "确认删除" || return
  local id token response_file previous remote_delete_ok=1 local_delete_ok=1 apply_ok=1
  previous=$(state_get exit) || previous=direct
  id=$(warp_config_get '.id'); token=$(warp_config_get '.token')
  if [ -n "$id" ] && [ -n "$token" ]; then
    if warp_transport_select; then
      response_file=$(mktemp) || response_file=
      if [ -n "$response_file" ]; then
        register_cleanup "$response_file"
        warp_api_request DELETE "$WARP_API/$id" "$token" '' "$response_file" || remote_delete_ok=0
        cleanup_release "$response_file"
      else
        remote_delete_ok=0
      fi
    else
      remote_delete_ok=0
    fi
  fi
  if [ "$previous" = warp ]; then
    state_set exit direct || { tell_warn "出口状态更新失败, 未删除 WARP 配置"; wait_key; return 1; }
  fi
  rm -rf "$WARP_DIR" || local_delete_ok=0
  if [ "$previous" = warp ]; then apply_config_quiet || apply_ok=0; fi
  if [ "$local_delete_ok" -eq 1 ] && [ "$remote_delete_ok" -eq 1 ] && [ "$apply_ok" -eq 1 ]; then
    tell_ok "WARP 配置已删除"
  elif [ "$local_delete_ok" -eq 1 ]; then
    tell_warn "本地 WARP 配置已删除, 但远程注销或运行配置清理未全部成功"
  else
    tell_warn "WARP 本地配置目录删除失败, 请检查文件权限"
  fi
  wait_key
}

menu_warp(){
  while :; do
    ui_title "WARP 管理"
    tell "当前状态: $(case "$(warp_status)" in unconfigured) echo -e "${DIM}未配置${PLAIN}";; stopped) echo -e "${YELLOW}未启用${PLAIN}";; running) echo -e "${GREEN}已启用${PLAIN}";; esac)"
    tell ""
    menu_item 1 "获取出口 IP"
    menu_item 2 "查看 WARP 配置"
    menu_item 3 "启用/停用 WARP"
    menu_item 4 "删除配置"
    menu_item 0 "返回"
    case $(prompt "请选择") in
      1) warp_fetch_exit ;;
      2) warp_status_view ;;
      3) if [ "$(warp_status)" = running ]; then warp_stop; else warp_start; fi ;;
      4) warp_delete ;;
      0) break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}


# ------------------------------------------------------------------------------
# Module : 90_diag_unlock.sh
# Layer  : Diagnostics
# Purpose: Streaming, AI, and CDN unlock probe engine and interactive menu
# ------------------------------------------------------------------------------

UNLOCK_UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
UNLOCK_GOOGLE_COOKIE='CONSENT=YES+cb.20210328-17-p0.en+FX+999; SOCS=CAESHAgBEhJnd3NfMjAyNDA5MDUtMF9SQzIaAmVuIAEaBgiA_N62Bg'

unlock_curl_do(){
  local mode=$1 hdr=$2 body=$3 url=$4; shift 4
  local meta="" rc=0 attempt=0
  local -a extra=()
  while :; do
    : >"$hdr"; : >"$body"
    rc=0; meta=""
    UNLOCK_CURL_RC=0
    UNLOCK_HTTP_CODE="000"
    UNLOCK_EFF_URL=""
    extra=()
    [ "$attempt" -gt 0 ] && extra+=(--http1.1)
    meta=$(curl -"$mode" --noproxy '*' --compressed -sS --connect-timeout 4 --max-time 10 \
      -A "$UNLOCK_UA" -H "Accept-Language: en-US,en;q=0.9" \
      -D "$hdr" -o "$body" -w '%{http_code}\t%{url_effective}' "${extra[@]}" "$@" "$url" 2>/dev/null) || rc=$?
    UNLOCK_CURL_RC=$rc
    if [ -n "$meta" ]; then
      UNLOCK_HTTP_CODE=${meta%%$'\t'*}
      UNLOCK_EFF_URL=${meta#*$'\t'}
    fi
    [ "$rc" -eq 0 ] && [ "$UNLOCK_HTTP_CODE" != "000" ] && return 0
    case "$rc" in
      16|18|28|35|52|55|56|92)
        [ "$attempt" -lt 1 ] || return 1
        attempt=$((attempt + 1)) ;;
      *) return 1 ;;
    esac
  done
}

unlock_curl_err_result(){
  local mode=$1 rc=$2
  if [ "$rc" = "6" ]; then
    [ "$mode" = "6" ] && printf 'na|不支持v6' || printf 'err|解析失败'
  elif [ "$rc" = "28" ]; then
    printf 'err|连接超时'
  elif [ "$rc" = "47" ]; then
    printf 'err|重定向过多'
  else
    printf 'err|不可达'
  fi
}

unlock_sanitize_cc(){
  local cc=${1^^}
  [[ "$cc" =~ ^[A-Z]{2,3}$ ]] && printf '%s' "$cc"
}

unlock_iso3_to_iso2(){
  case "${1^^}" in
    USA) printf 'US' ;; GBR) printf 'GB' ;; JPN) printf 'JP' ;; SGP) printf 'SG' ;;
    TWN) printf 'TW' ;; HKG) printf 'HK' ;; MAC) printf 'MO' ;; KOR) printf 'KR' ;;
    DEU) printf 'DE' ;; FRA) printf 'FR' ;; CAN) printf 'CA' ;; AUS) printf 'AU' ;;
    NLD) printf 'NL' ;; IND) printf 'IN' ;; BRA) printf 'BR' ;; CHN) printf 'CN' ;;
    RUS) printf 'RU' ;; IDN) printf 'ID' ;; MYS) printf 'MY' ;; THA) printf 'TH' ;;
    VNM) printf 'VN' ;; PHL) printf 'PH' ;; ITA) printf 'IT' ;; ESP) printf 'ES' ;;
    CHE) printf 'CH' ;; SWE) printf 'SE' ;; NOR) printf 'NO' ;; FIN) printf 'FI' ;;
    POL) printf 'PL' ;; TUR) printf 'TR' ;; ARE) printf 'AE' ;; SAU) printf 'SA' ;;
    ARG) printf 'AR' ;; MEX) printf 'MX' ;; NZL) printf 'NZ' ;; ZAF) printf 'ZA' ;;
    UKR) printf 'UA' ;; IRL) printf 'IE' ;; AUT) printf 'AT' ;; BEL) printf 'BE' ;;
    PRT) printf 'PT' ;; DNK) printf 'DK' ;; ISR) printf 'IL' ;; KAZ) printf 'KZ' ;;
    UZB) printf 'UZ' ;; CZE) printf 'CZ' ;; ROU) printf 'RO' ;; HUN) printf 'HU' ;;
    GRC) printf 'GR' ;; BGR) printf 'BG' ;; HRV) printf 'HR' ;; SVK) printf 'SK' ;;
    LTU) printf 'LT' ;; LVA) printf 'LV' ;; EST) printf 'EE' ;; LUX) printf 'LU' ;;
    ISL) printf 'IS' ;; EGY) printf 'EG' ;; NGA) printf 'NG' ;; KEN) printf 'KE' ;;
    COL) printf 'CO' ;; CHL) printf 'CL' ;; PER) printf 'PE' ;; PAK) printf 'PK' ;;
    BGD) printf 'BD' ;; LKA) printf 'LK' ;; MMR) printf 'MM' ;; KHM) printf 'KH' ;;
    LAO) printf 'LA' ;; CYP) printf 'CY' ;; MLT) printf 'MT' ;; GEO) printf 'GE' ;;
    ARM) printf 'AM' ;; AZE) printf 'AZ' ;; MDA) printf 'MD' ;; SRB) printf 'RS' ;;
    BLR) printf 'BY' ;; PRK) printf 'KP' ;; IRN) printf 'IR' ;; SYR) printf 'SY' ;;
    CUB) printf 'CU' ;; VEN) printf 'VE' ;; MAR) printf 'MA' ;;
    TUN) printf 'TN' ;; DZA) printf 'DZ' ;; *) unlock_sanitize_cc "$1" ;;
  esac
}

unlock_hdr_val(){
  awk -v k="${2,,}:" '{
    gsub(/\r/, "")
    if (index(tolower($0), k) == 1) {
      val = substr($0, length(k) + 1)
      sub(/^[[:space:]]+/, "", val)
      sub(/[[:space:]]+$/, "", val)
      last = val
    }
  } END { print last }' "$1" 2>/dev/null
}

unlock_cf_trace_loc(){
  local mode=$1 url=$2 hdr=$3 body=$4
  if unlock_curl_do "$mode" "$hdr" "$body" "$url"; then
    awk -F= '$1=="loc"{gsub(/\r/,"",$2); if($2 ~ /^[A-Za-z][A-Za-z]$/) print toupper($2); exit}' "$body" 2>/dev/null
  fi
}

unlock_is_cf_challenge(){
  local hdr=$1 body=$2
  grep -qiE '^cf-mitigated:[[:space:]]*challenge' "$hdr" 2>/dev/null && return 0
  grep -qiE 'Just a moment|cf-chl-|Attention Required!|Enable JavaScript and cookies to continue' "$body" 2>/dev/null
}

unlock_is_google_sorry(){
  local body=$1
  [ "$UNLOCK_HTTP_CODE" = "429" ] && return 0
  [[ "$UNLOCK_EFF_URL" =~ sorry\.google\.com|google\.com/sorry|/sorry/index ]] && return 0
  grep -qiE 'unusual traffic from|our systems have detected|unaddressed abuse|/sorry/index|g-recaptcha' "$body" 2>/dev/null
}

unlock_probe_chatgpt(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc=""
  loc=$(unlock_cf_trace_loc "$mode" "https://chatgpt.com/cdn-cgi/trace" "$hdr" "$body")
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://chatgpt.com/" -L --max-redirs 3; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if grep -qiE 'unsupported_country|not available in your country|services are not available' "$body" 2>/dev/null; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif unlock_is_cf_challenge "$hdr" "$body"; then
    printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "429" ]; then
    printf 'blocked|请求受限%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "403" ]; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "200" ]; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  else
    printf 'fail|异常(%s)%s' "$UNLOCK_HTTP_CODE" "${loc:+ ($loc)}"
  fi
}

unlock_probe_claude(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc=""
  loc=$(unlock_cf_trace_loc "$mode" "https://claude.ai/cdn-cgi/trace" "$hdr" "$body")
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://claude.ai/login" -L --max-redirs 3; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if [[ "$UNLOCK_EFF_URL" =~ unavailable|unsupported ]] || grep -qiE 'app-unavailable-in-region|unavailable in your region|not available in your country' "$body" 2>/dev/null; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "403" ] && unlock_is_cf_challenge "$hdr" "$body"; then
    if unlock_curl_do "$mode" "$hdr" "$body" "https://api.anthropic.com/v1/messages" -X POST -H "content-type: application/json" -d '{}' &&
       [[ "$UNLOCK_HTTP_CODE" =~ ^(401|400|405)$ ]] &&
       ! grep -qiE 'unsupported|not available in your|region' "$body" 2>/dev/null; then
      printf 'ok|解锁%s' "${loc:+ ($loc)}"
    else
      printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"
    fi
  elif [ "$UNLOCK_HTTP_CODE" = "429" ]; then
    printf 'blocked|请求受限%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "403" ]; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "200" ]; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  else
    printf 'fail|异常(%s)%s' "$UNLOCK_HTTP_CODE" "${loc:+ ($loc)}"
  fi
}

unlock_probe_gemini(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" cc3="" loc=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://gemini.google.com/app" -L --max-redirs 8 -H "Cookie: $UNLOCK_GOOGLE_COOKIE"; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if unlock_is_google_sorry "$body"; then
    printf 'blocked|触发验证'; return
  fi
  cc3=$(grep -oE ',2,1,200,"[A-Z]{3}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*,"([A-Z]{3})"$/\1/')
  [ -n "$cc3" ] && loc=$(unlock_iso3_to_iso2 "$cc3")
  if [ -z "$loc" ]; then
    loc=$(grep -oE '"countryCode"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
    loc=$(unlock_sanitize_cc "$loc")
  fi
  if [ "$UNLOCK_HTTP_CODE" = "403" ]; then
    printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"
  elif [ "$loc" = "CN" ] || grep -q 'www\.google\.cn' "$body" 2>/dev/null; then
    printf 'fail|送中 (CN)'
  elif [ "$UNLOCK_HTTP_CODE" = "451" ] || [[ "$UNLOCK_EFF_URL" =~ unavailable|supported-countries|/faq ]] ||
     grep -qiE "isn't currently supported|not available in your country|currently unavailable in your|not supported in your|不支持该|暂不支持" "$body" 2>/dev/null; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "200" ] && grep -q 'BardChatUi' "$body" 2>/dev/null; then
    if unlock_curl_do "$mode" "$hdr" "$body" "https://aistudio.google.com/" -I -L --max-redirs 3 &&
       [[ "$UNLOCK_EFF_URL" =~ available-regions ]]; then
      printf 'partial|仅网页%s' "${loc:+ ($loc)}"
    else
      printf 'ok|解锁%s' "${loc:+ ($loc)}"
    fi
  else
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  fi
}

unlock_probe_grok(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc="" 
  loc=$(unlock_cf_trace_loc "$mode" "https://grok.com/cdn-cgi/trace" "$hdr" "$body")
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://grok.com/" -L --max-redirs 3; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if [ -z "$loc" ]; then
    loc=$(grep -oE '\\"countryCode\\":\\"[A-Z]{2}\\"' "$body" 2>/dev/null | head -1 | sed -E 's/.*\\"([A-Z]{2})\\"$/\1/')
    loc=$(unlock_sanitize_cc "$loc")
  fi
  if grep -qiE 'not available in your country|not available in your region|restricted in your region|country is not supported' "$body" 2>/dev/null; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"; return
  elif [ "$UNLOCK_HTTP_CODE" = "403" ] && unlock_is_cf_challenge "$hdr" "$body"; then
    if unlock_curl_do "$mode" "$hdr" "$body" "https://api.x.ai/v1/models" &&
       [[ "$UNLOCK_HTTP_CODE" =~ ^(401|400)$ ]] &&
       ! grep -qiE 'unsupported|not available in your|region' "$body" 2>/dev/null; then
      printf 'partial|仅API%s' "${loc:+ ($loc)}"
    else
      printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"
    fi
    return
  elif [ "$UNLOCK_HTTP_CODE" = "429" ]; then
    printf 'blocked|请求受限%s' "${loc:+ ($loc)}"; return
  elif [ "$UNLOCK_HTTP_CODE" = "403" ] || [ "$UNLOCK_HTTP_CODE" = "451" ]; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"; return
  elif [ "$UNLOCK_HTTP_CODE" != "200" ]; then
    printf 'fail|异常(%s)%s' "$UNLOCK_HTTP_CODE" "${loc:+ ($loc)}"; return
  fi

  if unlock_curl_do "$mode" "$hdr" "$body" "https://grok.com/rest/app-chat/conversations"; then
    if [ "$UNLOCK_HTTP_CODE" = "401" ] || [ "$UNLOCK_HTTP_CODE" = "200" ]; then
      :
    elif grep -qiE 'not available|unsupported|country|region' "$body" 2>/dev/null && ! grep -qi 'unauthenticated' "$body" 2>/dev/null; then
      printf 'fail|未解锁%s' "${loc:+ ($loc)}"; return
    elif [ "$UNLOCK_HTTP_CODE" = "403" ]; then
      printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"; return
    fi
  fi
  printf 'ok|解锁%s' "${loc:+ ($loc)}" 
}

unlock_netflix_extract_region(){
  local hdr=$1 eff_url=$2 body=$3 orig_url="" cc=""
  orig_url=$(unlock_hdr_val "$hdr" "x-originating-url")
  [ -n "$orig_url" ] || orig_url="$eff_url"
  if [[ "$orig_url" =~ netflix\.com/([a-zA-Z]{2})(-[a-zA-Z]+)?/title/ ]]; then
    cc=${BASH_REMATCH[1]}
  elif [[ "$orig_url" =~ netflix\.com/title/ ]]; then
    cc="US"
  fi
  if [ -z "$cc" ]; then
    cc=$(grep -oE '"(countryCode|currentCountry)"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
  fi
  unlock_sanitize_cc "$cc"
}

unlock_probe_netflix(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://www.netflix.com/title/81280792" -L --max-redirs 3; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if [ "$UNLOCK_HTTP_CODE" = "200" ]; then
    loc=$(unlock_netflix_extract_region "$hdr" "$UNLOCK_EFF_URL" "$body")
    printf 'ok|完整解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "404" ] || [ "$UNLOCK_HTTP_CODE" = "403" ]; then
    if ! unlock_curl_do "$mode" "$hdr" "$body" "https://www.netflix.com/title/80018499" -L --max-redirs 3; then
      unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
    fi
    if [ "$UNLOCK_HTTP_CODE" = "200" ]; then
      loc=$(unlock_netflix_extract_region "$hdr" "$UNLOCK_EFF_URL" "$body")
      printf 'orig|仅自制剧%s' "${loc:+ ($loc)}"
    elif [ "$UNLOCK_HTTP_CODE" = "403" ]; then
      printf 'blocked|风控拦截'
    else
      printf 'fail|未解锁'
    fi
  else
    printf 'fail|异常(%s)' "$UNLOCK_HTTP_CODE"
  fi
}

unlock_probe_disney(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" assertion="" token="" loc=""
  local auth='Bearer ZGlzbmV5JmJyb3dzZXImMS4wLjA.Cu56AgSfBTDag5NiRA81oLHkDZfu5L3CKadnefEAY84'
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://disney.api.edge.bamgrid.com/devices" \
    -X POST -H "Authorization: $auth" -H "Content-Type: application/json; charset=UTF-8" \
    -d '{"deviceFamily":"browser","applicationRuntime":"chrome","deviceProfile":"windows","attributes":{}}'; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  assertion=$(jq -r '.assertion // empty' "$body" 2>/dev/null)
  if [ -n "$assertion" ]; then
    if ! unlock_curl_do "$mode" "$hdr" "$body" "https://disney.api.edge.bamgrid.com/token" \
      -X POST -H "Authorization: $auth" -H "Content-Type: application/x-www-form-urlencoded" \
      --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:token-exchange" \
      --data-urlencode "latitude=0" --data-urlencode "longitude=0" --data-urlencode "platform=browser" \
      --data-urlencode "subject_token=${assertion}" \
      --data-urlencode "subject_token_type=urn:bamtech:params:oauth:token-type:device"; then
      unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
    fi
    token=$(jq -r '.access_token // empty' "$body" 2>/dev/null)
    loc=$(jq -r '.extensions.sdk.token.location.countryCode // .token.location.countryCode // empty' "$body" 2>/dev/null)
    [ -n "$loc" ] || loc=$(grep -oE '"countryCode"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
    loc=$(unlock_sanitize_cc "$loc")
    if [ -n "$token" ]; then
      if [ -z "$loc" ] && unlock_curl_do "$mode" "$hdr" "$body" "https://www.disneyplus.com/" -I -L --max-redirs 3; then
        loc=$(unlock_hdr_val "$hdr" "physical-location")
        [ -n "$loc" ] || loc=$(unlock_hdr_val "$hdr" "region")
        loc=$(unlock_sanitize_cc "$loc")
      fi
      printf 'ok|解锁%s' "${loc:+ ($loc)}"; return
    fi
  fi
  if grep -qiE 'forbidden-location|unreliable-location|unauthorized_client' "$body" 2>/dev/null; then
    if [ -z "$loc" ] && unlock_curl_do "$mode" "$hdr" "$body" "https://www.disneyplus.com/" -I -L --max-redirs 3; then
      loc=$(unlock_hdr_val "$hdr" "physical-location")
      [ -n "$loc" ] || loc=$(unlock_hdr_val "$hdr" "region")
      loc=$(unlock_sanitize_cc "$loc")
    fi
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif unlock_curl_do "$mode" "$hdr" "$body" "https://www.disneyplus.com/" -L --max-redirs 3; then
    if [ -z "$loc" ]; then
      loc=$(unlock_hdr_val "$hdr" "physical-location")
      [ -n "$loc" ] || loc=$(unlock_hdr_val "$hdr" "region")
      loc=$(unlock_sanitize_cc "$loc")
    fi
    if grep -qiE 'coming soon|preview' "$body" 2>/dev/null; then
      printf 'partial|即将上线%s' "${loc:+ ($loc)}"
    else
      printf 'fail|未解锁%s' "${loc:+ ($loc)}"
    fi
  else
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  fi
}

unlock_probe_youtube(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://www.youtube.com/premium" -L --max-redirs 4; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if [[ "$UNLOCK_EFF_URL" =~ consent\.(youtube|google)\.com ]]; then
    if ! unlock_curl_do "$mode" "$hdr" "$body" "https://www.youtube.com/premium" -L --max-redirs 4 -H "Cookie: $UNLOCK_GOOGLE_COOKIE"; then
      unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
    fi
  fi
  if unlock_is_google_sorry "$body"; then
    printf 'blocked|触发验证'; return
  fi
  if grep -q 'www\.google\.cn' "$body" 2>/dev/null; then
    printf 'fail|送中 (CN)'; return
  fi
  loc=$(grep -oE '"INNERTUBE_CONTEXT_GL"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
  [ -n "$loc" ] || loc=$(grep -oE '"contentRegion"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
  [ -n "$loc" ] || loc=$(grep -oE '"countryCode"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
  loc=$(unlock_sanitize_cc "$loc")
  if [ "$loc" = "CN" ]; then
    printf 'fail|送中 (CN)'
  elif grep -qiE 'Premium is not available in your country|YouTube Premium is not available in your country|This offer is not available in your country' "$body" 2>/dev/null; then
    if [ -n "$loc" ] && [ "$loc" != "US" ]; then
      printf 'fail|未解锁 (%s)' "$loc"
    else
      printf 'fail|未解锁'
    fi
  elif [ "$UNLOCK_HTTP_CODE" = "200" ] && grep -q 'ytcfg' "$body" 2>/dev/null; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  else
    printf 'fail|未解锁'
  fi
}

unlock_probe_spotify(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" launched="" loc="" sp_status=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://spclient.wg.spotify.com/signup/public/v1/account" \
    -X POST -H "Content-Type: application/x-www-form-urlencoded" \
    -d "birth_day=11&birth_month=11&birth_year=2000&collect_personal_info=undefined&creation_flow=&creation_point=https%3A%2F%2Fwww.spotify.com%2Fhk-en%2F&displayname=test&gender=male&iagree=1&key=a1e486e2729f46d6bb368d6b2bcda326&platform=www&referrer=&send-email=0&thirdpartyemail=0&validate=1"; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  launched=$(jq -r 'if has("is_country_launched") then (.is_country_launched|tostring) else empty end' "$body" 2>/dev/null)
  loc=$(jq -r '.country // empty' "$body" 2>/dev/null)
  loc=$(unlock_sanitize_cc "$loc")
  sp_status=$(jq -r '.status // empty' "$body" 2>/dev/null)
  if [ "$launched" = "true" ]; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  elif [ "$launched" = "false" ]; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$sp_status" = "320" ] || [ "$sp_status" = "1" ] || [ -n "$loc" ]; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "403" ] || [ "$UNLOCK_HTTP_CODE" = "429" ] || grep -qi 'captcha' "$body" 2>/dev/null; then
    if unlock_curl_do "$mode" "$hdr" "$body" "https://open.spotify.com/" -L --max-redirs 3 &&
       [ "$UNLOCK_HTTP_CODE" = "200" ] && ! grep -qiE 'not available in your country|unavailable' "$body" 2>/dev/null; then
      printf 'ok|解锁'
    else
      printf 'blocked|风控拦截'
    fi
  else
    printf 'fail|未解锁'
  fi
}

unlock_probe_youtube_cdn(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" node="" iata=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://redirector.googlevideo.com/report_mapping?di=no"; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  node=$(awk -F'=>' 'NF>1{gsub(/^[[:space:]]+/, "", $2); split($2, a, /[[:space:]]+/); if(a[1]!=""){print a[1]; exit}}' "$body" 2>/dev/null)
  if [[ "$node" =~ -([a-zA-Z]{3})[0-9] ]]; then
    iata=${BASH_REMATCH[1]^^}
  elif [[ "$node" =~ ^([a-zA-Z]{3})[0-9] ]]; then
    iata=${BASH_REMATCH[1]^^}
  elif [[ "$node" =~ ^[a-zA-Z]{2}([a-zA-Z]{3})[a-zA-Z]- ]]; then
    iata=${BASH_REMATCH[1]^^}
  else
    iata=$(grep -oE '\.[a-zA-Z]{3}[0-9]{2}' "$body" 2>/dev/null | head -1 | sed -E 's/^\.([a-zA-Z]{3}).*/\1/')
    iata=${iata^^}
  fi
  if [[ "$iata" =~ ^[A-Z]{3}$ ]]; then
    printf 'info|%s' "$iata"
  elif [ -n "$node" ]; then
    [ "${#node}" -gt 10 ] && node="${node:0:9}…"
    printf 'info|%s' "$node"
  else
    printf 'info|未知'
  fi
}

unlock_cdn_emit(){
  [[ "$1" =~ $2 ]] && printf 'info|%s' "$1" || printf 'info|未知'
}

unlock_probe_cf_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" colo=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://www.cloudflare.com/cdn-cgi/trace" || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  colo=$(awk -F= '$1=="colo"{gsub(/\r/,"",$2); print toupper($2); exit}' "$body" 2>/dev/null)
  unlock_cdn_emit "$colo" '^[A-Z0-9]{3,6}$'
}

unlock_probe_cloudfront_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" pop=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://aws.amazon.com/" -I || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  pop=$(unlock_hdr_val "$hdr" "x-amz-cf-pop"); pop=${pop^^}
  unlock_cdn_emit "${pop:0:3}" '^[A-Z]{3}$'
}

unlock_probe_fastly_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" edge=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://pypi.org/" -I || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  edge=$(unlock_hdr_val "$hdr" "x-served-by" | sed -nE 's/.*-([A-Za-z]{3})[[:space:]]*$/\1/p')
  unlock_cdn_emit "${edge^^}" '^[A-Z]{3}$'
}

unlock_probe_bunny_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" srv="" pop=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://bunny.net/" -I || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  srv=$(unlock_hdr_val "$hdr" "server")
  [[ "${srv^^}" =~ ^BUNNYCDN-([A-Z0-9]+)- ]] && pop=${BASH_REMATCH[1]}
  unlock_cdn_emit "$pop" '^[A-Z0-9]{2,6}$'
}

unlock_probe_gcore_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" pop=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://gcore.com/" -I || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  pop=$(unlock_hdr_val "$hdr" "x-id"); pop=${pop%%-*}
  unlock_cdn_emit "${pop^^}" '^[A-Z0-9]{2,6}$'
}

unlock_display_width(){
  local plain=$1 ascii bytes cjk
  ascii=${plain//[^ -~]/}
  bytes=${#plain}
  cjk=$(( (bytes - ${#ascii}) / 3 ))
  printf '%d' "$(( ${#ascii} + 2 * cjk ))"
}

unlock_pad_spaces(){
  local plain=$1 target=$2 width pad
  width=$(unlock_display_width "$plain")
  pad=$((target - width))
  [ "$pad" -lt 1 ] && pad=1
  printf '%*s' "$pad" ''
}

unlock_color_of(){
  case "$1" in
    ok) printf '%s' "$GREEN" ;;
    orig|partial|blocked) printf '%s' "$YELLOW" ;;
    fail) printf '%s' "$RED" ;;
    info) printf '%s' "$CYAN" ;;
    *) printf '%s' "$SKY" ;;
  esac
}

unlock_symbol_of(){
  case "$1" in
    ok) printf '✓' ;;
    orig|partial) printf '~' ;;
    blocked) printf '!' ;;
    fail) printf '✗' ;;
    info) printf '•' ;;
    *) printf '-' ;;
  esac
}

unlock_exit_summary(){
  local exit_id label
  exit_id=$(state_get exit 2>/dev/null || printf 'direct')
  label=$(exit_label 2>/dev/null || printf '直连')
  if [ "$exit_id" = "warp" ]; then
    label="${label} ($(warp_mode_label))"
  fi
  if [ "$exit_id" != "direct" ] && ! systemctl is-active --quiet sing-box; then
    label="${label} (服务未运行, 实际走直连)"
  fi
  printf '%s' "$label"
}

unlock_probe_stacks(){
  (
    local p4="" p6="" t4="" t6="" ip4="" ip6=""
    trap 'kill_tree "$p4"; kill_tree "$p6"; rm -f "$t4" "$t6"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    t4=$(mktemp) || exit 1; t6=$(mktemp) || exit 1
    (
      local out=""
      out=$(warp_trace 4 2>/dev/null || get_ip_info 4 2>/dev/null) || exit 0
      cut -f1 <<<"$out" >"$t4"
    ) & p4=$!
    (
      local out=""
      out=$(warp_trace 6 2>/dev/null || get_ip_info 6 2>/dev/null) || exit 0
      cut -f1 <<<"$out" >"$t6"
    ) & p6=$!
    wait "$p4" "$p6" 2>/dev/null || true
    ip4=$(tr -d '\r\n[:space:]' <"$t4" 2>/dev/null)
    ip6=$(tr -d '\r\n[:space:]' <"$t6" 2>/dev/null)
    printf '%s|%s\n' "$ip4" "$ip6"
  )
}

unlock_render_header(){
  local exit_text=$1 ip4=$2 ip6=$3 show_ips=${4:-1}
  printf '%b出口类型:%b %b%s%b\n' "$SKY" "$PLAIN" "$YELLOW" "$exit_text" "$PLAIN"
  [ "$show_ips" = 1 ] || return 0
  if [ -n "$ip4" ]; then
    printf '%b出口 IPv4:%b %b%s%b\n' "$SKY" "$PLAIN" "$CYAN" "$ip4" "$PLAIN"
  else
    printf '%b出口 IPv4:%b %b无%b\n' "$SKY" "$PLAIN" "$YELLOW" "$PLAIN"
  fi
  if [ -n "$ip6" ]; then
    printf '%b出口 IPv6:%b %b%s%b\n' "$SKY" "$PLAIN" "$CYAN" "$ip6" "$PLAIN"
  else
    printf '%b出口 IPv6:%b %b无%b\n' "$SKY" "$PLAIN" "$YELLOW" "$PLAIN"
  fi
}

unlock_run_and_render(){
  local has_v4=$1 has_v6=$2
  local -a groups=(
    "AI 服务|ai"
    "全球主流流媒体|global"
    "热门 CDN 节点|cdn"
  )
  local -a checks=(
    "ai|chatgpt|ChatGPT|unlock_probe_chatgpt"
    "ai|claude|Claude|unlock_probe_claude"
    "ai|gemini|Google Gemini|unlock_probe_gemini"
    "ai|grok|Grok|unlock_probe_grok"
    "global|netflix|Netflix|unlock_probe_netflix"
    "global|disney|Disney+|unlock_probe_disney"
    "global|youtube|YouTube Premium|unlock_probe_youtube"
    "global|spotify|Spotify|unlock_probe_spotify"
    "cdn|yt_cdn|YouTube CDN|unlock_probe_youtube_cdn"
    "cdn|cf_cdn|Cloudflare|unlock_probe_cf_cdn"
    "cdn|cloudfront|CloudFront|unlock_probe_cloudfront_cdn"
    "cdn|fastly|Fastly|unlock_probe_fastly_cdn"
    "cdn|bunny|Bunny CDN|unlock_probe_bunny_cdn"
    "cdn|gcore|Gcore CDN|unlock_probe_gcore_cdn"
  )
  (
    local work_dir="" entry grp id label fn mode res st txt col sym res_line
    local g_entry g_title g_id r4 r6 st4 txt4 st6 txt6 col4 col6 sym4 sym6 p6
    local -a pids=()
    trap 'for p in "${pids[@]}"; do kill_tree "$p"; done; [ -n "$work_dir" ] && rm -rf -- "$work_dir"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    work_dir=$(mktemp -d) || exit 1
    for entry in "${checks[@]}"; do
      IFS='|' read -r grp id label fn <<<"$entry"
      for mode in 4 6; do
        [ "$mode" = "4" ] && [ "$has_v4" != "1" ] && continue
        [ "$mode" = "6" ] && [ "$has_v6" != "1" ] && continue
        ( "$fn" "$mode" "$work_dir/${id}_${mode}" > "$work_dir/${id}_${mode}.res" 2>/dev/null ) &
        pids+=("$!")
        if [ "${#pids[@]}" -ge 10 ]; then
          for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
          pids=()
        fi
      done
    done
    for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
    pids=()

    local yt_r gm_r gm_loc
    for mode in 4 6; do
      [ -f "$work_dir/youtube_${mode}.res" ] || continue
      yt_r=$(cat "$work_dir/youtube_${mode}.res" 2>/dev/null)
      [ "$yt_r" = "fail|未解锁" ] || continue
      gm_r=$(cat "$work_dir/gemini_${mode}.res" 2>/dev/null)
      if [[ "$gm_r" =~ \(CN\) ]]; then
        printf 'fail|送中 (CN)' > "$work_dir/youtube_${mode}.res"
      elif [[ "$gm_r" == fail\|* ]] && [[ "$gm_r" =~ \(([A-Z]{2})\) ]]; then
        gm_loc=${BASH_REMATCH[1]}
        printf 'fail|未解锁 (%s)' "$gm_loc" > "$work_dir/youtube_${mode}.res"
      fi
    done

    for g_entry in "${groups[@]}"; do
      IFS='|' read -r g_title g_id <<<"$g_entry"
      printf '\n%b[ %s ]%b\n' "$PURPLE" "$g_title" "$PLAIN"
      for entry in "${checks[@]}"; do
        IFS='|' read -r grp id label fn <<<"$entry"
        [ "$grp" = "$g_id" ] || continue
        printf '%b%s%b\n' "$WHITE" "$label" "$PLAIN"
        if [ "$has_v4" = "1" ] && [ "$has_v6" = "1" ]; then
          r4=$(cat "$work_dir/${id}_4.res" 2>/dev/null); [ -n "$r4" ] || r4="err|无结果"
          r6=$(cat "$work_dir/${id}_6.res" 2>/dev/null); [ -n "$r6" ] || r6="err|无结果"
          st4=${r4%%|*}; txt4=${r4#*|}; txt4=${txt4/ \(/\(}; col4=$(unlock_color_of "$st4"); sym4=$(unlock_symbol_of "$st4")
          st6=${r6%%|*}; txt6=${r6#*|}; txt6=${txt6/ \(/\(}; col6=$(unlock_color_of "$st6"); sym6=$(unlock_symbol_of "$st6")
          p6=$(unlock_pad_spaces "$txt4" 13)
          res_line="  ${DIM}v4:${PLAIN}${col4}${sym4}${txt4}${PLAIN}${p6}${DIM}v6:${PLAIN}${col6}${sym6}${txt6}${PLAIN}"
        else
          mode="4"; [ "$has_v4" = "1" ] || mode="6"
          res=$(cat "$work_dir/${id}_${mode}.res" 2>/dev/null); [ -n "$res" ] || res="err|无结果"
          st=${res%%|*}; txt=${res#*|}; txt=${txt/ \(/\(}; col=$(unlock_color_of "$st"); sym=$(unlock_symbol_of "$st")
          res_line="  ${DIM}v${mode}:${PLAIN}${col}${sym}${txt}${PLAIN}"
        fi
        printf '%b\n' "$res_line"
      done
    done
  )
}

menu_unlock(){
  local refresh=1 choice exit_text="" stacks="" ip4="" ip6="" has_v4=0 has_v6=0 report=""
  while :; do
    if [ "$refresh" = "1" ]; then
      exit_text=$(unlock_exit_summary)
      ui_title "解锁查询"
      tell "出口类型: ${YELLOW}${exit_text}${PLAIN}"
      tell ""
      tell "${DIM}正在检测当前出口解锁状态...${PLAIN}"
      stacks=$(unlock_probe_stacks)
      IFS='|' read -r ip4 ip6 <<<"$stacks"
      has_v4=0; has_v6=0
      [ -n "$ip4" ] && has_v4=1
      [ -n "$ip6" ] && has_v6=1
      if [ "$has_v4" = "1" ] || [ "$has_v6" = "1" ]; then
        report=$(unlock_run_and_render "$has_v4" "$has_v6")
      else
        report=""
      fi
      refresh=0
    fi
    ui_title "解锁查询"
    unlock_render_header "$exit_text" "$ip4" "$ip6"
    if [ "$has_v4" = "1" ] || [ "$has_v6" = "1" ]; then
      printf '%s\n' "$report"
    else
      tell ""
      tell_warn "当前出口 IPv4 / IPv6 均不可达, 无法进行解锁检测"
    fi
    tell ""
    menu_item 1 "重新检测"
    menu_item 0 "返回"
    choice=$(prompt "请选择")
    case "$choice" in
      1) refresh=1 ;;
      0) break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# Module : 91_diag_purity.sh
# Layer  : Diagnostics
# Purpose: IP purity and risk inspection engine and interactive menu
# ------------------------------------------------------------------------------

purity_score_color(){
  local s=$1
  if ! [[ "$s" =~ ^[0-9]+$ ]]; then printf '%s' "$SKY"
  elif [ "$s" -le 35 ]; then printf '%s' "$GREEN"
  elif [ "$s" -le 65 ]; then printf '%s' "$YELLOW"
  elif [ "$s" -le 85 ]; then printf '%s' "$BROWN"
  else printf '%s' "$RED"; fi
}

purity_score_grade(){
  local s=$1
  if ! [[ "$s" =~ ^[0-9]+$ ]]; then printf '未知'
  elif [ "$s" -le 15 ]; then printf '极佳'
  elif [ "$s" -le 35 ]; then printf '良好'
  elif [ "$s" -le 65 ]; then printf '一般'
  elif [ "$s" -le 85 ]; then printf '较高风险'
  else printf '高风险'; fi
}

purity_risk_cn(){
  case "${1,,}" in
    low) printf '低风险' ;;
    medium) printf '中风险' ;;
    high) printf '高风险' ;;
    "very high") printf '极高风险' ;;
    *) printf '%s' "${1:-未知}" ;;
  esac
}

purity_type_cn(){
  case "${1,,}" in
    residential) printf '住宅宽带' ;;
    business) printf '商业宽带' ;;
    hosting) printf '数据中心' ;;
    vpn) printf 'VPN 节点' ;;
    tor) printf 'Tor 节点' ;;
    wireless|mobile) printf '移动网络' ;;
    compromised*) printf '被入侵主机' ;;
    socks*|http*|open*|proxy) printf '代理节点' ;;
    *) printf '%s' "${1:-未知}" ;;
  esac
}

purity_probe_stack(){
  local label=$1 ip=$2 work_dir=$3 has_v4=${4:-1}
  local f_pc="${work_dir}/pc.json" f_sc="${work_dir}/sc.html" f_iq="${work_dir}/iq.json"
  local p1="" p2="" p3="" sc_rc=0 sc_code="000" iq_rc=0 iq_code="000"
  curl --noproxy '*' -fsS --connect-timeout 4 --max-time 7 -A "$UNLOCK_UA" \
    "https://proxycheck.io/v2/${ip}?vpn=1&asn=1&risk=1" -o "$f_pc" 2>/dev/null & p1=$!
  (
    local rc=0 code="000"
    code=$(curl --noproxy '*' -sS -L --connect-timeout 4 --max-time 7 -A "$UNLOCK_UA" \
      -o "$f_sc" -w '%{http_code}' "https://scamalytics.com/ip/${ip}" 2>/dev/null) || rc=$?
    printf '%s\n' "$rc" > "${f_sc}.rc"
    printf '%s\n' "$code" > "${f_sc}.code"
  ) & p2=$!
  (
    local rc=0 code="000"
    code=$(curl --noproxy '*' -sS --connect-timeout 4 --max-time 7 -A "$UNLOCK_UA" \
      -o "$f_iq" -w '%{http_code}' "https://api.ipquery.io/${ip}" 2>/dev/null) || rc=$?
    printf '%s\n' "$rc" > "${f_iq}.rc"
    printf '%s\n' "$code" > "${f_iq}.code"
  ) & p3=$!
  wait "$p1" "$p2" "$p3" 2>/dev/null || true
  [ -s "${f_sc}.rc" ] && sc_rc=$(cat "${f_sc}.rc" 2>/dev/null)
  [ -s "${f_sc}.code" ] && sc_code=$(cat "${f_sc}.code" 2>/dev/null)
  [ -s "${f_iq}.rc" ] && iq_rc=$(cat "${f_iq}.rc" 2>/dev/null)
  [ -s "${f_iq}.code" ] && iq_code=$(cat "${f_iq}.code" 2>/dev/null)

  local pc_ok=0 pc_score="" pc_proxy="" pc_type="" pc_asn="" pc_org="" pc_cc="" pc_city=""
  if [ -s "$f_pc" ] && [ "$(jq -r '.status // empty' "$f_pc" 2>/dev/null)" = "ok" ]; then
    { IFS= read -r pc_score; IFS= read -r pc_proxy; IFS= read -r pc_type; IFS= read -r pc_asn; IFS= read -r pc_org; IFS= read -r pc_cc; IFS= read -r pc_city; } < <(
      jq -r --arg ip "$ip" '.[$ip] // {} | (.risk // "" | tostring), (.proxy // ""), (.type // ""), (.asn // ""), (.provider // .organisation // ""), (.isocode // ""), (.city // "")' "$f_pc" 2>/dev/null
    )
    [[ "$pc_score" =~ ^[0-9]+$ ]] && pc_ok=1
  fi

  local sc_ok=0 sc_score="" sc_risk=""
  if [ -s "$f_sc" ]; then
    sc_score=$(grep -oE '"score"[[:space:]]*:[[:space:]]*"[0-9]+"' "$f_sc" 2>/dev/null | head -1 | sed -E 's/.*"([0-9]+)"$/\1/')
    sc_risk=$(grep -oE '"risk"[[:space:]]*:[[:space:]]*"[^"]+"' "$f_sc" 2>/dev/null | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
    [[ "$sc_score" =~ ^[0-9]+$ ]] && sc_ok=1
  fi

  local iq_ok=0 iq_score="" iq_dc="" iq_mob="" iq_vpn="" iq_prx="" iq_tor="" iq_asn="" iq_org="" iq_cc="" iq_city=""
  if [ -s "$f_iq" ] && jq -e '.risk' "$f_iq" >/dev/null 2>&1; then
    { IFS= read -r iq_score; IFS= read -r iq_dc; IFS= read -r iq_mob; IFS= read -r iq_vpn; IFS= read -r iq_prx; IFS= read -r iq_tor; IFS= read -r iq_asn; IFS= read -r iq_org; IFS= read -r iq_cc; IFS= read -r iq_city; } < <(
      jq -r '(.risk.risk_score // "" | tostring), (.risk.is_datacenter // false | tostring), (.risk.is_mobile // false | tostring), (.risk.is_vpn // false | tostring), (.risk.is_proxy // false | tostring), (.risk.is_tor // false | tostring), (.isp.asn // ""), (.isp.org // .isp.isp // ""), (.location.country_code // ""), (.location.city // "")' "$f_iq" 2>/dev/null
    )
    [[ "$iq_score" =~ ^[0-9]+$ ]] && iq_ok=1
  fi

  local asn="${iq_asn:-$pc_asn}" org="${iq_org:-$pc_org}" cc="${iq_cc:-$pc_cc}" city="${iq_city:-$pc_city}"
  local loc_str="$cc"; [ -n "$city" ] && loc_str="${loc_str:+${loc_str} · }${city}"
  local asn_str="${asn}${org:+ ${org}}"

  local ip_kind="未知"
  if [ "$iq_tor" = "true" ]; then ip_kind="Tor 节点"
  elif [ "$iq_vpn" = "true" ] || [ "${pc_type,,}" = "vpn" ]; then ip_kind="VPN 节点"
  elif [ "$iq_prx" = "true" ] || [ "$pc_proxy" = "yes" ]; then ip_kind="代理节点"
  elif [ "$iq_mob" = "true" ]; then ip_kind="移动网络"
  elif [ "$iq_dc" = "true" ] || [ "${pc_type,,}" = "hosting" ]; then ip_kind="数据中心"
  elif [ "${pc_type,,}" = "business" ]; then ip_kind="商业宽带"
  elif [ "${pc_type,,}" = "residential" ] || [ "$iq_ok" = "1" ]; then ip_kind="原生住宅"
  elif [ -n "$pc_type" ]; then ip_kind=$(purity_type_cn "$pc_type"); fi

  local max_score=-1 score_sum=0 score_cnt=0 s
  for s in "$pc_score" "$sc_score" "$iq_score"; do
    if [[ "$s" =~ ^[0-9]+$ ]]; then
      score_sum=$((score_sum + s))
      score_cnt=$((score_cnt + 1))
      [ "$s" -gt "$max_score" ] && max_score=$s
    fi
  done

  printf '\n%b[ %s 纯净度 ]%b\n' "$PURPLE" "$label" "$PLAIN"
  printf '  %b地址:%b %b%s%b\n' "$SKY" "$PLAIN" "$CYAN" "$ip" "$PLAIN"
  [ -n "$loc_str" ] && printf '  %b地区:%b %b%s%b\n' "$SKY" "$PLAIN" "$WHITE" "$loc_str" "$PLAIN"
  [ -n "$asn_str" ] && printf '  %b组织:%b %b%s%b\n' "$SKY" "$PLAIN" "$CYAN" "$asn_str" "$PLAIN"
  local kind_col="$GREEN"
  case "$ip_kind" in
    数据中心|商业宽带) kind_col="$YELLOW" ;;
    VPN*|代理*|Tor*) kind_col="$RED" ;;
    未知) kind_col="$SKY" ;;
  esac
  printf '  %b类型:%b %b%s%b\n' "$SKY" "$PLAIN" "$kind_col" "$ip_kind" "$PLAIN"
  if [ "$score_cnt" -gt 0 ]; then
    local avg_score=$((score_sum / score_cnt))
    local grade_col grade_txt
    grade_col=$(purity_score_color "$max_score")
    grade_txt=$(purity_score_grade "$max_score")
    printf '  %b评级:%b %b%s%b %b(均分%d/峰值%d)%b\n' \
      "$SKY" "$PLAIN" "$grade_col" "$grade_txt" "$PLAIN" "$SKY" "$avg_score" "$max_score" "$PLAIN"
  else
    printf '  %b评级:%b %b获取失败%b\n' "$SKY" "$PLAIN" "$RED" "$PLAIN"
  fi

  printf '  %bProxyCheck.io%b\n' "$WHITE" "$PLAIN"
  if [ "$pc_ok" = "1" ]; then
    local pc_col pc_prx_txt pc_type_txt pc_prx_col="$GREEN"
    pc_col=$(purity_score_color "$pc_score")
    pc_prx_txt="否"
    if [ "$pc_proxy" = "yes" ]; then pc_prx_txt="是"; pc_prx_col="$RED"; fi
    pc_type_txt=$(purity_type_cn "$pc_type")
    printf '    %b%s/100%b %b· %s · 代理:%b%s%b\n' "$pc_col" "$pc_score" "$PLAIN" "$SKY" "$pc_type_txt" "$pc_prx_col" "$pc_prx_txt" "$PLAIN"
  else
    printf '    %b获取失败%b\n' "$RED" "$PLAIN"
  fi

  printf '  %bScamalytics%b\n' "$WHITE" "$PLAIN"
  if [ "$sc_ok" = "1" ]; then
    local sc_col sc_risk_txt
    sc_col=$(purity_score_color "$sc_score")
    sc_risk_txt=$(purity_risk_cn "$sc_risk")
    printf '    %b%s/100%b %b· %s%b\n' "$sc_col" "$sc_score" "$PLAIN" "$SKY" "$sc_risk_txt" "$PLAIN"
  elif [ "$has_v4" = 0 ] && { [ "$sc_rc" = 6 ] || [ "$sc_rc" = 7 ] || [ "$sc_code" = 000 ]; }; then
    printf '    %b不可达(需IPv4链路)%b\n' "$YELLOW" "$PLAIN"
  elif [ "$sc_code" = "403" ] || [ "$sc_code" = "429" ] || grep -qiE 'Just a moment|cf-chl-|Attention Required!' "$f_sc" 2>/dev/null; then
    printf '    %b风控拦截%b\n' "$YELLOW" "$PLAIN"
  else
    printf '    %b获取失败%b\n' "$RED" "$PLAIN"
  fi

  printf '  %bipquery.io%b\n' "$WHITE" "$PLAIN"
  if [ "$iq_ok" = "1" ]; then
    local iq_col iq_tags=""
    iq_col=$(purity_score_color "$iq_score")
    [ "$iq_dc" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}机房"
    [ "$iq_mob" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}移动"
    [ "$iq_vpn" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}VPN"
    [ "$iq_prx" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}代理"
    [ "$iq_tor" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}Tor"
    [ -n "$iq_tags" ] || iq_tags="原生住宅"
    printf '    %b%s/100%b %b· %s%b\n' "$iq_col" "$iq_score" "$PLAIN" "$SKY" "$iq_tags" "$PLAIN"
  elif [ "$has_v4" = 0 ] && { [ "$iq_rc" = 6 ] || [ "$iq_rc" = 7 ] || [ "$iq_code" = 000 ]; }; then
    printf '    %b不可达(需IPv4链路)%b\n' "$YELLOW" "$PLAIN"
  elif [ "$iq_code" = "403" ] || [ "$iq_code" = "429" ]; then
    printf '    %b风控拦截%b\n' "$YELLOW" "$PLAIN"
  else
    printf '    %b获取失败%b\n' "$RED" "$PLAIN"
  fi
}

purity_run_and_render(){
  local ip4=$1 ip6=$2 has_v4=0
  [ -n "$ip4" ] && has_v4=1
  (
    local work_dir="" p4="" p6=""
    trap 'kill_tree "$p4"; kill_tree "$p6"; [ -n "$work_dir" ] && rm -rf -- "$work_dir"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    work_dir=$(mktemp -d) || exit 1
    if [ -n "$ip4" ]; then
      mkdir -p "$work_dir/v4"
      ( purity_probe_stack "IPv4" "$ip4" "$work_dir/v4" "$has_v4" > "$work_dir/v4.out" 2>/dev/null ) & p4=$!
    fi
    if [ -n "$ip6" ]; then
      mkdir -p "$work_dir/v6"
      ( purity_probe_stack "IPv6" "$ip6" "$work_dir/v6" "$has_v4" > "$work_dir/v6.out" 2>/dev/null ) & p6=$!
    fi
    [ -n "$p4" ] && wait "$p4" 2>/dev/null || true
    [ -n "$p6" ] && wait "$p6" 2>/dev/null || true
    [ -s "$work_dir/v4.out" ] && cat "$work_dir/v4.out"
    [ -s "$work_dir/v6.out" ] && cat "$work_dir/v6.out"
  )
}

menu_purity(){
  local refresh=1 choice exit_text="" stacks="" ip4="" ip6="" report=""
  while :; do
    if [ "$refresh" = "1" ]; then
      exit_text=$(unlock_exit_summary)
      ui_title "IP 纯净度检测"
      tell "出口类型: ${YELLOW}${exit_text}${PLAIN}"
      tell ""
      tell "${DIM}正在检测当前出口 IP 纯净度...${PLAIN}"
      stacks=$(unlock_probe_stacks)
      IFS='|' read -r ip4 ip6 <<<"$stacks"
      if [ -n "$ip4" ] || [ -n "$ip6" ]; then
        report=$(purity_run_and_render "$ip4" "$ip6")
      else
        report=""
      fi
      refresh=0
    fi
    ui_title "IP 纯净度检测"
    unlock_render_header "$exit_text" "$ip4" "$ip6" 0
    if [ -n "$ip4" ] || [ -n "$ip6" ]; then
      printf '%s\n' "$report"
    else
      tell ""
      tell_warn "当前出口 IPv4 / IPv6 均不可达, 无法进行纯净度检测"
    fi
    tell ""
    menu_item 1 "重新检测"
    menu_item 0 "返回"
    choice=$(prompt "请选择")
    case "$choice" in
      1) refresh=1 ;;
      0) break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# Module : 99_main.sh
# Layer  : Entrypoint
# Purpose: Self-update, uninstall, status dashboard, bootstrap, and CLI flag dispatch
# ------------------------------------------------------------------------------

script_git_blob_sha(){
  local file=$1 size=""
  [ -r "$file" ] || return 1
  size=$(wc -c <"$file" | tr -d '[:space:]')
  printf 'blob %s\0' "$size" | cat - "$file" | sha1sum | awk '{print $1}'
}

gh_curl_fetch(){
  local url=$1 out=$2 max_t=${3:-30} retries=${4:-3}; shift 4
  if [ -n "$NET_IPV4" ]; then
    : >"$out"
    if curl -4 -fsSL --retry "$retries" --retry-delay 2 --connect-timeout 15 -m "$max_t" "$@" "$url" -o "$out" 2>/dev/null; then
      return 0
    fi
  fi
  : >"$out"
  curl -fsSL --retry "$retries" --retry-delay 2 --connect-timeout 15 -m "$max_t" "$@" "$url" -o "$out" 2>/dev/null
}

run_update(){
  local current latest script_url script_tmp meta_tmp script_sha script_ref blob_sha self_sha
  RELEASE_JSON_CACHE=""
  reload_net_cache
  release_json_load || true
  ui_clear
  tell "正在检测 sing-box 内核更新..."
  current=$(core_version); latest=$(remote_version)
  local cur_txt="${RED}未知${PLAIN}" lat_txt="${RED}获取失败${PLAIN}"
  [ -n "$current" ] && cur_txt="${GREEN}${current}${PLAIN}"
  [ -n "$latest" ] && lat_txt="${GREEN}${latest}${PLAIN}"
  tell "本地版本: ${cur_txt}"; tell "目标版本: ${lat_txt}"
  if [ -z "$latest" ]; then tell_warn "无法获取最新版本, 请检查网络或 GitHub 访问"
  elif [ -z "$current" ]; then
    if prompt_yes "无法读取当前内核版本, 是否重新下载并安装 sing-box ${GREEN}v${latest}${PLAIN}${BOLD}${YELLOW}"; then
      run_core_reinstall "内核重新安装完成" "内核已下载, 但配置应用失败" "内核重新安装失败"
    fi
  elif [ "$current" != "$latest" ]; then
    if prompt_yes "发现新版本 ${GREEN}v${latest}${PLAIN}${BOLD}${YELLOW}, 是否立即更新"; then
      run_core_reinstall "内核更新完成" "内核更新完成, 但配置应用失败" "内核更新失败"
    fi
  else tell_ok "内核已是最新版本"; fi
  printf "\n"
  tell "正在检测 s 脚本更新..."
  tell "当前脚本版本: ${GREEN}v${SCRIPT_VERSION}${PLAIN}"
  [ -f "$SELF" ] && [ -w "$(dirname "$SELF")" ] || { tell_warn "当前脚本路径不可写, 无法自更新"; wait_key; return; }
  local ref_api="https://api.github.com/repos/88860/S-Singbox-Manager/git/ref/heads/main"
  local file_api
  meta_tmp=$(mktemp "$(dirname "$SELF")/.sbm-meta.XXXXXX") || { tell_warn "无法创建临时文件"; wait_key; return; }
  register_cleanup "$meta_tmp"
  if ! gh_curl_fetch "$ref_api" "$meta_tmp" 30 3 ||
     ! script_ref=$(jq -er '.object.sha // empty' "$meta_tmp" 2>/dev/null) ||
     ! [[ "$script_ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
    tell_warn "无法获取脚本版本校验信息, 请检查 GitHub 访问"; cleanup_release "$meta_tmp"; wait_key; return
  fi
  file_api="https://api.github.com/repos/88860/S-Singbox-Manager/contents/s.sh?ref=$script_ref"
  if ! gh_curl_fetch "$file_api" "$meta_tmp" 30 3 ||
     ! script_sha=$(jq -er '.sha // empty' "$meta_tmp" 2>/dev/null) ||
     ! [[ "$script_sha" =~ ^[0-9a-fA-F]{40}$ ]]; then
    tell_warn "无法获取脚本文件校验信息, 放弃更新"; cleanup_release "$meta_tmp"; wait_key; return
  fi
  self_sha=$(script_git_blob_sha "$SELF")
  if [ "$self_sha" = "$script_sha" ]; then
    tell_ok "脚本已是最新版本 (v${SCRIPT_VERSION})"
    cleanup_release "$meta_tmp"
    wait_key
    return
  fi
  script_url="https://raw.githubusercontent.com/88860/S-Singbox-Manager/$script_ref/s.sh"
  script_tmp=$(mktemp "$(dirname "$SELF")/.sbm-self.XXXXXX") || { tell_warn "无法创建临时文件"; cleanup_release "$meta_tmp"; wait_key; return; }
  register_cleanup "$script_tmp"
  blob_sha=""
  if gh_curl_fetch "$script_url" "$script_tmp" 30 3 && [ -s "$script_tmp" ]; then
    blob_sha=$(script_git_blob_sha "$script_tmp")
  fi
  if [ "$blob_sha" != "$script_sha" ] && command -v base64 >/dev/null 2>&1; then
    : >"$script_tmp"
    if jq -er '.content // empty' "$meta_tmp" 2>/dev/null | base64 -d >"$script_tmp" 2>/dev/null && [ -s "$script_tmp" ]; then
      blob_sha=$(script_git_blob_sha "$script_tmp")
    fi
  fi
  if [ "$blob_sha" != "$script_sha" ]; then
    local blob_api="https://api.github.com/repos/88860/S-Singbox-Manager/git/blobs/$script_sha"
    if gh_curl_fetch "$blob_api" "$script_tmp" 30 3 -H "Accept: application/vnd.github.raw+json" && [ -s "$script_tmp" ]; then
      blob_sha=$(script_git_blob_sha "$script_tmp")
    fi
  fi
  cleanup_release "$meta_tmp"
  if [ ! -s "$script_tmp" ]; then
    tell_warn "脚本下载失败, 请检查 GitHub 访问"; cleanup_release "$script_tmp"; wait_key; return
  fi
  if [ "$blob_sha" != "$script_sha" ]; then
    tell_warn "脚本完整性校验失败 (预期:${script_sha:0:8} 实际:${blob_sha:0:8}), 放弃更新"
    cleanup_release "$script_tmp"; wait_key; return
  fi
  if bash -n "$script_tmp" 2>/dev/null; then
    if cmp -s "$script_tmp" "$SELF"; then tell_ok "脚本已是最新版本 (v${SCRIPT_VERSION})"
    else
      local new_ver
      new_ver=$(sed -n 's/^SCRIPT_VERSION="\([^"]*\)"/\1/p' "$script_tmp" | head -1)
      if chmod 700 "$script_tmp" && mv -f "$script_tmp" "$SELF"; then
        unregister_cleanup "$script_tmp"
        if [ -n "$new_ver" ] && [ "$new_ver" = "$SCRIPT_VERSION" ]; then
          tell_ok "脚本已同步最新提交 (v${new_ver} / ${script_ref:0:7}), 请重新运行本脚本生效"; exit 0
        else
          tell_ok "脚本已更新${new_ver:+至 v$new_ver}, 请重新运行本脚本生效"; exit 0
        fi
      else tell_warn "脚本写入失败, 原脚本未修改"; fi
    fi
  else tell_warn "下载的脚本存在语法错误, 放弃更新"; fi
  cleanup_release "$script_tmp"
  wait_key
}

run_uninstall(){
  local packages
  ui_clear
  tell_warn "警告: 卸载将清空所有配置"
  [ "$(prompt '输入 yes 确认')" = yes ] || return
  mapfile -t packages < <(grep -v '^[[:space:]]*$' "$PKG_LOG" 2>/dev/null)
  systemctl disable --now sing-box 2>/dev/null
  rm -f "$SERVICE_UNIT" "$DROPIN"
  rmdir "$DROPIN_DIR" 2>/dev/null
  systemctl daemon-reload
  clear_hopping_rules
  wg_kernel_teardown_all
  ip link del "$TUN_IF" 2>/dev/null
  reload_net_cache
  sync_resolved_dns_route
  command -v resolvectl >/dev/null 2>&1 && resolvectl flush-caches 2>/dev/null || true
  systemctl is-active --quiet systemd-resolved 2>/dev/null && systemctl restart systemd-resolved 2>/dev/null || true
  rm -rf "$SB_DIR" "$SBM_DIR" /var/lib/sing-box "$CORE" "${CORE}.bak" "${CORE}.new" "$SHORTCUT"
  if [ ${#packages[@]} -gt 0 ]; then
    tell "脚本曾安装过: [ ${packages[*]} ]"
    if prompt_yes "是否移除依赖组件"; then
      DEBIAN_FRONTEND=noninteractive apt-get remove -y -q "${packages[@]}" >/dev/null 2>&1
    fi
  fi
  rm -f "$SELF"
  tell_ok "清理完成"
  exit 0
}

menu_status(){
  local os core arch mem up_secs up_days up_hours up_mins up sb_ver sb_ver_txt sb_asset s_state ip_block="" refresh=1 choice
  while :; do
    if [ "$refresh" = 1 ]; then
      os=$(sed -n 's/^PRETTY_NAME="\(.*\)"/\1/p' /etc/os-release)
      core=$(uname -r)
      arch=$(uname -m)
      mem=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}/MemFree/{f=$2}/Buffers/{b=$2}/^Cached/{c=$2}END{if(a=="")a=f+b+c; printf "%d / %d MB",(t-a)/1024,t/1024}' /proc/meminfo)
      up_secs=$(cut -d. -f1 /proc/uptime)
      up_days=$((up_secs / 86400)); up_hours=$(((up_secs % 86400) / 3600)); up_mins=$(((up_secs % 3600) / 60))
      up=""
      [ "$up_days" -gt 0 ] && up="${up_days}天"
      [ "$up_hours" -gt 0 ] && up="${up}${up_hours}小时"
      [ "$up_mins" -gt 0 ] && up="${up}${up_mins}分钟"
      [ -z "$up" ] && up="不足1分钟"
      sb_ver=$(core_version)
      sb_asset=$(state_get asset)
      sb_ver_txt="${RED}无${PLAIN}"
      [ -n "$sb_ver" ] && sb_ver_txt="${GREEN}${sb_ver}${PLAIN}"
      s_state="${RED}未运行${PLAIN}"
      systemctl is-active --quiet sing-box && s_state="${GREEN}正常运行${PLAIN}"
      ui_title "状态与更新"
      tell "${SKY}系统版本:${PLAIN} ${CYAN}${os}${PLAIN}"
      tell "${SKY}内核架构:${PLAIN} ${CYAN}${core}${PLAIN} ${PURPLE}(${arch})${PLAIN}"
      tell "${SKY}内存状态:${PLAIN} ${YELLOW}${mem}${PLAIN}"
      tell "${SKY}运行时间:${PLAIN} ${GREEN}${up}${PLAIN}"
      tell "${SKY}sing-box:${PLAIN} ${s_state}"
      tell "${SKY}sing-box 版本:${PLAIN} ${sb_ver_txt} ${PURPLE}(${sb_asset:-未知})${PLAIN}"
      tell "${SKY}脚本版本:${PLAIN} ${GREEN}v${SCRIPT_VERSION}${PLAIN}"
      tell ""
      tell "${DIM}正在检测出口 IP...${PLAIN}"
      ip_block=$(render_client_ip_status)
      refresh=0
    fi
    ui_title "状态与更新"
    tell "${SKY}系统版本:${PLAIN} ${CYAN}${os}${PLAIN}"
    tell "${SKY}内核架构:${PLAIN} ${CYAN}${core}${PLAIN} ${PURPLE}(${arch})${PLAIN}"
    tell "${SKY}内存状态:${PLAIN} ${YELLOW}${mem}${PLAIN}"
    tell "${SKY}运行时间:${PLAIN} ${GREEN}${up}${PLAIN}"
    tell "${SKY}sing-box:${PLAIN} ${s_state}"
    tell "${SKY}sing-box 版本:${PLAIN} ${sb_ver_txt} ${PURPLE}(${sb_asset:-未知})${PLAIN}"
    tell "${SKY}脚本版本:${PLAIN} ${GREEN}v${SCRIPT_VERSION}${PLAIN}"
    tell ""
    [ -n "$ip_block" ] && printf '%s\n' "$ip_block"
    tell ""
    menu_item 1 "解锁查询"
    menu_item 2 "纯净度检测"
    menu_item 3 "检测更新"
    menu_item 4 "彻底卸载"
    menu_item 0 "返回"
    choice=$(prompt "请选择")
    case "$choice" in
      1) menu_unlock; refresh=1 ;;
      2) menu_purity; refresh=1 ;;
      3) run_update; refresh=1 ;;
      4) run_uninstall ;;
      0) break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

bootstrap(){
  init_dirs || exit 1
  check_dependencies || exit 1
  chmod 700 "$SELF" 2>/dev/null
  [ -f "$SELF" ] && [ "$SELF" != "$SHORTCUT" ] && ln -sf "$SELF" "$SHORTCUT" 2>/dev/null
  local had_net_cache=0 _bootstrap_conf config_rebuilt=0
  [ -f "$NET_CACHE" ] && had_net_cache=1
  load_net_cache
  [ "$had_net_cache" = 1 ] && probe_network_stack_async
  if [ ! -x "$CORE" ]; then
    tell "${CYAN}首次运行, 安装 sing-box...${PLAIN}"
    install_core || exit 1
  fi
  SERVICE_UNIT_CHANGED=0
  write_service || exit 1
  systemctl enable sing-box >/dev/null 2>&1 || true
  if [ ! -f "$CONFIG" ]; then
    _bootstrap_conf=$(mktemp) || exit 1
    register_cleanup "$_bootstrap_conf"
    if ! build_config >"$_bootstrap_conf" 2>/dev/null || [ ! -s "$_bootstrap_conf" ] || ! json_write "$CONFIG" <"$_bootstrap_conf"; then
      cleanup_release "$_bootstrap_conf"
      tell_warn "初始配置生成失败, 请进入菜单检查"
      wait_key
      return 0
    fi
    cleanup_release "$_bootstrap_conf"
    config_rebuilt=1
  fi
  if ! "$CORE" check -c "$CONFIG" >/dev/null 2>&1; then
    _bootstrap_conf=$(mktemp) || exit 1
    register_cleanup "$_bootstrap_conf"
    if build_config >"$_bootstrap_conf" 2>/dev/null && [ -s "$_bootstrap_conf" ] && "$CORE" check -c "$_bootstrap_conf" >/dev/null 2>&1; then
      json_write "$CONFIG" <"$_bootstrap_conf" || { cleanup_release "$_bootstrap_conf"; tell_warn "配置写入失败"; wait_key; return 0; }
      cleanup_release "$_bootstrap_conf"
      config_rebuilt=1
      tell_ok "sing-box 配置已重建"
    else
      cleanup_release "$_bootstrap_conf"
      tell_warn "sing-box 配置存在异常, 请进入菜单排查或删除异常节点"
      wait_key
      return 0
    fi
  fi
  if systemctl is-active --quiet sing-box; then
    if [ "$SERVICE_UNIT_CHANGED" = 1 ] || [ "$config_rebuilt" = 1 ]; then
      timeout 15 systemctl restart sing-box >/dev/null 2>&1 || { tell_warn "sing-box 重启失败, 请进入菜单排查"; wait_key; return 0; }
    fi
  else
    timeout 15 systemctl start sing-box >/dev/null 2>&1 || { tell_warn "sing-box 启动失败, 请进入菜单排查"; wait_key; return 0; }
  fi
  sync_hopping_rules || { tell_warn "跳跃规则同步失败, 请进入菜单检查"; wait_key; return 0; }
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case $1 in
    -v|--version)
      echo -e "s ${GREEN}v${SCRIPT_VERSION}${PLAIN}"
      exit 0 ;;
  esac

  [ "$(id -u)" -eq 0 ] || { echo -e "${RED}[✗] 权限不足: 请使用 root 用户运行${PLAIN}"; exit 1; }

  case $1 in
    --wg-pre)
      init_dirs || exit 1
      reload_net_cache
      wg_kernel_sync_ifaces || exit 1
      exit 0 ;;
    --sync)
      init_dirs || exit 1
      reload_net_cache
      wg_kernel_sync_routing || exit 1
      [ "$(state_get exit 2>/dev/null)" = wireguard ] && wg_cli_failover_ep || true
      sync_hopping_rules || exit 1
      if [ -f "$CONFIG" ] && jq -e '.inbounds[]? | select(.type=="tun")' "$CONFIG" >/dev/null 2>&1; then
        for _ in $(seq 1 25); do ip link show "$TUN_IF" >/dev/null 2>&1 && break; sleep 0.2; done
      fi
      sync_resolved_dns_route
      exit 0 ;;
    --clear-hopping)
      reload_net_cache
      clear_hopping_rules
      sync_resolved_dns_route
      exit 0 ;;
  esac

  bootstrap || exit 1

  while :; do
    ui_title "s 管理器"
        menu_item 1 "服务端管理"
    menu_item 2 "客户端管理"
    menu_item 3 "WireGuard 管理"
    menu_item 4 "WARP 管理"
    menu_item 5 "状态与更新"
    menu_item 0 "退出"
        case $(prompt "请选择") in
      1) menu_server ;;
      2) menu_client ;;
      3) menu_wireguard ;;
      4) menu_warp ;;
      5) menu_status ;;
      0) ui_clear; exit 0 ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
fi
