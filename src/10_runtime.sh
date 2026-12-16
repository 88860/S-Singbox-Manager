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

