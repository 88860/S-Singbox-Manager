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

