# ------------------------------------------------------------------------------
# Module : 80_wg_kernel.sh
# Layer  : WG Kernel
# Purpose: Kernel WireGuard interface management and Linux policy-routing / fwmark engine
# ------------------------------------------------------------------------------

wg_kernel_supported(){
  command -v wg >/dev/null 2>&1 || return 1
  if ! ip link add dev sbmwgtest type wireguard >/dev/null 2>&1; then
    modprobe wireguard >/dev/null 2>&1 || true
    ip link add dev sbmwgtest type wireguard >/dev/null 2>&1 || return 1
  fi
  ip link del dev sbmwgtest >/dev/null 2>&1 || true
  return 0
}

wg_kernel_clear_rules_family(){
  local fam=$1 pref
  for pref in 100 105 108 110 120 130 200; do
    while ip -"$fam" rule del pref "$pref" 2>/dev/null; do :; done
  done
  ip -"$fam" route flush table "$WG_TABLE_CLI" 2>/dev/null || true
  ip -"$fam" route flush table "$WG_TABLE_WARP" 2>/dev/null || true
}

wg_tc_clear_warp_ipv6(){
  local dev
  for dev in $(ip -o link show 2>/dev/null | awk -F': ' '{sub(/@.*/,"",$2); print $2}'); do
    [ "$dev" = "lo" ] && continue
    is_managed_virtual_iface "$dev" && continue
    tc filter del dev "$dev" egress pref 51821 2>/dev/null || true
    tc filter del dev "$dev" ingress pref 51821 2>/dev/null || true
  done
}

wg_kernel_clear_routing(){
  wg_kernel_clear_rules_family 4
  wg_kernel_clear_rules_family 6
  wg_tc_clear_warp_ipv6
  nft delete table inet "$WG_NFT_TABLE" 2>/dev/null || true
}

wg_kernel_iface_down(){
  local iface=$1
  ip link show "$iface" >/dev/null 2>&1 && ip link del dev "$iface" 2>/dev/null || true
}

wg_kernel_teardown_all(){
  wg_kernel_clear_routing
  wg_kernel_iface_down "$WG_SRV_IF"
  wg_kernel_iface_down "$WG_CLI_IF"
  wg_kernel_iface_down "$WARP_IF"
}

