# ------------------------------------------------------------------------------
# Module : 20_network.sh
# Layer  : Network
# Purpose: Interface/stack detection, port validation, hopping rules, and resolved DNS sync
# ------------------------------------------------------------------------------

NET_IPV4=""
NET_IPV6=""
NET_IF_V4=""
NET_IF_V6=""
NET_STACK=""
IPV6_OK=0

is_managed_virtual_iface(){
  case "$1" in
    "$TUN_IF"|"$WG_SRV_IF"|"$WG_CLI_IF"|"$WARP_IF") return 0 ;;
    *) return 1 ;;
  esac
}

exit_tunnel_active(){
  ip link show "$TUN_IF" >/dev/null 2>&1 || ip link show "$WG_CLI_IF" >/dev/null 2>&1 || ip link show "$WARP_IF" >/dev/null 2>&1
}

default_iface(){
  local family=$1 target iface targets
  iface=$(ip -"$family" route show table main default 2>/dev/null | awk -v t1="$TUN_IF" -v t2="$WG_SRV_IF" -v t3="$WG_CLI_IF" -v t4="$WARP_IF" '{for(i=1;i<NF;i++) if($i=="dev" && $(i+1)!=t1 && $(i+1)!=t2 && $(i+1)!=t3 && $(i+1)!=t4){print $(i+1); exit}}')
  if [ -z "$iface" ]; then
    if [ "$family" = 4 ]; then targets="1.1.1.1 8.8.8.8"; else targets="2606:4700:4700::1111 2001:4860:4860::8888"; fi
    for target in $targets; do
      iface=$(ip -"$family" route get "$target" 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}')
      is_managed_virtual_iface "$iface" && iface=""
      [ -n "$iface" ] && break
    done
  fi
  printf '%s' "$iface"
}

resolve_addresses(){
  local host=$1 encoded qtype out if4 if6 v4_dead=0 dst provider url host_hdr
  if [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ "$host" =~ ^[0-9A-Fa-f:]+$ && "$host" == *:* ]]; then
    printf '%s\n' "$host"
    return 0
  fi
  if4=${NET_IF_V4:-$(default_iface 4)}
  if6=${NET_IF_V6:-$(default_iface 6)}
  encoded=$(uri_encode "$host")
  {
    for qtype in A AAAA; do
      out=""
      if [ "$v4_dead" = 0 ] && [ -n "$if4" ]; then
        for provider in \
          "cloudflare-dns.com|1.1.1.1|/dns-query" \
          "dns.google|8.8.8.8|/resolve"; do
          IFS='|' read -r host_hdr dst url <<<"$provider"
          if out=$(curl -4 -fsS --connect-timeout 1.5 -m 2.5 --interface "$if4" --resolve "${host_hdr}:443:${dst}" -H 'accept: application/dns-json' "https://${host_hdr}${url}?name=$encoded&type=$qtype" 2>/dev/null) && jq -e '.Status == 0 or .Status == 3' >/dev/null 2>&1 <<<"$out"; then
            break
          fi
          out=""
        done
        [ -n "$out" ] || v4_dead=1
      fi
      if [ -z "$out" ] && [ -n "$if6" ]; then
        for provider in \
          "cloudflare-dns.com|2606:4700:4700::1111|/dns-query" \
          "dns.google|2001:4860:4860::8888|/resolve"; do
          IFS='|' read -r host_hdr dst url <<<"$provider"
          if out=$(curl -6 -fsS --connect-timeout 1.5 -m 2.5 --interface "$if6" --resolve "${host_hdr}:443:[${dst}]" -H 'accept: application/dns-json' "https://${host_hdr}${url}?name=$encoded&type=$qtype" 2>/dev/null) && jq -e '.Status == 0 or .Status == 3' >/dev/null 2>&1 <<<"$out"; then
            break
          fi
          out=""
        done
      fi
      [ -n "$out" ] && jq -r '.Answer[]? | select(.type==1 or .type==28) | .data // empty' <<<"$out" 2>/dev/null
    done
  } | grep -v '^[[:space:]]*$' | sort -u
}

is_cgnat_v4(){
  local ip=$1 a b
  IFS=. read -r a b _ <<<"$ip"
  [ "$a" = "100" ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ]
}

