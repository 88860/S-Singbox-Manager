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
  prompt_hy2_cc "创建 Hysteria2" 3 0 0 bbr_profile up_mbps down_mbps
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
