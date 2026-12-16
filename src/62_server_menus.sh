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
    local del_name="" _del_kind="" _del_meta=""
    if _del_meta=$(server_node_meta "$file"); then
      IFS=$'\x1f' read -r del_name _del_kind was_acme <<<"$_del_meta"
    else
      was_acme=""
    fi
    [ -n "$del_name" ] || del_name=$(basename "$file"); prompt_yes "确认删除 $del_name" || continue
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
  local file port proto status count=0 tcp_list udp_list exit_txt n_name n_kind _n_meta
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
    n_name=""; n_kind=""; _n_meta=""
    count=$((count+1))
    _n_meta=$(jq -r '[(.name // .tag // ""), (.kind // ""), (.port // "" | tostring), (.proto // "")] | join("\u001f")' "$file" 2>/dev/null) || { tell_warn "节点配置读取失败: $file"; continue; }
    IFS=$'\x1f' read -r n_name n_kind port proto <<<"$_n_meta"
    if [ "$n_kind" = shadowsocks ]; then
      { grep -qx "$port" <<<"$tcp_list" || grep -qx "$port" <<<"$udp_list"; } && status="${GREEN}正常监听${PLAIN}" || status="${RED}未在监听${PLAIN}"
    elif [ "$proto" = u ]; then
      grep -qx "$port" <<<"$udp_list" && status="${GREEN}正常监听${PLAIN}" || status="${RED}未在监听${PLAIN}"
    else
      grep -qx "$port" <<<"$tcp_list" && status="${GREEN}正常监听${PLAIN}" || status="${RED}未在监听${PLAIN}"
    fi
    tell ""; tell "${PURPLE}${n_name}${PLAIN} ${CYAN}[${n_kind}]${PLAIN} ${SKY}| 端口${PLAIN} ${YELLOW}${port}${PLAIN} ${status}"
    render_share_uri "$file"
  done
  [ "$count" = 0 ] && tell "\n暂无节点"
  render_certificate_status; wait_key
}

menu_change_domain(){
  local new_domain old_domain old_state file count=0 email mode had_new_assets=0 status reset_challenge=0 d_name d_kind d_tls _d_meta
  ui_title "更换域名"
  old_domain=$(state_get domain || true)
  tell "当前域名: ${old_domain:-无}"; tell "绑定节点:"
  for file in "$NODE_DIR"/*.json; do
    [ -e "$file" ] || continue
    d_name=""; d_kind=""; d_tls=""; _d_meta=""
    _d_meta=$(server_node_meta "$file") || continue
    IFS=$'\x1f' read -r d_name d_kind d_tls <<<"$_d_meta"
    if [ "$d_tls" = acme ]; then tell "- ${d_name} [${d_kind}]"; count=$((count+1)); fi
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