is_public_v4(){
  local ip=$1
  [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || return 1
  case "$ip" in
    0.*|10.*|127.*|169.254.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|198.18.*|198.19.*|104.18.0.0) return 1 ;;
    *) is_cgnat_v4 "$ip" && return 1 ;;
  esac
  return 0
}

is_public_v6(){
  local ip=$1
  [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] && [[ "$ip" == *:* ]] || return 1
  case "${ip,,}" in
    ::|::1|fe80:*|fc*|fd*|ff*|::ffff:*) return 1 ;;
  esac
  return 0
}

_probe_trace_family(){
  local fam=$1 iface=$2 out_file=$3 mask=32 ip_flag=-4; shift 3
  [ "$fam" = 6 ] && { mask=128; ip_flag=-6; }
  local pref=$((1000 + (BASHPID % 6000))) resp cur_ip="" dst ip warp rdst
  trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
  trap '[ -n "$cur_ip" ] && ip "$ip_flag" rule del pref "$pref" oif "$iface" to "${cur_ip}/${mask}" lookup main 2>/dev/null || true' EXIT
  while ip "$ip_flag" rule show 2>/dev/null | awk '{print $1}' | grep -qx "${pref}:"; do pref=$((pref+1)); [ "$pref" -lt 9000 ] || break; done
  for dst in "$@"; do
    cur_ip=""
    if [ "$pref" -lt 9000 ] && ip "$ip_flag" rule add pref "$pref" oif "$iface" to "${dst}/${mask}" lookup main 2>/dev/null; then
      cur_ip="$dst"
    fi
    rdst="$dst"; [ "$fam" = 6 ] && rdst="[${dst}]"
    resp=$(curl "$ip_flag" -fsS --connect-timeout 2 -m 3 --interface "$iface" --resolve "one.one.one.one:443:${rdst}" "https://one.one.one.one/cdn-cgi/trace" 2>/dev/null) || resp=""
    if [ -n "$cur_ip" ]; then
      ip "$ip_flag" rule del pref "$pref" oif "$iface" to "${cur_ip}/${mask}" lookup main 2>/dev/null || true
      cur_ip=""
    fi
    warp=$(awk -F= '$1=="warp"{gsub(/\r/,"",$2); print $2; exit}' <<<"$resp")
    case "$warp" in on|plus) continue ;; esac
    ip=$(awk -F= '$1=="ip"{gsub(/\r/,"",$2); print $2; exit}' <<<"$resp")
    if { [ "$fam" = 4 ] && is_public_v4 "$ip"; } || { [ "$fam" = 6 ] && is_public_v6 "$ip"; }; then
      printf '%s\n' "$ip" > "$out_file"
      exit 0
    fi
  done
  exit 1
}

