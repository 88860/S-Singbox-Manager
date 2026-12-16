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

