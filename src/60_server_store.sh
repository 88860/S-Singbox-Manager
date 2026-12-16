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