probe_network_stack(){
  local prev_v4=$NET_IPV4 prev_v6=$NET_IPV6
  NET_IF_V4=$(default_iface 4)
  NET_IF_V6=$(default_iface 6)
  local local_v4="" local_v6="" nic_v4_list="" nic_v6_list="" nic_pub_v4="" _ip
  if [ -n "$NET_IF_V4" ]; then
    nic_v4_list=$(ip -4 addr show dev "$NET_IF_V4" scope global 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1)
    local_v4=$(head -1 <<<"$nic_v4_list")
    while IFS= read -r _ip; do
      if is_public_v4 "$_ip"; then nic_pub_v4="$_ip"; break; fi
    done <<<"$nic_v4_list"
  fi
  if [ -n "$NET_IF_V6" ]; then
    nic_v6_list=$(ip -6 addr show dev "$NET_IF_V6" scope global 2>/dev/null | awk '/inet6 / && !/tentative|dadfailed/ && tolower($2) !~ /^(fe80:|fc|fd|ff|::ffff:)/{print tolower($2)}' | cut -d/ -f1)
    local_v6=$(head -1 <<<"$nic_v6_list")
  fi
  if [ -z "$local_v4" ] && [ -z "$local_v6" ]; then
    NET_IPV4=""; NET_IPV6=""; NET_STACK="none"; IPV6_OK=0; return 1
  fi
  local ip4="" ip6="" tun_active=0
  if exit_tunnel_active; then
    tun_active=1
  else
    local tmp4="" tmp6="" p4="" p6=""
    if [ -n "$local_v4" ]; then
      tmp4=$(mktemp) || return 1
      register_cleanup "$tmp4"
      ( _probe_trace_family 4 "$NET_IF_V4" "$tmp4" 1.1.1.1 1.0.0.1 ) & p4=$!
      register_pid "$p4"
    fi
    if [ -n "$local_v6" ]; then
      tmp6=$(mktemp) || { [ -n "$p4" ] && { kill_tree "$p4"; wait "$p4" 2>/dev/null || true; unregister_pid "$p4"; }; cleanup_release "$tmp4"; return 1; }
      register_cleanup "$tmp6"
      ( _probe_trace_family 6 "$NET_IF_V6" "$tmp6" 2606:4700:4700::1111 2606:4700:4700::1001 ) & p6=$!
      register_pid "$p6"
    fi
    [ -n "$p4" ] && { wait "$p4" 2>/dev/null || true; unregister_pid "$p4"; }
    [ -n "$p6" ] && { wait "$p6" 2>/dev/null || true; unregister_pid "$p6"; }
    if [ -n "$tmp4" ]; then ip4=$(tr -d '\n ' < "$tmp4" 2>/dev/null); cleanup_release "$tmp4"; fi
    if [ -n "$tmp6" ]; then ip6=$(tr -d '\n ' < "$tmp6" 2>/dev/null); cleanup_release "$tmp6"; fi
    if exit_tunnel_active; then
      tun_active=1; ip4=""; ip6=""
    fi
  fi
  if [ "$tun_active" = 1 ]; then
    local c_v4="" c_v6="" c_if4="" c_if6="" c_stack="" c_v6ok=""
    if [ -f "$NET_CACHE" ]; then
      { IFS= read -r c_v4; IFS= read -r c_v6; IFS= read -r c_if4; IFS= read -r c_if6; IFS= read -r c_stack; IFS= read -r c_v6ok; } < "$NET_CACHE" 2>/dev/null || true
    fi
    [ -n "$c_v4" ] || c_v4="$prev_v4"
    [ -n "$c_v6" ] || c_v6="$prev_v6"
    if [ -n "$local_v4" ]; then
      if [ -n "$nic_pub_v4" ]; then
        if is_public_v4 "$c_v4" && grep -Fqx "$c_v4" <<<"$nic_v4_list"; then
          ip4="$c_v4"
        else
          ip4="$nic_pub_v4"
        fi
      elif is_public_v4 "$c_v4"; then
        ip4="$c_v4"
      fi
    fi
    if [ -n "$local_v6" ]; then
      if is_public_v6 "$c_v6" && grep -Fqx "${c_v6,,}" <<<"$nic_v6_list"; then
        ip6="$c_v6"
      elif [ "$c_v6ok" = 0 ] && [ -z "$c_v6" ] && [ -n "$c_stack" ] && [ "$c_stack" != none ]; then
        ip6=""
      elif (
        local pref=$((1000 + (BASHPID % 6000))) dst cur_ip=""
        trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
        trap '[ -n "$cur_ip" ] && ip -6 rule del pref "$pref" oif "$NET_IF_V6" to "$cur_ip/128" lookup main 2>/dev/null || true' EXIT
        while ip -6 rule show 2>/dev/null | awk '{print $1}' | grep -qx "${pref}:"; do pref=$((pref+1)); [ "$pref" -lt 9000 ] || exit 1; done
        for dst in 2606:4700:4700::1111 2606:4700:4700::1001 2001:4860:4860::8888 2001:4860:4860::8844; do
          cur_ip="$dst"
          ip -6 rule add pref "$pref" oif "$NET_IF_V6" to "$dst/128" lookup main 2>/dev/null || { cur_ip=""; continue; }
          if timeout 2s ping -6 -I "$NET_IF_V6" -c 1 -W 2 "$dst" >/dev/null 2>&1; then
            ip -6 rule del pref "$pref" oif "$NET_IF_V6" to "$dst/128" lookup main 2>/dev/null || true
            cur_ip=""
            exit 0
          fi
          ip -6 rule del pref "$pref" oif "$NET_IF_V6" to "$dst/128" lookup main 2>/dev/null || true
          cur_ip=""
        done
        exit 1
      ); then
        ip6="$local_v6"
      fi
    fi
  fi
  is_public_v4 "$ip4" || ip4=""
  is_public_v6 "$ip6" || ip6=""
  NET_IPV4="$ip4"; NET_IPV6="$ip6"
  if [ -n "$ip4" ] && [ -n "$ip6" ]; then NET_STACK="both"
  elif [ -n "$ip4" ]; then NET_STACK="v4"
  elif [ -n "$ip6" ]; then NET_STACK="v6"
  else NET_STACK="none"; fi

  IPV6_OK=0
  [ -n "$ip6" ] && [ -n "$NET_IF_V6" ] && IPV6_OK=1
  [ "$NET_STACK" != none ] && return 0
  return 1
}

