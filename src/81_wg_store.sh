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
    awk -v s="$ip" 'BEGIN{
      if (s ~ /:::/ || s ~ /^:[^:]/ || s ~ /[^:]:$/) exit 1
      c = gsub(/::/, "::", s)
      if (c > 1) exit 1
      if (c == 1) {
        split(s, sides, "::")
        n1 = (sides[1] == "" ? 0 : split(sides[1], g1, ":"))
        n2 = (sides[2] == "" ? 0 : split(sides[2], g2, ":"))
        if (n1 + n2 > 7) exit 1
        for (i = 1; i <= n1; i++) if (length(g1[i]) < 1 || length(g1[i]) > 4 || g1[i] !~ /^[0-9A-Fa-f]+$/) exit 1
        for (i = 1; i <= n2; i++) if (length(g2[i]) < 1 || length(g2[i]) > 4 || g2[i] !~ /^[0-9A-Fa-f]+$/) exit 1
      } else {
        n = split(s, g, ":")
        if (n != 8) exit 1
        for (i = 1; i <= n; i++) if (length(g[i]) < 1 || length(g[i]) > 4 || g[i] !~ /^[0-9A-Fa-f]+$/) exit 1
      }
      exit 0
    }'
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
  while IFS=$'\x1f' read -r peer_name peer_ipv4 peer_ipv6 peer_pub; do
    idx=$((idx + 1))
    [ -n "$peer_name" ] || peer_name="客户端 $idx"
    tell ""
    tell "${PURPLE}客户端 ${idx}: ${PLAIN}${WHITE}${peer_name}${PLAIN}"
    tell "${SKY}IPv4: ${PLAIN}${CYAN}${peer_ipv4}${PLAIN}"
    tell "${SKY}IPv6: ${PLAIN}${CYAN}${peer_ipv6}${PLAIN}"
    tell "${SKY}公钥: ${PLAIN}${PURPLE}${peer_pub}${PLAIN}"
  done < <(jq -r '(.clients // [])[] | [(.name // ""), (.ipv4 // ""), (.ipv6 // ""), (.public_key // "")] | join("\u001f")' "$file" 2>/dev/null)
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
