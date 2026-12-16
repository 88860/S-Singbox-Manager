# ------------------------------------------------------------------------------
# Module : 91_diag_purity.sh
# Layer  : Diagnostics
# Purpose: IP purity and risk inspection engine and interactive menu
# ------------------------------------------------------------------------------

purity_score_color(){
  local s=$1
  if ! [[ "$s" =~ ^[0-9]+$ ]]; then printf '%s' "$SKY"
  elif [ "$s" -le 35 ]; then printf '%s' "$GREEN"
  elif [ "$s" -le 65 ]; then printf '%s' "$YELLOW"
  elif [ "$s" -le 85 ]; then printf '%s' "$BROWN"
  else printf '%s' "$RED"; fi
}

purity_score_grade(){
  local s=$1
  if ! [[ "$s" =~ ^[0-9]+$ ]]; then printf '未知'
  elif [ "$s" -le 15 ]; then printf '极佳'
  elif [ "$s" -le 35 ]; then printf '良好'
  elif [ "$s" -le 65 ]; then printf '一般'
  elif [ "$s" -le 85 ]; then printf '较高风险'
  else printf '高风险'; fi
}

purity_risk_cn(){
  case "${1,,}" in
    low) printf '低风险' ;;
    medium) printf '中风险' ;;
    high) printf '高风险' ;;
    "very high") printf '极高风险' ;;
    *) printf '%s' "${1:-未知}" ;;
  esac
}

purity_type_cn(){
  case "${1,,}" in
    residential) printf '住宅宽带' ;;
    business) printf '商业宽带' ;;
    hosting) printf '数据中心' ;;
    vpn) printf 'VPN 节点' ;;
    tor) printf 'Tor 节点' ;;
    wireless|mobile) printf '移动网络' ;;
    compromised*) printf '被入侵主机' ;;
    socks*|http*|open*|proxy) printf '代理节点' ;;
    *) printf '%s' "${1:-未知}" ;;
  esac
}