save_net_cache(){
  [ -n "$NET_STACK" ] && [ "$NET_STACK" != none ] || return 1
  local tmp
  tmp=$(mktemp "${NET_CACHE}.XXXXXX") || return 1
  register_cleanup "$tmp"
  if ! printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$NET_IPV4" "$NET_IPV6" "$NET_IF_V4" "$NET_IF_V6" "$NET_STACK" "$IPV6_OK" > "$tmp" || ! mv -f "$tmp" "$NET_CACHE"; then
    cleanup_release "$tmp"; return 1
  fi
  unregister_cleanup "$tmp"
}

probe_network_stack_async(){
  (
    CLEANUP_PATHS=(); CLEANUP_PIDS=(); CERT_BG_PID=""; CERT_PENDING_NODE=""; CERT_PENDING_APPLIED=0
    APPLY_CONFIG_INSTALLED=0; WARP_ROLLBACK_ACTIVE=0; WARP_ROLLBACK_APPLIED=0
    INSTALL_TMP_DIR=""
    WARP_PRE_REG_BAK=""; CERT_PRE_STATE=""
    trap cleanup_on_exit EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    exec 7>"${NET_CACHE}.lock" || exit 0
    flock -n 7 || exit 0
    probe_network_stack || exit 1
    save_net_cache || exit 1
  ) </dev/null >/dev/null 2>&1 &
}

load_net_cache(){
  if [ -f "$NET_CACHE" ]; then
    if ! { IFS= read -r NET_IPV4; IFS= read -r NET_IPV6
      IFS= read -r NET_IF_V4; IFS= read -r NET_IF_V6
      IFS= read -r NET_STACK; IFS= read -r IPV6_OK; } < "$NET_CACHE"; then
      NET_STACK=""
    fi
  fi
  if [ -z "$NET_STACK" ] || [ "$NET_STACK" = none ]; then
    probe_network_stack || return 1
    save_net_cache || return 1
  fi
}

reload_net_cache(){
  [ -f "$NET_CACHE" ] || return 0
  local v4 v6 if4 if6 st v6ok
  if { IFS= read -r v4; IFS= read -r v6; IFS= read -r if4; IFS= read -r if6; IFS= read -r st; IFS= read -r v6ok; } < "$NET_CACHE" && [ -n "$st" ] && [ "$st" != none ]; then
    NET_IPV4="$v4"; NET_IPV6="$v6"; NET_IF_V4="$if4"; NET_IF_V6="$if6"; NET_STACK="$st"; IPV6_OK="$v6ok"
  fi
}

