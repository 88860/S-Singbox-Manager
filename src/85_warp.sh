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