purity_probe_stack(){
  local label=$1 ip=$2 work_dir=$3 has_v4=${4:-1}
  local f_pc="${work_dir}/pc.json" f_sc="${work_dir}/sc.html" f_iq="${work_dir}/iq.json"
  local p1="" p2="" p3="" sc_rc=0 sc_code="000" iq_rc=0 iq_code="000"
  curl --noproxy '*' -fsS --connect-timeout 4 --max-time 7 -A "$UNLOCK_UA" \
    "https://proxycheck.io/v2/${ip}?vpn=1&asn=1&risk=1" -o "$f_pc" 2>/dev/null & p1=$!
  (
    local rc=0 code="000"
    code=$(curl --noproxy '*' -sS -L --connect-timeout 4 --max-time 7 -A "$UNLOCK_UA" \
      -o "$f_sc" -w '%{http_code}' "https://scamalytics.com/ip/${ip}" 2>/dev/null) || rc=$?
    printf '%s\n' "$rc" > "${f_sc}.rc"
    printf '%s\n' "$code" > "${f_sc}.code"
  ) & p2=$!
  (
    local rc=0 code="000"
    code=$(curl --noproxy '*' -sS --connect-timeout 4 --max-time 7 -A "$UNLOCK_UA" \
      -o "$f_iq" -w '%{http_code}' "https://api.ipquery.io/${ip}" 2>/dev/null) || rc=$?
    printf '%s\n' "$rc" > "${f_iq}.rc"
    printf '%s\n' "$code" > "${f_iq}.code"
  ) & p3=$!
  wait "$p1" "$p2" "$p3" 2>/dev/null || true
  [ -s "${f_sc}.rc" ] && sc_rc=$(cat "${f_sc}.rc" 2>/dev/null)
  [ -s "${f_sc}.code" ] && sc_code=$(cat "${f_sc}.code" 2>/dev/null)
  [ -s "${f_iq}.rc" ] && iq_rc=$(cat "${f_iq}.rc" 2>/dev/null)
  [ -s "${f_iq}.code" ] && iq_code=$(cat "${f_iq}.code" 2>/dev/null)

  local pc_ok=0 pc_score="" pc_proxy="" pc_type="" pc_asn="" pc_org="" pc_cc="" pc_city=""
  if [ -s "$f_pc" ] && [ "$(jq -r '.status // empty' "$f_pc" 2>/dev/null)" = "ok" ]; then
    { IFS= read -r pc_score; IFS= read -r pc_proxy; IFS= read -r pc_type; IFS= read -r pc_asn; IFS= read -r pc_org; IFS= read -r pc_cc; IFS= read -r pc_city; } < <(
      jq -r --arg ip "$ip" '.[$ip] // {} | (.risk // "" | tostring), (.proxy // ""), (.type // ""), (.asn // ""), (.provider // .organisation // ""), (.isocode // ""), (.city // "")' "$f_pc" 2>/dev/null
    )
    [[ "$pc_score" =~ ^[0-9]+$ ]] && pc_ok=1
  fi

  local sc_ok=0 sc_score="" sc_risk=""
  if [ -s "$f_sc" ]; then
    sc_score=$(grep -oE '"score"[[:space:]]*:[[:space:]]*"[0-9]+"' "$f_sc" 2>/dev/null | head -1 | sed -E 's/.*"([0-9]+)"$/\1/')
    sc_risk=$(grep -oE '"risk"[[:space:]]*:[[:space:]]*"[^"]+"' "$f_sc" 2>/dev/null | head -1 | sed -E 's/.*"([^"]+)"$/\1/')
    [[ "$sc_score" =~ ^[0-9]+$ ]] && sc_ok=1
  fi

  local iq_ok=0 iq_score="" iq_dc="" iq_mob="" iq_vpn="" iq_prx="" iq_tor="" iq_asn="" iq_org="" iq_cc="" iq_city=""
  if [ -s "$f_iq" ] && jq -e '.risk' "$f_iq" >/dev/null 2>&1; then
    { IFS= read -r iq_score; IFS= read -r iq_dc; IFS= read -r iq_mob; IFS= read -r iq_vpn; IFS= read -r iq_prx; IFS= read -r iq_tor; IFS= read -r iq_asn; IFS= read -r iq_org; IFS= read -r iq_cc; IFS= read -r iq_city; } < <(
      jq -r '(.risk.risk_score // "" | tostring), (.risk.is_datacenter // false | tostring), (.risk.is_mobile // false | tostring), (.risk.is_vpn // false | tostring), (.risk.is_proxy // false | tostring), (.risk.is_tor // false | tostring), (.isp.asn // ""), (.isp.org // .isp.isp // ""), (.location.country_code // ""), (.location.city // "")' "$f_iq" 2>/dev/null
    )
    [[ "$iq_score" =~ ^[0-9]+$ ]] && iq_ok=1
  fi

  local asn="${iq_asn:-$pc_asn}" org="${iq_org:-$pc_org}" cc="${iq_cc:-$pc_cc}" city="${iq_city:-$pc_city}"
  local loc_str="$cc"; [ -n "$city" ] && loc_str="${loc_str:+${loc_str} · }${city}"
  local asn_str="${asn}${org:+ ${org}}"

  local ip_kind="未知"
  if [ "$iq_tor" = "true" ]; then ip_kind="Tor 节点"
  elif [ "$iq_vpn" = "true" ] || [ "${pc_type,,}" = "vpn" ]; then ip_kind="VPN 节点"
  elif [ "$iq_prx" = "true" ] || [ "$pc_proxy" = "yes" ]; then ip_kind="代理节点"
  elif [ "$iq_mob" = "true" ]; then ip_kind="移动网络"
  elif [ "$iq_dc" = "true" ] || [ "${pc_type,,}" = "hosting" ]; then ip_kind="数据中心"
  elif [ "${pc_type,,}" = "business" ]; then ip_kind="商业宽带"
  elif [ "${pc_type,,}" = "residential" ] || [ "$iq_ok" = "1" ]; then ip_kind="原生住宅"
  elif [ -n "$pc_type" ]; then ip_kind=$(purity_type_cn "$pc_type"); fi

  local max_score=-1 score_sum=0 score_cnt=0 s
  for s in "$pc_score" "$sc_score" "$iq_score"; do
    if [[ "$s" =~ ^[0-9]+$ ]]; then
      score_sum=$((score_sum + s))
      score_cnt=$((score_cnt + 1))
      [ "$s" -gt "$max_score" ] && max_score=$s
    fi
  done

  printf '\n%b[ %s 纯净度 ]%b\n' "$PURPLE" "$label" "$PLAIN"
  printf '  %b地址:%b %b%s%b\n' "$SKY" "$PLAIN" "$CYAN" "$ip" "$PLAIN"
  [ -n "$loc_str" ] && printf '  %b地区:%b %b%s%b\n' "$SKY" "$PLAIN" "$WHITE" "$loc_str" "$PLAIN"
  [ -n "$asn_str" ] && printf '  %b组织:%b %b%s%b\n' "$SKY" "$PLAIN" "$CYAN" "$asn_str" "$PLAIN"
  local kind_col="$GREEN"
  case "$ip_kind" in
    数据中心|商业宽带) kind_col="$YELLOW" ;;
    VPN*|代理*|Tor*) kind_col="$RED" ;;
    未知) kind_col="$SKY" ;;
  esac
  printf '  %b类型:%b %b%s%b\n' "$SKY" "$PLAIN" "$kind_col" "$ip_kind" "$PLAIN"
  if [ "$score_cnt" -gt 0 ]; then
    local avg_score=$((score_sum / score_cnt))
    local grade_col grade_txt
    grade_col=$(purity_score_color "$max_score")
    grade_txt=$(purity_score_grade "$max_score")
    printf '  %b评级:%b %b%s%b %b(均分%d/峰值%d)%b\n' \
      "$SKY" "$PLAIN" "$grade_col" "$grade_txt" "$PLAIN" "$SKY" "$avg_score" "$max_score" "$PLAIN"
  else
    printf '  %b评级:%b %b获取失败%b\n' "$SKY" "$PLAIN" "$RED" "$PLAIN"
  fi

  printf '  %bProxyCheck.io%b\n' "$WHITE" "$PLAIN"
  if [ "$pc_ok" = "1" ]; then
    local pc_col pc_prx_txt pc_type_txt pc_prx_col="$GREEN"
    pc_col=$(purity_score_color "$pc_score")
    pc_prx_txt="否"
    if [ "$pc_proxy" = "yes" ]; then pc_prx_txt="是"; pc_prx_col="$RED"; fi
    pc_type_txt=$(purity_type_cn "$pc_type")
    printf '    %b%s/100%b %b· %s · 代理:%b%s%b\n' "$pc_col" "$pc_score" "$PLAIN" "$SKY" "$pc_type_txt" "$pc_prx_col" "$pc_prx_txt" "$PLAIN"
  else
    printf '    %b获取失败%b\n' "$RED" "$PLAIN"
  fi

  printf '  %bScamalytics%b\n' "$WHITE" "$PLAIN"
  if [ "$sc_ok" = "1" ]; then
    local sc_col sc_risk_txt
    sc_col=$(purity_score_color "$sc_score")
    sc_risk_txt=$(purity_risk_cn "$sc_risk")
    printf '    %b%s/100%b %b· %s%b\n' "$sc_col" "$sc_score" "$PLAIN" "$SKY" "$sc_risk_txt" "$PLAIN"
  elif [ "$has_v4" = 0 ] && { [ "$sc_rc" = 6 ] || [ "$sc_rc" = 7 ] || [ "$sc_code" = 000 ]; }; then
    printf '    %b不可达(需IPv4链路)%b\n' "$YELLOW" "$PLAIN"
  elif [ "$sc_code" = "403" ] || [ "$sc_code" = "429" ] || grep -qiE 'Just a moment|cf-chl-|Attention Required!' "$f_sc" 2>/dev/null; then
    printf '    %b风控拦截%b\n' "$YELLOW" "$PLAIN"
  else
    printf '    %b获取失败%b\n' "$RED" "$PLAIN"
  fi

  printf '  %bipquery.io%b\n' "$WHITE" "$PLAIN"
  if [ "$iq_ok" = "1" ]; then
    local iq_col iq_tags=""
    iq_col=$(purity_score_color "$iq_score")
    [ "$iq_dc" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}机房"
    [ "$iq_mob" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}移动"
    [ "$iq_vpn" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}VPN"
    [ "$iq_prx" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}代理"
    [ "$iq_tor" = "true" ] && iq_tags="${iq_tags:+${iq_tags}/}Tor"
    [ -n "$iq_tags" ] || iq_tags="原生住宅"
    printf '    %b%s/100%b %b· %s%b\n' "$iq_col" "$iq_score" "$PLAIN" "$SKY" "$iq_tags" "$PLAIN"
  elif [ "$has_v4" = 0 ] && { [ "$iq_rc" = 6 ] || [ "$iq_rc" = 7 ] || [ "$iq_code" = 000 ]; }; then
    printf '    %b不可达(需IPv4链路)%b\n' "$YELLOW" "$PLAIN"
  elif [ "$iq_code" = "403" ] || [ "$iq_code" = "429" ]; then
    printf '    %b风控拦截%b\n' "$YELLOW" "$PLAIN"
  else
    printf '    %b获取失败%b\n' "$RED" "$PLAIN"
  fi
}