kernel_ipv6_enabled(){ [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" != 1 ]; }

validate_port(){
  local port=$1 proto=$2 allow=${3:-}
  is_pos_int "$port" && [ "$port" -le 65535 ] || { tell_warn "端口格式无效" >&2; return 1; }
  [ "$port" = 80 ] && { tell_warn "端口 80 已保留给证书签发" >&2; return 1; }
  [ "$port" = "$WG_DNS_PORT" ] && { tell_warn "端口 $WG_DNS_PORT 已保留给内部 DNS" >&2; return 1; }
  [ "$port" = 443 ] && [ "$proto" != "u" ] && [ "$(state_get challenge)" = "alpn" ] && { tell_warn "端口 443 已保留给 ALPN 证书签发" >&2; return 1; }
  [ "$port" = "$allow" ] && return 0
  grep -qx "$port" <<<"$(protected_ports)" && { tell_warn "已被节点或 SSH 占用" >&2; return 1; }
  if [ "$proto" = "u" ] || [ "$proto" = "tu" ]; then
    local hf hop_range hop_low hop_high
    for hf in "$NODE_DIR"/*.json; do
      [ -e "$hf" ] || continue
      [ "$(jq -r '.kind' "$hf" 2>/dev/null)" = "hysteria2" ] || continue
      hop_range=$(jq -r '.hopping//""' "$hf" 2>/dev/null)
      [ -n "$hop_range" ] || continue
      [[ "$hop_range" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || continue
      hop_low=${hop_range%-*}; hop_high=${hop_range#*-}
      [ "$port" -ge "$hop_low" ] && [ "$port" -le "$hop_high" ] && { tell_warn "端口 $port 落入已有 Hysteria2 跳跃范围 $hop_range" >&2; return 1; }
    done
  fi
  if [ "$proto" = "tu" ]; then
    { grep -qx "$port" <<<"$(listening_ports t)" || grep -qx "$port" <<<"$(listening_ports u)"; } && { tell_warn "端口被占用" >&2; return 1; }
  else
    grep -qx "$port" <<<"$(listening_ports "$proto")" && { tell_warn "端口被占用" >&2; return 1; }
  fi
  return 0
}

prompt_port(){
  local proto=$1 allow=${2:-} def_override=${3:-} port def_port
  while :; do
    def_port=${def_override:-${allow:-$(random_port)}}
    port=$(prompt "监听端口" "$def_port")
    validate_port "$port" "$proto" "$allow" && { printf '%s' "$port"; return 0; }
  done
}

validate_range(){
  local range=$1 extra_port=${2:-} low high port
  [[ $range =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]] || { tell_warn "格式应为 20000-30000"; return 1; }
  low=${range%-*}; high=${range#*-}
  [ "$low" -ge 1 ] && [ "$high" -le 65535 ] && [ "$low" -lt "$high" ] || { tell_warn "端口范围不合法"; return 1; }
  for port in $(listening_ports u) $(protected_ports) $extra_port 80 443; do
    [ "$port" -ge "$low" ] && [ "$port" -le "$high" ] && { tell_warn "范围内包含系统保留或节点端口: $port"; return 1; }
  done
  return 0
}

probe_target_latency(){
  local server=$1 result=$2 latency_file=${3:-} iface family out ms deadline left step_t targets target
  command -v ping >/dev/null 2>&1 || { echo fail >"$result"; return 1; }
  if [[ "$server" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ "$server" =~ ^[0-9A-Fa-f:]+$ && "$server" == *:* ]]; then
    targets=$server
  else
    targets=$(resolve_addresses "$server")
  fi
  [ -n "$targets" ] || { echo fail >"$result"; return 1; }
  local -a list4=() list6=() ordered=()
  while IFS= read -r target; do
    if [[ "$target" =~ ^[0-9A-Fa-f:]+$ && "$target" == *:* ]]; then
      [ "${#list6[@]}" -lt 2 ] && list6+=("$target")
    elif [[ "$target" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
      [ "${#list4[@]}" -lt 2 ] && list4+=("$target")
    fi
  done <<<"$targets"
  if [ -n "$NET_IF_V6" ] && [ "$IPV6_OK" = 1 ]; then
    [ -n "${list6[0]:-}" ] && ordered+=("${list6[0]}")
    [ -n "${list4[0]:-}" ] && ordered+=("${list4[0]}")
    [ -n "${list6[1]:-}" ] && ordered+=("${list6[1]}")
    [ -n "${list4[1]:-}" ] && ordered+=("${list4[1]}")
  else
    [ -n "${list4[0]:-}" ] && ordered+=("${list4[0]}")
    [ -n "${list6[0]:-}" ] && ordered+=("${list6[0]}")
    [ -n "${list4[1]:-}" ] && ordered+=("${list4[1]}")
    [ -n "${list6[1]:-}" ] && ordered+=("${list6[1]}")
  fi
  deadline=$((SECONDS+4))
  for target in "${ordered[@]}"; do
    [ -n "$target" ] || continue
    left=$((deadline-SECONDS)); [ "$left" -gt 0 ] || break
    step_t=$((left > 1 ? 1 : left))
    if [[ "$target" =~ ^[0-9A-Fa-f:]+$ && "$target" == *:* ]]; then
      [ -n "$NET_IF_V6" ] || continue; iface=$NET_IF_V6; family=6
    else
      [ -n "$NET_IF_V4" ] || continue; iface=$NET_IF_V4; family=4
    fi
    out=$(timeout "${step_t}s" ping -"$family" -I "$iface" -c 1 -W "$step_t" "$target" 2>/dev/null)
    if [ $? -eq 0 ]; then
      ms=$(awk -F'time=' '/time=/{gsub(/ ms.*/,"",$2); printf "%.0f\n",$2; exit}' <<<"$out")
      if [[ "$ms" =~ ^[0-9]+$ ]]; then
        echo ok >"$result"
        [ -n "$latency_file" ] && printf '%s\n' "$ms" >"$latency_file"
        return 0
      fi
    fi
  done
  echo fail >"$result"
  return 1
}

