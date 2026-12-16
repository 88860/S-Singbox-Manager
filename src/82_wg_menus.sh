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