purity_run_and_render(){
  local ip4=$1 ip6=$2 has_v4=0
  [ -n "$ip4" ] && has_v4=1
  (
    local work_dir="" p4="" p6=""
    trap 'kill_tree "$p4"; kill_tree "$p6"; [ -n "$work_dir" ] && rm -rf -- "$work_dir"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    work_dir=$(mktemp -d) || exit 1
    if [ -n "$ip4" ]; then
      mkdir -p "$work_dir/v4"
      ( purity_probe_stack "IPv4" "$ip4" "$work_dir/v4" "$has_v4" > "$work_dir/v4.out" 2>/dev/null ) & p4=$!
    fi
    if [ -n "$ip6" ]; then
      mkdir -p "$work_dir/v6"
      ( purity_probe_stack "IPv6" "$ip6" "$work_dir/v6" "$has_v4" > "$work_dir/v6.out" 2>/dev/null ) & p6=$!
    fi
    [ -n "$p4" ] && wait "$p4" 2>/dev/null || true
    [ -n "$p6" ] && wait "$p6" 2>/dev/null || true
    [ -s "$work_dir/v4.out" ] && cat "$work_dir/v4.out"
    [ -s "$work_dir/v6.out" ] && cat "$work_dir/v6.out"
  )
}

menu_purity(){
  local refresh=1 choice exit_text="" stacks="" ip4="" ip6="" report=""
  while :; do
    if [ "$refresh" = "1" ]; then
      exit_text=$(unlock_exit_summary)
      ui_title "IP 纯净度检测"
      tell "出口类型: ${YELLOW}${exit_text}${PLAIN}"
      tell ""
      tell "${DIM}正在检测当前出口 IP 纯净度...${PLAIN}"
      stacks=$(unlock_probe_stacks)
      IFS='|' read -r ip4 ip6 <<<"$stacks"
      if [ -n "$ip4" ] || [ -n "$ip6" ]; then
        report=$(purity_run_and_render "$ip4" "$ip6")
      else
        report=""
      fi
      refresh=0
    fi
    ui_title "IP 纯净度检测"
    unlock_render_header "$exit_text" "$ip4" "$ip6" 0
    if [ -n "$ip4" ] || [ -n "$ip6" ]; then
      printf '%s\n' "$report"
    else
      tell ""
      tell_warn "当前出口 IPv4 / IPv6 均不可达, 无法进行纯净度检测"
    fi
    tell ""
    menu_item 1 "重新检测"
    menu_item 0 "返回"
    choice=$(prompt "请选择")
    case "$choice" in
      1) refresh=1 ;;
      0) break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}