probe_handshake_target(){
  local target=$1 ips ip4 ip6 conn result=""
  command -v openssl >/dev/null || { tell_warn "openssl 未安装, 无法验证"; return 1; }
  reload_net_cache
  ips=$(resolve_addresses "$target" 2>/dev/null || true)
  ip4=$(awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/{print;exit}' <<<"$ips")
  ip6=$(awk '/:/{print;exit}' <<<"$ips")
  local -a candidates=()
  if [ -z "$NET_IPV4" ] && [ "$IPV6_OK" = 1 ]; then
    [ -n "$ip6" ] && candidates+=("[$ip6]:443")
    [ -n "$ip4" ] && candidates+=("$ip4:443")
  else
    [ -n "$ip4" ] && candidates+=("$ip4:443")
    [ -n "$ip6" ] && candidates+=("[$ip6]:443")
  fi
  candidates+=("$target:443")
  for conn in "${candidates[@]}"; do
    result=$(echo | timeout 10 openssl s_client -connect "$conn" -servername "$target" -alpn h2 -tls1_3 2>/dev/null)
    grep -q "TLSv1.3" <<<"$result" && break
  done
  grep -q "TLSv1.3" <<<"$result" || { tell_warn "不支持 TLS 1.3 协议"; return 1; }
  grep -q "ALPN protocol: h2" <<<"$result" || { tell_warn "不支持 HTTP/2 协议"; return 1; }
  grep -qi "X25519" <<<"$result" || { tell_warn "未检测到 X25519 特性"; return 1; }
  tell_ok "验证通过"; return 0
}

ssh_ports(){
  local _ssh_conf
  {
    [ -n "$SSH_CONNECTION" ] && awk '{print $4}' <<<"$SSH_CONNECTION"
    ss -Hlntp 2>/dev/null | awk '/users:\(\("(sshd|sshd-session|dropbear)"/{print $4}' | sed 's/.*://'
    systemctl show -p Listen --value ssh.socket sshd.socket 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /:[0-9]+$/ || $i ~ /^[0-9]+$/){sub(/.*:/,"",$i); print $i}}'
    [ -f /etc/ssh/sshd_config ] && sed -n 's/^[[:space:]]*[Pp]ort[[:space:]=]\+\([0-9]\+\).*/\1/p' /etc/ssh/sshd_config
    if [ -d /etc/ssh/sshd_config.d ]; then
      for _ssh_conf in /etc/ssh/sshd_config.d/*.conf; do
        [ -f "$_ssh_conf" ] || continue
        sed -n 's/^[[:space:]]*[Pp]ort[[:space:]=]\+\([0-9]\+\).*/\1/p' "$_ssh_conf"
      done
    fi
    command -v sshd >/dev/null 2>&1 && sshd -T 2>/dev/null | awk '/^port /{print $2}'
  } | grep -E '^[1-9][0-9]*$' | sort -un || true
}

