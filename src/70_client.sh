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
    ip=$(cut -f1 <<<"$info4"); country=$(cut -f2 <<<"$info4"); asn=$(cut -f3 <<<"$info4"); name=$(cut -f4 <<<"$info4")
    tell "IPv4: ${GREEN}${ip}${PLAIN} | 地区: ${YELLOW}${country}${PLAIN}"
    tell "所属: ${CYAN}${name}${PLAIN} | ASN: ${PURPLE}${asn}${PLAIN}"
  else tell "IPv4: ${RED}无或不可用${PLAIN}"; fi
  if [ -n "$info6" ]; then
    ip=$(cut -f1 <<<"$info6"); country=$(cut -f2 <<<"$info6"); asn=$(cut -f3 <<<"$info6"); name=$(cut -f4 <<<"$info6")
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