_wg_cli_probe_tunnel(){
  local peer4=$1 peer6=$2
  if [ -n "$peer4" ] && ping -4 -I "$WG_CLI_IF" -c 1 -W 1 "$peer4" >/dev/null 2>&1; then
    return 0
  fi
  if [ -n "$peer6" ] && ping -6 -I "$WG_CLI_IF" -c 1 -W 1 "$peer6" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

_wg_cli_wait_handshake(){
  local peer4=$1 peer6=$2 hs="" i
  _wg_cli_probe_tunnel "$peer4" "$peer6" || true
  for i in 1 2 3 4 5 6 7 8 9 10; do
    hs=$(wg show "$WG_CLI_IF" latest-handshakes 2>/dev/null | awk 'NR==1{print $2+0}')
    [ "${hs:-0}" -gt 0 ] && return 0
    sleep 0.2
  done
  return 1
}

wg_extract_ep_ip(){
  sed -E 's/^\[([^]]+)\]:[0-9]+$/\1/; t; s/:[0-9]+$//' <<<"$1"
}

wg_cli_failover_ep(){
  [ -f "$WG_CLI_CONF" ] && ip link show "$WG_CLI_IF" >/dev/null 2>&1 || return 0
  reload_net_cache; detect_phys_stack
  [ "$PHYS_STACK" = both ] || return 0
  local host port pkey peer4 peer6 cur_ep cur_ip ips ip4 ip6 alt_ip alt_fmt
  host=$(jq -r '.peer_host // empty' "$WG_CLI_CONF" 2>/dev/null)
  host=${host#\[}; host=${host%\]}
  if [ -z "$host" ] || [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ "$host" == *:* ]]; then return 0; fi
  peer4=$(jq -r '.peer_ip // empty' "$WG_CLI_CONF" 2>/dev/null)
  peer6=$(jq -r '.peer_ip6 // empty' "$WG_CLI_CONF" 2>/dev/null)
  _wg_cli_wait_handshake "$peer4" "$peer6" && return 0
  ips=$(resolve_addresses "$host" 2>/dev/null || true)
  ip4=$(grep -E '^[0-9]+(\.[0-9]+){3}$' <<<"$ips" | head -1)
  ip6=$(grep ':' <<<"$ips" | head -1)
  [ -n "$ip4" ] && [ -n "$ip6" ] || return 0
  cur_ep=$(wg show "$WG_CLI_IF" endpoints 2>/dev/null | awk 'NR==1{print $2}')
  cur_ip=$(wg_extract_ep_ip "$cur_ep")
  if [[ "$cur_ip" == *:* ]]; then alt_ip="$ip4"; else alt_ip="$ip6"; fi
  port=$(jq -r '.peer_port // 0' "$WG_CLI_CONF" 2>/dev/null)
  pkey=$(jq -r '.peer_public_key // empty' "$WG_CLI_CONF" 2>/dev/null)
  [ -n "$alt_ip" ] && [ -n "$pkey" ] && is_pos_int "$port" || return 0
  alt_fmt="$alt_ip"; [[ "$alt_fmt" == *:* ]] && alt_fmt="[${alt_fmt}]"
  wg set "$WG_CLI_IF" peer "$pkey" endpoint "${alt_fmt}:${port}" 2>/dev/null || return 0
  wg_kernel_sync_routing || true
  if ! _wg_cli_wait_handshake "$peer4" "$peer6" && [ -n "$cur_ep" ]; then
    wg set "$WG_CLI_IF" peer "$pkey" endpoint "$cur_ep" 2>/dev/null || true
    wg_kernel_sync_routing || true
  fi
}

wg_kernel_resolve_ep(){
  local host=$1 phys_stack=${2:-both} ips="" ip=""
  host=${host#\[}; host=${host%\]}
  if [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ "$host" =~ ^[0-9A-Fa-f:]+$ && "$host" == *:* ]]; then
    printf '%s' "$host"; return 0
  fi
  ips=$(resolve_addresses "$host" 2>/dev/null || true)
  if [ "$phys_stack" = v6 ]; then
    ip=$(grep ':' <<<"$ips" | head -1)
    [ -n "$ip" ] || ip=$(grep -E '^[0-9]+(\.[0-9]+){3}$' <<<"$ips" | head -1)
  else
    ip=$(grep -E '^[0-9]+(\.[0-9]+){3}$' <<<"$ips" | head -1)
    [ -n "$ip" ] || ip=$(grep ':' <<<"$ips" | head -1)
  fi
  [ -n "$ip" ] && printf '%s' "$ip" || printf '%s' "$host"
}

wg_kernel_apply_iface(){
  local iface=$1 mtu=$2 addr4=$3 addr6=$4 conf_text=$5 tmp_conf
  wg_kernel_supported || { tell_warn "当前系统内核不支持 WireGuard 模块" >&2; return 1; }
  tmp_conf=$(mktemp) || return 1
  register_cleanup "$tmp_conf"
  chmod 600 "$tmp_conf"
  printf '%s
' "$conf_text" >"$tmp_conf"
  if ! ip link show "$iface" >/dev/null 2>&1; then
    ip link add dev "$iface" type wireguard || { cleanup_release "$tmp_conf"; return 1; }
  fi
  local wg_err=""
  if ! wg_err=$(wg setconf "$iface" "$tmp_conf" 2>&1); then
    APPLY_LAST_ERR="wg setconf($iface): ${wg_err%%$'\n'*}"
    cleanup_release "$tmp_conf"
    wg_kernel_iface_down "$iface"
    return 1
  fi
  cleanup_release "$tmp_conf"
  ip -4 addr flush dev "$iface" 2>/dev/null || true
  ip -6 addr flush dev "$iface" scope global 2>/dev/null || true
  if [ -n "$addr4" ]; then
    ip -4 addr add "$addr4" dev "$iface" 2>/dev/null || { wg_kernel_iface_down "$iface"; return 1; }
  fi
  if [ -n "$addr6" ] && kernel_ipv6_enabled; then
    sysctl -w "net.ipv6.conf.${iface}.disable_ipv6=0" >/dev/null 2>&1 || true
    ip -6 addr add "$addr6" dev "$iface" 2>/dev/null || { wg_kernel_iface_down "$iface"; return 1; }
  fi
  sysctl -w "net.ipv4.conf.${iface}.rp_filter=2" >/dev/null 2>&1 || true
  ip link set dev "$iface" mtu "$mtu" up || { wg_kernel_iface_down "$iface"; return 1; }
  return 0
}

wg_kernel_sync_ifaces(){
  local selected priv port a4 a6 conf peers_ini peer_host ep_ip peer_port peer_key
  local warp_params w_priv w_peer w_a4 w_a6 w_ep w_port w_allowed ep_fmt
  reload_net_cache
  selected=$(state_get exit 2>/dev/null || printf 'direct')
  detect_phys_stack

  if wg_srv_enabled; then
    priv=$(jq -r '.private_key // empty' "$WG_SRV_CONF")
    port=$(jq -r '.listen_port // 0' "$WG_SRV_CONF")
    a4=$(jq -r '.address[0] // empty' "$WG_SRV_CONF")
    a6=$(jq -r '.address[1] // empty' "$WG_SRV_CONF")
    [ -n "$priv" ] && is_pos_int "$port" || return 1
    peers_ini=$(jq -r '(.clients // [])[] | select(.public_key != null and .public_key != "") |
      "[Peer]
PublicKey = " + .public_key + "
AllowedIPs = " +
      (([((.ipv4 // "") | split("/")[0] | select(length>0) | . + "/32"),
         ((.ipv6 // "") | split("/")[0] | select(length>0) | . + "/128")] | join(", ")))' "$WG_SRV_CONF" 2>/dev/null)
    conf="[Interface]
PrivateKey = ${priv}
ListenPort = ${port}
FwMark = ${WG_FWMARK_OUTER}
${peers_ini}"
    wg_kernel_apply_iface "$WG_SRV_IF" 1420 "$a4" "$a6" "$conf" || return 1
  else
    wg_kernel_iface_down "$WG_SRV_IF"
  fi

  if [ "$selected" = wireguard ] && wg_cli_enabled; then
    priv=$(jq -r '.private_key // empty' "$WG_CLI_CONF")
    a4=$(jq -r '.address[0] // empty' "$WG_CLI_CONF")
    a6=$(jq -r '.address[1] // empty' "$WG_CLI_CONF")
    peer_host=$(jq -r '.peer_host // empty' "$WG_CLI_CONF")
    peer_port=$(jq -r '.peer_port // 0' "$WG_CLI_CONF")
    peer_key=$(jq -r '.peer_public_key // empty' "$WG_CLI_CONF")
    [ -n "$priv" ] && [ -n "$peer_host" ] && is_pos_int "$peer_port" && [ -n "$peer_key" ] || return 1
    ep_ip=$(wg_kernel_resolve_ep "$peer_host" "$PHYS_STACK")
    ep_fmt="$ep_ip"; [[ "$ep_fmt" == *:* ]] && ep_fmt="[${ep_fmt}]"
    conf="[Interface]
PrivateKey = ${priv}
FwMark = ${WG_FWMARK_OUTER}

[Peer]
PublicKey = ${peer_key}
Endpoint = ${ep_fmt}:${peer_port}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25"
    wg_kernel_apply_iface "$WG_CLI_IF" 1420 "$a4" "$a6" "$conf" || return 1
  else
    wg_kernel_iface_down "$WG_CLI_IF"
  fi

  if [ "$selected" = warp ]; then
    warp_params=$(warp_resolve_params) || return 1
    w_priv=$(jq -r '.private_key' <<<"$warp_params")
    w_peer=$(jq -r '.peer_public_key' <<<"$warp_params")
    w_a4=$(jq -r '.addr4 // empty' <<<"$warp_params")
    w_a6=$(jq -r '.addr6 // empty' <<<"$warp_params")
    w_ep=$(jq -r '.endpoint_host' <<<"$warp_params")
    w_port=$(jq -r '.port' <<<"$warp_params")
    w_allowed=$(jq -r '.allowed_csv' <<<"$warp_params")
    ep_fmt="$w_ep"; [[ "$ep_fmt" == *:* ]] && ep_fmt="[${ep_fmt}]"
    conf="[Interface]
PrivateKey = ${w_priv}
FwMark = ${WG_FWMARK_OUTER}

[Peer]
PublicKey = ${w_peer}
Endpoint = ${ep_fmt}:${w_port}
AllowedIPs = ${w_allowed}
PersistentKeepalive = 25"
    wg_kernel_apply_iface "$WARP_IF" 1280 "$w_a4" "$w_a6" "$conf" || return 1
  else
    wg_kernel_iface_down "$WARP_IF"
  fi
  return 0
}

wg_kernel_install_family_rules(){
  local fam=$1 iface=$2 table=$3 ep_ip=${4:-} phys_ip="" cidr_len="32"
  [ "$fam" = 6 ] && cidr_len="128"
  ip -"$fam" route replace default dev "$iface" table "$table" || return 1
  ip -"$fam" rule add pref 100 lookup main suppress_prefixlength 0 || return 1
  while IFS= read -r phys_ip; do
    [ -n "$phys_ip" ] || continue
    ip -"$fam" rule add pref 105 from "${phys_ip}/${cidr_len}" lookup main || return 1
  done < <(ip -"$fam" -o addr show scope global 2>/dev/null | awk -v t1="$TUN_IF" -v t2="$WG_SRV_IF" -v t3="$WG_CLI_IF" -v t4="$WARP_IF" '$2!="lo" && $2!=t1 && $2!=t2 && $2!=t3 && $2!=t4 && !/tentative|dadfailed/ {split($4,a,"/"); print a[1]}' | sort -u)
  if [ -n "$ep_ip" ]; then
    if { [ "$fam" = 4 ] && [[ "$ep_ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; } || { [ "$fam" = 6 ] && [[ "$ep_ip" == *:* ]]; }; then
      ip -"$fam" rule add pref 108 to "${ep_ip}/${cidr_len}" lookup main || return 1
    fi
  fi
  ip -"$fam" rule add pref 110 fwmark "$WG_FWMARK_BYPASS" lookup main || return 1
  ip -"$fam" rule add pref 120 fwmark "$WG_FWMARK_OUTER" lookup main || return 1
  ip -"$fam" rule add pref 130 oif "$iface" lookup "$table" || return 1
  ip -"$fam" rule add pref 200 lookup "$table" || return 1
  return 0
}

wg_kernel_sync_routing(){
  local selected has_srv=0 exit_if="" exit_table="" need_v4=0 need_v6=0 w_mode="" if6="" nft_script="" nft_err=""
  local wg_peer4="" wg_peer6="" icmp_v4_cond="" icmp_v6_cond=""
  reload_net_cache
  exec 9>"$WG_ROUTE_LOCK" || return 1
  flock -w 15 9 || { exec 9>&-; return 1; }
  selected=$(state_get exit 2>/dev/null || printf 'direct')
  wg_kernel_clear_routing

  if ip link show "$WG_SRV_IF" >/dev/null 2>&1; then
    has_srv=1
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    if kernel_ipv6_enabled; then
      if6=${NET_IF_V6:-$(default_iface 6)}
      [ -n "$if6" ] && sysctl -w "net.ipv6.conf.${if6}.accept_ra=2" >/dev/null 2>&1 || true
      sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
    fi
  fi

  if [ "$selected" = wireguard ] && ip link show "$WG_CLI_IF" >/dev/null 2>&1; then
    exit_if="$WG_CLI_IF"; exit_table="$WG_TABLE_CLI"
    need_v4=1
    kernel_ipv6_enabled && need_v6=1
    if [ -f "$WG_CLI_CONF" ]; then
      wg_peer4=$(jq -r '.peer_ip // empty' "$WG_CLI_CONF" 2>/dev/null)
      wg_peer6=$(jq -r '.peer_ip6 // empty' "$WG_CLI_CONF" 2>/dev/null)
    fi
  elif [ "$selected" = warp ] && ip link show "$WARP_IF" >/dev/null 2>&1; then
    exit_if="$WARP_IF"; exit_table="$WG_TABLE_WARP"
    w_mode=$(warp_mode_get)
    case "$w_mode" in
      ipv4) need_v4=1 ;;
      ipv6) kernel_ipv6_enabled && need_v6=1 ;;
      dual) need_v4=1; kernel_ipv6_enabled && need_v6=1 ;;
    esac
  fi

  if [ "$has_srv" = 0 ] && [ -z "$exit_if" ]; then
    flock -u 9; exec 9>&-; return 0
  fi

  local if4="" exit_ep_raw="" exit_ep_ip="" exit_ep_port="" warp_res_hex=""
  if4=${NET_IF_V4:-$(default_iface 4)}
  sysctl -w net.ipv4.conf.all.src_valid_mark=1 net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.default.rp_filter=2 >/dev/null 2>&1 || true
  [ -n "$if4" ] && sysctl -w "net.ipv4.conf.${if4}.rp_filter=2" >/dev/null 2>&1 || true
  if [ -n "$exit_if" ]; then
    exit_ep_raw=$(wg show "$exit_if" endpoints 2>/dev/null | awk 'NR==1{print $2}')
    exit_ep_ip=$(wg_extract_ep_ip "$exit_ep_raw")
    exit_ep_port=$(sed -E 's/.*:([0-9]+)$/\1/' <<<"$exit_ep_raw")
  fi
  [ "$need_v4" = 1 ] && { wg_kernel_install_family_rules 4 "$exit_if" "$exit_table" "$exit_ep_ip" || { APPLY_LAST_ERR="ip -4 rule/route 安装失败"; flock -u 9; exec 9>&-; return 1; }; }
  [ "$need_v6" = 1 ] && { wg_kernel_install_family_rules 6 "$exit_if" "$exit_table" "$exit_ep_ip" || { APPLY_LAST_ERR="ip -6 rule/route 安装失败"; flock -u 9; exec 9>&-; return 1; }; }

  [ -n "$wg_peer4" ] && icmp_v4_cond="ip daddr != ${wg_peer4} "
  [ -n "$wg_peer6" ] && icmp_v6_cond="ip6 daddr != ${wg_peer6} "

  nft_script="add table inet ${WG_NFT_TABLE}
flush table inet ${WG_NFT_TABLE}
add chain inet ${WG_NFT_TABLE} input_guard { type filter hook input priority filter; policy accept; }
add rule inet ${WG_NFT_TABLE} input_guard iifname != { \"lo\", \"${WG_SRV_IF}\" } meta l4proto { tcp, udp } th dport ${WG_DNS_PORT} drop
add chain inet ${WG_NFT_TABLE} prerouting_mangle { type filter hook prerouting priority mangle; policy accept; }
add rule inet ${WG_NFT_TABLE} prerouting_mangle iifname != { \"lo\", \"${TUN_IF}\", \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } ct direction original ct mark != ${WG_FWMARK_BYPASS} ct mark set ${WG_FWMARK_BYPASS}
add chain inet ${WG_NFT_TABLE} output_mangle { type route hook output priority mangle; policy accept; }
add rule inet ${WG_NFT_TABLE} output_mangle ct mark ${WG_FWMARK_BYPASS} meta mark set ct mark
add chain inet ${WG_NFT_TABLE} forward_guard { type filter hook forward priority filter; policy accept; }
add chain inet ${WG_NFT_TABLE} forward_mss { type filter hook forward priority mangle; policy accept; }
add rule inet ${WG_NFT_TABLE} forward_mss oifname { \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } tcp flags syn / syn,rst tcp option maxseg size set rt mtu
add rule inet ${WG_NFT_TABLE} forward_mss iifname { \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } tcp flags syn / syn,rst tcp option maxseg size set rt mtu
add chain inet ${WG_NFT_TABLE} postrouting_mss { type filter hook postrouting priority mangle; policy accept; }
add rule inet ${WG_NFT_TABLE} postrouting_mss oifname { \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } tcp flags syn / syn,rst tcp option maxseg size set rt mtu
add chain inet ${WG_NFT_TABLE} postrouting_nat { type nat hook postrouting priority srcnat; policy accept; }
"
  if [ -n "$exit_if" ]; then
    nft_script+="add rule inet ${WG_NFT_TABLE} output_mangle ${icmp_v4_cond}meta l4proto icmp meta mark set ${WG_FWMARK_BYPASS}
add rule inet ${WG_NFT_TABLE} output_mangle ${icmp_v6_cond}meta l4proto icmpv6 meta mark set ${WG_FWMARK_BYPASS}
"
  fi
  if [ "$has_srv" = 1 ]; then
    if [ "$selected" = warp ]; then
      case "$(warp_mode_get)" in
        ipv4) nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard meta nfproto ipv4 iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${WARP_IF}\" } drop
" ;;
        ipv6) nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard meta nfproto ipv6 iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${WARP_IF}\" } drop
" ;;
        dual) nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${WARP_IF}\" } drop
" ;;
      esac
    elif [ "$selected" = wireguard ]; then
      nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${WG_CLI_IF}\" } drop
"
    elif [ "$selected" != direct ]; then
      nft_script+="add rule inet ${WG_NFT_TABLE} forward_guard iifname \"${WG_SRV_IF}\" oifname != { \"${WG_SRV_IF}\", \"${TUN_IF}\" } drop
"
    fi
    nft_script+="add chain inet ${WG_NFT_TABLE} prerouting_dns { type nat hook prerouting priority dstnat; policy accept; }
add rule inet ${WG_NFT_TABLE} prerouting_dns iifname \"${WG_SRV_IF}\" meta l4proto { tcp, udp } th dport 53 redirect to :${WG_DNS_PORT}
add rule inet ${WG_NFT_TABLE} postrouting_nat iifname \"${WG_SRV_IF}\" oifname != \"${WG_SRV_IF}\" masquerade
"
  fi
  if [ -n "$exit_if" ]; then
    nft_script+="add chain inet ${WG_NFT_TABLE} output_dns { type nat hook output priority -100; policy accept; }
add rule inet ${WG_NFT_TABLE} output_dns meta mark & ${WG_FWMARK_BYPASS} == ${WG_FWMARK_BYPASS} return
add rule inet ${WG_NFT_TABLE} output_dns meta mark ${WG_FWMARK_OUTER} return
add rule inet ${WG_NFT_TABLE} output_dns meta mark ${WG_FWMARK_TUN_DNS} return
add rule inet ${WG_NFT_TABLE} output_dns meta l4proto { tcp, udp } th dport 53 redirect to :${WG_DNS_PORT}
add rule inet ${WG_NFT_TABLE} postrouting_nat oifname \"${exit_if}\" masquerade
add rule inet ${WG_NFT_TABLE} postrouting_nat meta mark ${WG_FWMARK_BYPASS} oifname != { \"lo\", \"${TUN_IF}\", \"${WG_SRV_IF}\", \"${WG_CLI_IF}\", \"${WARP_IF}\" } masquerade
"
    if [ "$exit_if" = "$WARP_IF" ] && [ -n "$exit_ep_ip" ] && is_pos_int "$exit_ep_port"; then
      warp_res_hex=$(warp_reserved_hex)
      if [ -n "$warp_res_hex" ]; then
        if [[ "$exit_ep_ip" != *:* ]]; then
          nft_script+="add chain inet ${WG_NFT_TABLE} warp_egress { type filter hook output priority 0; policy accept; }
add rule inet ${WG_NFT_TABLE} warp_egress meta mark ${WG_FWMARK_OUTER} ip daddr ${exit_ep_ip} udp dport ${exit_ep_port} @th,72,24 set 0x${warp_res_hex} udp checksum set 0
add chain inet ${WG_NFT_TABLE} warp_ingress { type filter hook input priority -100; policy accept; }
add rule inet ${WG_NFT_TABLE} warp_ingress ip saddr ${exit_ep_ip} udp sport ${exit_ep_port} @th,72,24 set 0 udp checksum set 0
"
        else
          local ep_dev="" r_hi=${warp_res_hex:0:2} r_lo=${warp_res_hex:2:4} tc_err=""
          ep_dev=$(ip -6 route get "$exit_ep_ip" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
          [ -n "$ep_dev" ] && ! is_managed_virtual_iface "$ep_dev" && [ "$ep_dev" != "lo" ] || ep_dev=${NET_IF_V6:-$(default_iface 6)}
          if [ -z "$ep_dev" ]; then
            APPLY_LAST_ERR="未找到 IPv6 WARP 出口物理网卡"
            flock -u 9; exec 9>&-; return 1
          fi
          tc qdisc show dev "$ep_dev" clsact 2>/dev/null | grep -q clsact || tc_err=$(tc qdisc add dev "$ep_dev" clsact 2>&1) || {
            APPLY_LAST_ERR="tc clsact($ep_dev): ${tc_err%%$'\n'*}"
            flock -u 9; exec 9>&-; return 1
          }
          if ! tc_err=$(tc filter add dev "$ep_dev" egress pref 51821 protocol ipv6 flower ip_proto udp dst_ip "$exit_ep_ip" dst_port "$exit_ep_port" \
              action pedit ex munge offset 49 u8 set "0x${r_hi}" munge offset 50 u16 set "0x${r_lo}" pipe action csum udp 2>&1); then
            APPLY_LAST_ERR="tc egress($ep_dev): ${tc_err%%$'\n'*}"
            flock -u 9; exec 9>&-; return 1
          fi
          if ! tc_err=$(tc filter add dev "$ep_dev" ingress pref 51821 protocol ipv6 flower ip_proto udp src_ip "$exit_ep_ip" src_port "$exit_ep_port" \
              action pedit ex munge offset 49 u8 set 0 munge offset 50 u16 set 0 pipe action csum udp 2>&1); then
            wg_tc_clear_warp_ipv6
            APPLY_LAST_ERR="tc ingress($ep_dev): ${tc_err%%$'\n'*}"
            flock -u 9; exec 9>&-; return 1
          fi
        fi
      fi
    fi
  fi
  if ! nft_err=$(nft -f - <<<"$nft_script" 2>&1); then
    wg_tc_clear_warp_ipv6
    APPLY_LAST_ERR="nft: ${nft_err%%$'\n'*}"
    flock -u 9; exec 9>&-; return 1
  fi
  flock -u 9; exec 9>&-
  return 0
}