node_ports(){
  local file
  for file in "$NODE_DIR"/*.json; do
    [ -e "$file" ] || continue
    jq -r '.port // empty' "$file" 2>/dev/null || true
  done | grep -E '^[1-9][0-9]*$'
}

protected_ports(){
  { ssh_ports; node_ports; wg_config_listen_port; printf '%s\n' "$WG_DNS_PORT"; } | grep -E '^[1-9][0-9]*$' | sort -un
}

listening_ports(){ ss -Hln"$1" 2>/dev/null | awk '{print $4}' | sed 's/.*://' | grep -E '^[0-9]+$' | sort -u; }

singbox_listening_ports(){
  systemctl is-active --quiet sing-box 2>/dev/null || return 0
  ss -Hlnp"$1" 2>/dev/null | awk '/users:\(\("sing-box"/{print $4}' | sed 's/.*://' | grep -E '^[0-9]+$' | sort -u
}

hopping_node(){
  local file value
  for file in "$NODE_DIR"/*.json; do
    [ -e "$file" ] || continue
    value=$(jq -r '.hopping//""' "$file" 2>/dev/null) || return 2
    [ -n "$value" ] && { printf '%s' "$file"; return 0; }
  done
  return 1
}

sync_hopping_rules(){
  local file range port first last hop_rc script=''
  file=$(hopping_node); hop_rc=$?
  [ "$hop_rc" -eq 1 ] && { nft list table inet "$HOP_TABLE" >/dev/null 2>&1 && nft delete table inet "$HOP_TABLE" >/dev/null 2>&1 || true; return 0; }
  [ "$hop_rc" -eq 0 ] || return 1
  range=$(jq -r '.hopping // empty' "$file") || return 1
  port=$(jq -r '.port // empty' "$file") || return 1
  [[ "$range" =~ ^([1-9][0-9]*)-([1-9][0-9]*)$ ]] || return 1
  first=${BASH_REMATCH[1]}; last=${BASH_REMATCH[2]}
  is_pos_int "$port" && [ "$port" -le 65535 ] || return 1
  [ "$first" -le "$last" ] && [ "$last" -le 65535 ] || return 1
  script="add table inet $HOP_TABLE\nflush table inet $HOP_TABLE\nadd chain inet $HOP_TABLE prerouting { type nat hook prerouting priority dstnat; policy accept; }\nadd rule inet $HOP_TABLE prerouting iifname != { \"lo\", \"$TUN_IF\", \"$WG_SRV_IF\", \"$WG_CLI_IF\", \"$WARP_IF\" } udp dport $range redirect to :$port\n"
  nft -f <(printf '%b' "$script") >/dev/null 2>&1
}

clear_hopping_rules(){ nft delete table inet "$HOP_TABLE" 2>/dev/null || true; }

sync_resolved_dns_route(){
  command -v resolvectl >/dev/null 2>&1 || return 0
  systemctl is-active --quiet systemd-resolved 2>/dev/null || return 0
  local mode="true" iface if4 if6
  if4=${NET_IF_V4:-$(default_iface 4)}
  if6=${NET_IF_V6:-$(default_iface 6)}
  exit_tunnel_active && mode="false"
  for iface in $(printf '%s\n%s\n' "$if4" "$if6" | grep -v '^[[:space:]]*$' | sort -u); do
    resolvectl default-route "$iface" "$mode" 2>/dev/null || true
  done
}

detect_phys_stack(){
  PHYS_V6_KERNEL=1
  ! kernel_ipv6_enabled && PHYS_V6_KERNEL=0
  if [ "$PHYS_V6_KERNEL" = 0 ]; then
    PHYS_STACK="v4"; PHYS_STRATEGY="ipv4_only"
  elif [ -n "$NET_IPV4" ] && [ "$IPV6_OK" = 1 ]; then
    PHYS_STACK="both"; PHYS_STRATEGY="prefer_ipv4"
  elif [ -n "$NET_IPV4" ]; then
    PHYS_STACK="v4"; PHYS_STRATEGY="ipv4_only"
  elif [ "$IPV6_OK" = 1 ]; then
    PHYS_STACK="v6"; PHYS_STRATEGY="ipv6_only"
  else
    PHYS_STACK="both"; PHYS_STRATEGY="prefer_ipv4"
  fi
}

