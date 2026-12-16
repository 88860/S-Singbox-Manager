# ------------------------------------------------------------------------------
# Module : 40_singbox_compiler.sh
# Layer  : Config Compiler
# Purpose: Declarative sing-box JSON compiler (inbounds, exit, TUN, route, DNS)
# ------------------------------------------------------------------------------

config_build_inbounds(){
  local domain=$1 node_files tls_extra='{}' providers='[]' file
  local listen_addr; listen_addr=$(default_listen_addr)
  local inbounds='[]'
  node_files=()
  for file in "$NODE_DIR"/*.json; do
    [ -e "$file" ] || continue
    node_files+=("$file")
  done
  if [ ${#node_files[@]} -gt 0 ]; then
    if jq -se 'any(.[]; .tls_mode == "acme")' "${node_files[@]}" >/dev/null 2>&1; then
      [ -n "$domain" ] || return 1
      providers=$(jq -n --arg t "$CERT_TAG" --argjson a "$(acme_options "$domain")" '[$a+{type:"acme",tag:$t}]') || return 1
      tls_extra=$(jq -n --arg t "$CERT_TAG" '{certificate_provider:$t}') || return 1
    fi
    inbounds=$(jq -s --arg d "$domain" --arg listen "$listen_addr" --argjson x "$tls_extra" '
      [ .[] |
        (.inbound + {listen:$listen}) as $in |
        if .tls_mode=="acme" then
          $in * {tls: ({enabled:true,server_name:$d}
                      + (if .alpn then {alpn:.alpn} else {} end)
                      + $x)}
        else $in end ]' "${node_files[@]}") || return 1
  fi
  jq -n --argjson inbounds "$inbounds" --argjson providers "$providers" \
    '{inbounds:$inbounds,providers:$providers}'
}

config_build_exit(){
  local selected=$1 dns_direct_tag=$2 phys_stack=${3:-both} phys_strategy
  local outbounds='' peer_host='' final='direct' use_tun=0 exit_if=''
  case "$phys_stack" in
    v4) phys_strategy="ipv4_only" ;;
    v6) phys_strategy="ipv6_only" ;;
    *) phys_strategy="prefer_ipv4" ;;
  esac

  if [ "$selected" = "wireguard" ] && wg_cli_enabled; then
    outbounds=$(jq -cn --argjson mark "$WG_FWMARK_BYPASS_DEC" --arg iface "$WG_CLI_IF" --argjson tmark "$WG_FWMARK_TUN_DNS_DEC" '[{type:"direct",tag:"direct",routing_mark:$mark,udp_fragment:true},{type:"direct",tag:"wireguard",bind_interface:$iface,routing_mark:$tmark,udp_fragment:true}]') || return 1
    peer_host=$(wg_config_peer_host)
    final="wireguard"; use_tun=0; exit_if="$WG_CLI_IF"
  elif [ "$selected" = "warp" ]; then
    local warp_params=""
    warp_params=$(warp_resolve_params) || { tell_warn "WARP 配置不完整" >&2; return 1; }
    outbounds=$(jq -cn --argjson mark "$WG_FWMARK_BYPASS_DEC" --arg iface "$WARP_IF" --argjson tmark "$WG_FWMARK_TUN_DNS_DEC" '[{type:"direct",tag:"direct",routing_mark:$mark,udp_fragment:true},{type:"direct",tag:"warp",bind_interface:$iface,routing_mark:$tmark,udp_fragment:true}]') || return 1
    peer_host=$(jq -r '.endpoint_host' <<<"$warp_params")
    final="warp"; use_tun=0; exit_if="$WARP_IF"
  elif [ "$selected" != direct ] && [ "$selected" != wireguard ] && [ "$selected" != warp ]; then
    if [ -f "$PEER_DIR/$selected.json" ]; then
      outbounds=$(jq -cn --slurpfile peer "$PEER_DIR/$selected.json" \
        --arg resolver "$dns_direct_tag" --arg pstrat "$phys_strategy" \
        '[{type:"direct",tag:"direct",udp_fragment:true}, ($peer[0].outbound + {domain_resolver:{server:$resolver,strategy:$pstrat}})]') || return 1
      final=$selected; use_tun=1
      peer_host=$(client_peer_server "$PEER_DIR/$selected.json")
    else
      tell_warn "出口节点 $selected 文件不存在, 回退直连" >&2
    fi
  fi
  [ -n "$outbounds" ] || outbounds=$(jq -cn --argjson mark "$WG_FWMARK_BYPASS_DEC" '[{type:"direct",tag:"direct",routing_mark:$mark,udp_fragment:true}]') || return 1

  jq -n --argjson outbounds "$outbounds" \
    --arg host "$peer_host" --arg final "$final" --argjson tun "$use_tun" --arg eif "$exit_if" \
    '{outbounds:$outbounds,peer_host:$host,final:$final,use_tun:$tun,exit_if:$eif}'
}

config_build_tun_inbounds(){
  local inbounds=$1 endpoint_host=${2:-} route='["0.0.0.0/0","::/0"]' exclude='[]'
  local tun_addr='["172.19.0.1/30","fdfe:dcba:9876::1/126"]'
  local tun_family="both"
  if ! kernel_ipv6_enabled; then
    tun_family="v4"
    route='["0.0.0.0/0"]'
    tun_addr='["172.19.0.1/30"]'
  fi

  local ssh_peer="" local_ips="" wg_srv_cidrs=""
  [ -n "$SSH_CONNECTION" ] && ssh_peer=${SSH_CONNECTION%%[[:space:]]*}
  local_ips=$(ip -o addr show 2>/dev/null | awk -v t1="$TUN_IF" -v t2="$WG_SRV_IF" -v t3="$WG_CLI_IF" -v t4="$WARP_IF" '$2!=t1 && $2!=t2 && $2!=t3 && $2!=t4 {print $4}' | cut -d/ -f1 | grep -v '^127\.' | grep -v '^::1$' | grep -v '^fe80:' || true)
  if wg_srv_enabled; then
    wg_srv_cidrs=$(jq -r '.address[]? // empty' "$WG_SRV_CONF" 2>/dev/null || true)
  fi
  exclude=$(jq -cn --arg ep "$endpoint_host" --arg ssh "$ssh_peer" --arg lips "$local_ips" --arg wgs "$wg_srv_cidrs" --arg fam "$tun_family" '
    def to_cidr:
      if test("^[0-9]+(\\.[0-9]+){3}/[0-9]+$") then .
      elif test("^[0-9]+(\\.[0-9]+){3}$") then . + "/32"
      elif (contains(":") and contains("/")) then .
      elif contains(":") then . + "/128"
      else empty end;
    (["127.0.0.0/8", "::1/128"]
     + ([$ep, $ssh] + ($lips | split("\n")) + ($wgs | split("\n")) | map(select(length > 0) | to_cidr)))
    | unique
    | if $fam == "v4" then map(select(contains(":") | not)) else . end') || return 1

  jq -n --argjson list "$inbounds" --arg name "$TUN_IF" --argjson addr "$tun_addr" --argjson route "$route" --argjson exclude "$exclude" '
    [{type:"tun",tag:"tun-in",interface_name:$name,
      address:$addr,
      dns_mode:"hijack",
      auto_route:true,auto_redirect:true,
      strict_route:false,
      mtu:1500,
      route_address:$route,
      route_exclude_address:$exclude}
    ] + $list'
}

config_build_rules(){
  local peer_host=$1 mode=${2:-dual} use_tun=${3:-0} final=${4:-direct} has_dns_in=${5:-0}
  local ssh_rule_ports='[]' ssh_client_ips='[]'
  if [ "$use_tun" != 1 ]; then
    jq -n --arg mode "$mode" --arg final "$final" --argjson dns_in "$has_dns_in" '
      (if $dns_in == 1 then [{inbound:["dns-in-v4","dns-in-v6","dns-in-wg4","dns-in-wg6"],action:"hijack-dns"}] else [] end)
      + (if $final=="warp" and $mode=="ipv4" then [
           {ip_cidr:["::/0"],action:"route",outbound:"direct"},
           {ip_cidr:["0.0.0.0/0"],action:"route",outbound:"warp"},
           {action:"resolve"},
           {ip_cidr:["0.0.0.0/0"],action:"route",outbound:"warp"},
           {ip_cidr:["::/0"],action:"route",outbound:"direct"}
         ]
         elif $final=="warp" and $mode=="ipv6" then [
           {ip_cidr:["::/0"],action:"route",outbound:"warp"},
           {ip_cidr:["0.0.0.0/0"],action:"route",outbound:"direct"},
           {action:"resolve"},
           {ip_cidr:["::/0"],action:"route",outbound:"warp"},
           {ip_cidr:["0.0.0.0/0"],action:"route",outbound:"direct"}
         ]
         else [{action:"resolve"}] end)'
    return 0
  fi
  ssh_rule_ports=$(ssh_ports | jq -Rsc 'split("\n") | map(select(length > 0) | tonumber)')
  ssh_client_ips=$(if [ -n "$SSH_CONNECTION" ]; then printf '%s\n' "$SSH_CONNECTION" | awk '{print $1}'; fi | jq -Rsc 'split("\n") | map(select((test("^[0-9]+(\\.[0-9]+){3}$") or (test("^[0-9A-Fa-f:]+$") and contains(":"))))) | map(if contains(":") then .+"/128" else .+"/32" end)')
  jq -n --arg host "$peer_host" --argjson ssh_ports "$ssh_rule_ports" --argjson ssh_client_ips "$ssh_client_ips" --argjson dns_in "$has_dns_in" '
    (if $dns_in == 1 then [{inbound:["dns-in-v4","dns-in-v6","dns-in-wg4","dns-in-wg6"],action:"hijack-dns"}] else [] end)
    + [{inbound:["tun-in"],network:"icmp",action:"bypass",outbound:"direct"}]
    + (if ($ssh_ports|length)>0 then
         [{inbound:["tun-in"],network:"tcp",source_port:$ssh_ports,action:"bypass",outbound:"direct"}]
       else [] end)
    + [{inbound:["tun-in"],network:"tcp",source_port:[80,443],action:"bypass",outbound:"direct"}]
    + [{inbound:["tun-in"],process_name:["ssh","sshd","sshd-session","sshd-auth","dropbear"],action:"bypass",outbound:"direct"}]
    + (if ($ssh_client_ips|length)>0 then
         [{inbound:["tun-in"],ip_cidr:$ssh_client_ips,action:"bypass",outbound:"direct"}]
       else [] end)
    + (if $host=="" then []
       elif ($host | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$")) then [{inbound:["tun-in"],ip_cidr:[($host+"/32")],action:"bypass",outbound:"direct"}]
       elif ($host | (test("^[0-9a-fA-F:]+$") and contains(":"))) then [{inbound:["tun-in"],ip_cidr:[($host+"/128")],action:"bypass",outbound:"direct"}]
       else [] end)
    + [{inbound:["tun-in"],port:53,action:"hijack-dns"},
       {inbound:["tun-in"],action:"sniff"},
       {inbound:["tun-in"],protocol:"ssh",action:"route",outbound:"direct"},
       {inbound:["tun-in"],protocol:"dns",action:"hijack-dns"}]
    + (if $host!="" and (($host | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$")) | not) and ((($host | test("^[0-9a-fA-F:]+$")) and ($host | contains(":"))) | not) then
         [{inbound:["tun-in"],domain:[($host|ascii_downcase)],action:"resolve"},
          {inbound:["tun-in"],domain:[($host|ascii_downcase)],action:"route",outbound:"direct"}]
       else [] end)'
}

config_build_dns(){
  local dns_strategy=$1 final=$2 warp_mode=${3:-} phys_stack=${4:-both} peer_host=${5:-} v6_kernel=${6:-1} exit_if=${7:-} use_tun=${8:-0}
  jq -n --arg strategy "$dns_strategy" --arg detour "$final" --arg warp_mode "$warp_mode" \
        --arg phys "$phys_stack" --arg peer "$peer_host" --argjson v6 "$v6_kernel" \
        --arg eif "$exit_if" --argjson tun "$use_tun" --argjson mark "$WG_FWMARK_BYPASS_DEC" --argjson tmark "$WG_FWMARK_TUN_DNS_DEC" \
        --arg cf_host "$DNS_CF_HOST" --argjson cf_v4 "$DNS_CF_V4" --argjson cf_v6 "$DNS_CF_V6" \
        --arg gg_host "$DNS_GG_HOST" --argjson gg_v4 "$DNS_GG_V4" --argjson gg_v6 "$DNS_GG_V6" '
    def doh($tag; $srv; $sni; $extra):
      {type:"https",tag:$tag,server:$srv,server_port:443,path:"/dns-query",
       connect_timeout:"2s",tcp_keep_alive:"30s",tcp_keep_alive_interval:"10s",
       tls:{enabled:true,server_name:$sni}} + $extra;
    def wg_udp($tag; $srv; $eif):
      {type:"udp",tag:$tag,server:$srv,server_port:53,bind_interface:$eif,routing_mark:$tmark,connect_timeout:"2s"};
    def make_race_rules($t):
      [$t[]|{action:"evaluate",server:.server,tag:.tag}]
      + [$t[]|{match_response:.tag,response_rcode:"NOERROR",action:"respond",race:true}]
      + [$t[]|{match_response:.tag,response_rcode:"NXDOMAIN",action:"respond",race:true}]
      + [$t[]|{match_response:.tag,response_rcode:"SERVFAIL",action:"respond"}]
      + [$t[]|{match_response:.tag,response_rcode:"REFUSED",action:"respond"}];
    def to_targets($svrs; $pfx; $short):
      [$svrs[]|{server:.tag,tag:(.tag|sub($pfx;$short)|if .==$short then $short+"cf" else . end)}];

    (if $phys=="v4" then $cf_v4 elif $phys=="v6" then $cf_v6 else ($cf_v4 + $cf_v6) end) as $cf_ips |
    (if $phys=="v4" then $gg_v4 elif $phys=="v6" then $gg_v6 else ($gg_v4 + $gg_v6) end) as $gg_ips |
    (if $phys=="v4" then "ipv4_only" elif $phys=="v6" then "ipv6_only" else "prefer_ipv4" end) as $pstrat |
    {type:"hosts",tag:"dns-bootstrap",path:[],predefined:{($cf_host):$cf_ips,($gg_host):$gg_ips}} as $bootstrap |
    (if $tun == 1 then {} else {routing_mark:$mark} end) as $d_mark |
    ($d_mark + {domain_resolver:{server:"dns-bootstrap",strategy:$pstrat}}) as $d_extra |
    ([doh("dns-direct";$cf_host;$cf_host;$d_extra),
      doh("dns-direct-google";$gg_host;$gg_host;$d_extra)]
     + if $phys=="both" then
         [doh("dns-direct-cf6";$cf_v6[0];$cf_host;$d_mark),
          doh("dns-direct-gg6";$gg_v6[0];$gg_host;$d_mark)]
       else [] end) as $direct_servers |
    to_targets($direct_servers; "^dns-direct-?"; "d-") as $direct_targets |
    (if $detour!="direct" and $peer!="" and (($peer|test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$"))|not) and ((($peer|test("^[0-9a-fA-F:]+$")) and ($peer|contains(":")))|not)
     then ($peer|ascii_downcase) as $p |
       (make_race_rules($direct_targets|map(.tag="p-"+.tag))|map(.+{domain:[$p]})) + [{domain:[$p],action:"route",server:"dns-direct"}]
     else [] end) as $peer_rules |
    if $detour=="direct" then
      {timeout:"3s",optimistic:true,servers:([$bootstrap]+$direct_servers),rules:make_race_rules($direct_targets),final:"dns-direct",strategy:$strategy}
    else
      ({bind_interface:$eif,routing_mark:$tmark}) as $if_extra |
      (if $detour=="wireguard" and $v6==0 then
         [wg_udp("dns-remote";$cf_v4[0];$eif),
          wg_udp("dns-remote-google";$gg_v4[0];$eif)]
       elif $detour=="wireguard" then
         [wg_udp("dns-remote";$cf_v4[0];$eif),
          wg_udp("dns-remote-google";$gg_v4[0];$eif),
          wg_udp("dns-remote-cf6";$cf_v6[0];$eif),
          wg_udp("dns-remote-gg6";$gg_v6[0];$eif)]
       elif $detour=="warp" and $warp_mode=="ipv6" then
         [doh("dns-remote";$cf_v6[0];$cf_host;$if_extra),
          doh("dns-remote-google";$gg_v6[0];$gg_host;$if_extra)]
       elif ($detour=="warp" and $warp_mode=="ipv4") or ($detour=="warp" and $v6==0) then
         [doh("dns-remote";$cf_v4[0];$cf_host;$if_extra),
          doh("dns-remote-google";$gg_v4[0];$gg_host;$if_extra)]
       elif $detour=="warp" then
         [doh("dns-remote";$cf_v4[0];$cf_host;$if_extra),
          doh("dns-remote-google";$gg_v4[0];$gg_host;$if_extra),
          doh("dns-remote-cf6";$cf_v6[0];$cf_host;$if_extra),
          doh("dns-remote-gg6";$gg_v6[0];$gg_host;$if_extra)]
       else
         [doh("dns-remote";$cf_host;$cf_host;{detour:$detour}),
          doh("dns-remote-google";$gg_host;$gg_host;{detour:$detour})]
       end) as $remote_servers |
      {timeout:"3s",optimistic:true,servers:([$bootstrap]+$direct_servers+$remote_servers),
       rules:($peer_rules+make_race_rules(to_targets($remote_servers;"^dns-remote-?";"r-"))),
       final:"dns-remote",strategy:$strategy}
    end'
}

build_config(){
  local selected domain inbounds outbounds rules dns_block final use_tun peer_host exit_if
  local node_block exit_block dns_direct_tag dns_strategy auto_detect providers warp_mode
  local has_dns_in=0 wg_srv_ip4="" wg_srv_ip6=""
  reload_net_cache
  selected=$(state_get exit) || return 1
  domain=$(state_get domain) || return 1
  detect_phys_stack
  dns_direct_tag="dns-direct"

  node_block=$(config_build_inbounds "$domain") || return 1
  inbounds=$(jq -c '.inbounds' <<<"$node_block") || return 1
  providers=$(jq -c '.providers' <<<"$node_block") || return 1

  exit_block=$(config_build_exit "$selected" "$dns_direct_tag" "$PHYS_STACK") || return 1
  outbounds=$(jq -c '.outbounds' <<<"$exit_block") || return 1
  peer_host=$(jq -r '.peer_host' <<<"$exit_block") || return 1
  final=$(jq -r '.final' <<<"$exit_block") || return 1
  use_tun=$(jq -r '.use_tun' <<<"$exit_block") || return 1
  exit_if=$(jq -r '.exit_if' <<<"$exit_block") || return 1

  if [ "$final" = wireguard ] || [ "$final" = warp ] || wg_srv_enabled; then
    has_dns_in=1
    if wg_srv_enabled; then
      wg_srv_ip4=$(jq -r '.address[0] // empty' "$WG_SRV_CONF" 2>/dev/null | cut -d/ -f1)
      wg_srv_ip6=$(jq -r '.address[1] // empty' "$WG_SRV_CONF" 2>/dev/null | cut -d/ -f1)
    fi
    inbounds=$(jq -cn --argjson list "$inbounds" --argjson port "$WG_DNS_PORT" --argjson v6 "$PHYS_V6_KERNEL" --arg w4 "$wg_srv_ip4" --arg w6 "$wg_srv_ip6" '
      ([{type:"direct",tag:"dns-in-v4",listen:"127.0.0.1",listen_port:$port}]
       + (if $v6 == 1 then [{type:"direct",tag:"dns-in-v6",listen:"::1",listen_port:$port}] else [] end)
       + (if $w4 != "" then [{type:"direct",tag:"dns-in-wg4",listen:$w4,listen_port:$port}] else [] end)
       + (if $v6 == 1 and $w6 != "" then [{type:"direct",tag:"dns-in-wg6",listen:$w6,listen_port:$port}] else [] end))
      + $list') || return 1
  fi

  dns_strategy="prefer_ipv4"
  if [ "$PHYS_V6_KERNEL" = 0 ]; then
    dns_strategy="ipv4_only"
  elif [ "$final" = direct ]; then
    dns_strategy="$PHYS_STRATEGY"
  elif [ "$final" = warp ]; then
    warp_mode=$(warp_mode_get)
    case "$warp_mode" in
      ipv4) [ "$PHYS_STACK" = v4 ] && dns_strategy="ipv4_only" || dns_strategy="prefer_ipv4" ;;
      ipv6) [ "$PHYS_STACK" = v6 ] && dns_strategy="ipv6_only" || dns_strategy="prefer_ipv6" ;;
      dual) dns_strategy="prefer_ipv4" ;;
    esac
  fi

  if [ "$use_tun" = 1 ]; then
    inbounds=$(config_build_tun_inbounds "$inbounds" "$peer_host") || return 1
  fi

  rules=$(config_build_rules "$peer_host" "$( [ "$final" = warp ] && warp_mode_get || printf dual )" "$use_tun" "$final" "$has_dns_in") || return 1
  if [ "$use_tun" = 1 ]; then auto_detect="true"; else auto_detect="false"; fi
  dns_block=$(config_build_dns "$dns_strategy" "$final" "${warp_mode:-}" "$PHYS_STACK" "$peer_host" "$PHYS_V6_KERNEL" "$exit_if" "$use_tun") || return 1

  jq -n --argjson inbounds "$inbounds" --argjson outbounds "$outbounds" \
        --argjson rules "$rules" \
        --argjson dns "$dns_block" --argjson providers "$providers" \
        --arg final "$final" --arg pstrat "$PHYS_STRATEGY" --argjson auto_detect "$auto_detect" '
    {log:{level:"warn",timestamp:true},
     dns:$dns,
     inbounds:$inbounds,
     outbounds:$outbounds,
     route:{rules:$rules,final:$final,
            default_domain_resolver:{server:"dns-direct",strategy:$pstrat},
            auto_detect_interface:$auto_detect}}
    | if ($providers|length)>0 then .certificate_providers=$providers else . end'
}
