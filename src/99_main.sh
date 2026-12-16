# ------------------------------------------------------------------------------
# Module : 99_main.sh
# Layer  : Entrypoint
# Purpose: Manual core/script update, uninstall, status dashboard, bootstrap, and CLI flag dispatch
# ------------------------------------------------------------------------------

script_git_blob_sha(){
  local file=$1 size=""
  [ -r "$file" ] || return 1
  size=$(wc -c <"$file" | tr -d '[:space:]')
  printf 'blob %s\0' "$size" | cat - "$file" | sha1sum | awk '{print $1}'
}

gh_curl_fetch(){
  local url=$1 out=$2 max_t=${3:-30} retries=${4:-3}; shift 4
  if [ -n "$NET_IPV4" ]; then
    : >"$out"
    if curl -4 -fsSL --retry "$retries" --retry-delay 2 --connect-timeout 15 -m "$max_t" "$@" "$url" -o "$out" 2>/dev/null; then
      return 0
    fi
  fi
  : >"$out"
  curl -fsSL --retry "$retries" --retry-delay 2 --connect-timeout 15 -m "$max_t" "$@" "$url" -o "$out" 2>/dev/null
}

run_update(){
  local current latest script_url script_tmp meta_tmp script_sha rel_tag asset_url blob_sha self_sha
  RELEASE_JSON_CACHE=""
  reload_net_cache
  release_json_load || true
  ui_clear
  tell "正在检测 sing-box 内核更新..."
  current=$(core_version); latest=$(remote_version)
  local cur_txt="${RED}未知${PLAIN}" lat_txt="${RED}获取失败${PLAIN}"
  [ -n "$current" ] && cur_txt="${GREEN}${current}${PLAIN}"
  [ -n "$latest" ] && lat_txt="${GREEN}${latest}${PLAIN}"
  tell "本地版本: ${cur_txt}"; tell "目标版本: ${lat_txt}"
  if [ -z "$latest" ]; then tell_warn "无法获取最新版本, 请检查网络或 GitHub 访问"
  elif [ -z "$current" ]; then
    if prompt_yes "无法读取当前内核版本, 是否重新下载并安装 sing-box ${GREEN}v${latest}${PLAIN}${BOLD}${YELLOW}"; then
      run_core_reinstall "内核重新安装完成" "内核已下载, 但配置应用失败" "内核重新安装失败"
    fi
  elif [ "$current" != "$latest" ]; then
    if prompt_yes "发现新版本 ${GREEN}v${latest}${PLAIN}${BOLD}${YELLOW}, 是否立即更新"; then
      run_core_reinstall "内核更新完成" "内核更新完成, 但配置应用失败" "内核更新失败"
    fi
  else tell_ok "内核已是最新版本"; fi
  printf "\n"
  tell "正在检测 s 脚本更新..."
  tell "当前脚本版本: ${GREEN}v${SCRIPT_VERSION}${PLAIN}"
  [ -f "$SELF" ] && [ -w "$(dirname "$SELF")" ] || { tell_warn "当前脚本路径不可写, 无法更新"; wait_key; return; }
  local rel_api="https://api.github.com/repos/88860/S-Singbox-Manager/releases/latest"
  local file_api
  meta_tmp=$(mktemp "$(dirname "$SELF")/.sbm-meta.XXXXXX") || { tell_warn "无法创建临时文件"; wait_key; return; }
  register_cleanup "$meta_tmp"
  if ! gh_curl_fetch "$rel_api" "$meta_tmp" 30 3 ||
     ! rel_tag=$(jq -er '.tag_name // empty' "$meta_tmp" 2>/dev/null) ||
     ! [[ "$rel_tag" =~ ^[A-Za-z0-9._-]+$ ]]; then
    tell_warn "无法获取最新正式版信息, 请检查 GitHub 访问"; cleanup_release "$meta_tmp"; wait_key; return
  fi
  asset_url=$(jq -r '(.assets // []) | map(select(.name == "s.sh")) | .[0].browser_download_url // ""' "$meta_tmp" 2>/dev/null || true)
  tell "最新正式版: ${GREEN}${rel_tag}${PLAIN}"
  file_api="https://api.github.com/repos/88860/S-Singbox-Manager/contents/s.sh?ref=$rel_tag"
  if ! gh_curl_fetch "$file_api" "$meta_tmp" 30 3 ||
     ! script_sha=$(jq -er '.sha // empty' "$meta_tmp" 2>/dev/null) ||
     ! [[ "$script_sha" =~ ^[0-9a-fA-F]{40}$ ]]; then
    tell_warn "无法获取正式版脚本校验信息, 放弃更新"; cleanup_release "$meta_tmp"; wait_key; return
  fi
  self_sha=$(script_git_blob_sha "$SELF")
  if [ "$self_sha" = "$script_sha" ]; then
    tell_ok "脚本已是最新正式版 (${rel_tag})"
    cleanup_release "$meta_tmp"
    wait_key
    return
  fi
  if ! prompt_yes "发现正式版 ${GREEN}${rel_tag}${PLAIN}${BOLD}${YELLOW}, 是否立即更新脚本"; then
    cleanup_release "$meta_tmp"
    wait_key
    return
  fi
  script_url="https://raw.githubusercontent.com/88860/S-Singbox-Manager/$rel_tag/s.sh"
  script_tmp=$(mktemp "$(dirname "$SELF")/.sbm-script.XXXXXX") || { tell_warn "无法创建临时文件"; cleanup_release "$meta_tmp"; wait_key; return; }
  register_cleanup "$script_tmp"
  blob_sha=""
  if [ -n "$asset_url" ] && gh_curl_fetch "$asset_url" "$script_tmp" 30 3 && [ -s "$script_tmp" ]; then
    blob_sha=$(script_git_blob_sha "$script_tmp")
  fi
  if [ "$blob_sha" != "$script_sha" ] && gh_curl_fetch "$script_url" "$script_tmp" 30 3 && [ -s "$script_tmp" ]; then
    blob_sha=$(script_git_blob_sha "$script_tmp")
  fi
  if [ "$blob_sha" != "$script_sha" ] && command -v base64 >/dev/null 2>&1; then
    : >"$script_tmp"
    if jq -er '.content // empty' "$meta_tmp" 2>/dev/null | base64 -d >"$script_tmp" 2>/dev/null && [ -s "$script_tmp" ]; then
      blob_sha=$(script_git_blob_sha "$script_tmp")
    fi
  fi
  if [ "$blob_sha" != "$script_sha" ]; then
    local blob_api="https://api.github.com/repos/88860/S-Singbox-Manager/git/blobs/$script_sha"
    if gh_curl_fetch "$blob_api" "$script_tmp" 30 3 -H "Accept: application/vnd.github.raw+json" && [ -s "$script_tmp" ]; then
      blob_sha=$(script_git_blob_sha "$script_tmp")
    fi
  fi
  cleanup_release "$meta_tmp"
  if [ ! -s "$script_tmp" ]; then
    tell_warn "脚本下载失败, 请检查 GitHub 访问"; cleanup_release "$script_tmp"; wait_key; return
  fi
  if [ "$blob_sha" != "$script_sha" ]; then
    tell_warn "脚本完整性校验失败 (预期:${script_sha:0:8} 实际:${blob_sha:0:8}), 放弃更新"
    cleanup_release "$script_tmp"; wait_key; return
  fi
  if bash -n "$script_tmp" 2>/dev/null; then
    if cmp -s "$script_tmp" "$SELF"; then tell_ok "脚本已是最新正式版 (${rel_tag})"
    else
      local new_ver display_ver
      new_ver=$(sed -n 's/^SCRIPT_VERSION="\([^"]*\)"/\1/p' "$script_tmp" | head -1)
      display_ver="$rel_tag"
      [ -n "$new_ver" ] && display_ver="v${new_ver}"
      if chmod 700 "$script_tmp" && mv -f "$script_tmp" "$SELF"; then
        unregister_cleanup "$script_tmp"
        if [ -n "$new_ver" ] && [ "$new_ver" = "$SCRIPT_VERSION" ]; then
          tell_ok "脚本已同步最新正式版 (${rel_tag}), 请重新运行本脚本生效"; exit 0
        else
          tell_ok "脚本已更新至正式版 ${display_ver}, 请重新运行本脚本生效"; exit 0
        fi
      else tell_warn "脚本写入失败, 原脚本未修改"; fi
    fi
  else tell_warn "下载的脚本存在语法错误, 放弃更新"; fi
  cleanup_release "$script_tmp"
  wait_key
}

run_uninstall(){
  local packages
  ui_clear
  tell_warn "警告: 卸载将清空所有配置"
  [ "$(prompt '输入 yes 确认')" = yes ] || return
  mapfile -t packages < <(grep -v '^[[:space:]]*$' "$PKG_LOG" 2>/dev/null)
  systemctl disable --now sing-box 2>/dev/null
  rm -f "$SERVICE_UNIT" "$DROPIN"
  rmdir "$DROPIN_DIR" 2>/dev/null
  systemctl daemon-reload
  clear_hopping_rules
  wg_kernel_teardown_all
  ip link del "$TUN_IF" 2>/dev/null
  reload_net_cache
  sync_resolved_dns_route
  command -v resolvectl >/dev/null 2>&1 && resolvectl flush-caches 2>/dev/null || true
  systemctl is-active --quiet systemd-resolved 2>/dev/null && systemctl restart systemd-resolved 2>/dev/null || true
  rm -rf "$SB_DIR" "$SBM_DIR" /var/lib/sing-box "$CORE" "${CORE}.bak" "${CORE}.new" "$SHORTCUT"
  if [ ${#packages[@]} -gt 0 ]; then
    tell "脚本曾安装过: [ ${packages[*]} ]"
    if prompt_yes "是否移除依赖组件"; then
      DEBIAN_FRONTEND=noninteractive apt-get remove -y -q "${packages[@]}" >/dev/null 2>&1
    fi
  fi
  rm -f "$SELF"
  tell_ok "清理完成"
  exit 0
}

menu_status(){
  local os core arch mem up_secs up_days up_hours up_mins up sb_ver sb_ver_txt sb_asset s_state ip_block="" refresh=1 choice
  while :; do
    if [ "$refresh" = 1 ]; then
      os=$(sed -n 's/^PRETTY_NAME="\(.*\)"/\1/p' /etc/os-release)
      core=$(uname -r)
      arch=$(uname -m)
      mem=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}/MemFree/{f=$2}/Buffers/{b=$2}/^Cached/{c=$2}END{if(a=="")a=f+b+c; printf "%d / %d MB",(t-a)/1024,t/1024}' /proc/meminfo)
      up_secs=$(cut -d. -f1 /proc/uptime)
      up_days=$((up_secs / 86400)); up_hours=$(((up_secs % 86400) / 3600)); up_mins=$(((up_secs % 3600) / 60))
      up=""
      [ "$up_days" -gt 0 ] && up="${up_days}天"
      [ "$up_hours" -gt 0 ] && up="${up}${up_hours}小时"
      [ "$up_mins" -gt 0 ] && up="${up}${up_mins}分钟"
      [ -z "$up" ] && up="不足1分钟"
      sb_ver=$(core_version)
      sb_asset=$(state_get asset)
      sb_ver_txt="${RED}无${PLAIN}"
      [ -n "$sb_ver" ] && sb_ver_txt="${GREEN}${sb_ver}${PLAIN}"
      s_state="${RED}未运行${PLAIN}"
      systemctl is-active --quiet sing-box && s_state="${GREEN}正常运行${PLAIN}"
      ui_title "状态与更新"
      tell "${SKY}系统版本:${PLAIN} ${CYAN}${os}${PLAIN}"
      tell "${SKY}内核架构:${PLAIN} ${CYAN}${core}${PLAIN} ${PURPLE}(${arch})${PLAIN}"
      tell "${SKY}内存状态:${PLAIN} ${YELLOW}${mem}${PLAIN}"
      tell "${SKY}运行时间:${PLAIN} ${GREEN}${up}${PLAIN}"
      tell "${SKY}sing-box:${PLAIN} ${s_state}"
      tell "${SKY}sing-box 版本:${PLAIN} ${sb_ver_txt} ${PURPLE}(${sb_asset:-未知})${PLAIN}"
      tell "${SKY}脚本版本:${PLAIN} ${GREEN}v${SCRIPT_VERSION}${PLAIN}"
      tell ""
      tell "${DIM}正在检测出口 IP...${PLAIN}"
      ip_block=$(render_client_ip_status)
      refresh=0
    fi
    ui_title "状态与更新"
    tell "${SKY}系统版本:${PLAIN} ${CYAN}${os}${PLAIN}"
    tell "${SKY}内核架构:${PLAIN} ${CYAN}${core}${PLAIN} ${PURPLE}(${arch})${PLAIN}"
    tell "${SKY}内存状态:${PLAIN} ${YELLOW}${mem}${PLAIN}"
    tell "${SKY}运行时间:${PLAIN} ${GREEN}${up}${PLAIN}"
    tell "${SKY}sing-box:${PLAIN} ${s_state}"
    tell "${SKY}sing-box 版本:${PLAIN} ${sb_ver_txt} ${PURPLE}(${sb_asset:-未知})${PLAIN}"
    tell "${SKY}脚本版本:${PLAIN} ${GREEN}v${SCRIPT_VERSION}${PLAIN}"
    tell ""
    [ -n "$ip_block" ] && printf '%s\n' "$ip_block"
    tell ""
    menu_item 1 "解锁查询"
    menu_item 2 "纯净度检测"
    menu_item 3 "检测更新"
    menu_item 4 "彻底卸载"
    menu_item 0 "返回"
    choice=$(prompt "请选择")
    case "$choice" in
      1) menu_unlock; refresh=1 ;;
      2) menu_purity; refresh=1 ;;
      3) run_update; refresh=1 ;;
      4) run_uninstall ;;
      0) break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}

bootstrap(){
  init_dirs || exit 1
  check_dependencies || exit 1
  chmod 700 "$SELF" 2>/dev/null
  [ -f "$SELF" ] && [ "$SELF" != "$SHORTCUT" ] && ln -sf "$SELF" "$SHORTCUT" 2>/dev/null
  local had_net_cache=0 _bootstrap_conf config_rebuilt=0
  [ -f "$NET_CACHE" ] && had_net_cache=1
  load_net_cache
  [ "$had_net_cache" = 1 ] && probe_network_stack_async
  if [ ! -x "$CORE" ]; then
    tell "${CYAN}首次运行, 安装 sing-box...${PLAIN}"
    install_core || exit 1
  fi
  SERVICE_UNIT_CHANGED=0
  write_service || exit 1
  systemctl enable sing-box >/dev/null 2>&1 || true
  if [ ! -f "$CONFIG" ]; then
    _bootstrap_conf=$(mktemp) || exit 1
    register_cleanup "$_bootstrap_conf"
    if ! build_config >"$_bootstrap_conf" 2>/dev/null || [ ! -s "$_bootstrap_conf" ] || ! json_write "$CONFIG" <"$_bootstrap_conf"; then
      cleanup_release "$_bootstrap_conf"
      tell_warn "初始配置生成失败, 请进入菜单检查"
      wait_key
      return 0
    fi
    cleanup_release "$_bootstrap_conf"
    config_rebuilt=1
  fi
  if ! "$CORE" check -c "$CONFIG" >/dev/null 2>&1; then
    _bootstrap_conf=$(mktemp) || exit 1
    register_cleanup "$_bootstrap_conf"
    if build_config >"$_bootstrap_conf" 2>/dev/null && [ -s "$_bootstrap_conf" ] && "$CORE" check -c "$_bootstrap_conf" >/dev/null 2>&1; then
      json_write "$CONFIG" <"$_bootstrap_conf" || { cleanup_release "$_bootstrap_conf"; tell_warn "配置写入失败"; wait_key; return 0; }
      cleanup_release "$_bootstrap_conf"
      config_rebuilt=1
      tell_ok "sing-box 配置已重建"
    else
      cleanup_release "$_bootstrap_conf"
      tell_warn "sing-box 配置存在异常, 请进入菜单排查或删除异常节点"
      wait_key
      return 0
    fi
  fi
  if systemctl is-active --quiet sing-box; then
    if [ "$SERVICE_UNIT_CHANGED" = 1 ] || [ "$config_rebuilt" = 1 ]; then
      timeout 15 systemctl restart sing-box >/dev/null 2>&1 || { tell_warn "sing-box 重启失败, 请进入菜单排查"; wait_key; return 0; }
    fi
  else
    timeout 15 systemctl start sing-box >/dev/null 2>&1 || { tell_warn "sing-box 启动失败, 请进入菜单排查"; wait_key; return 0; }
  fi
  sync_hopping_rules || { tell_warn "跳跃规则同步失败, 请进入菜单检查"; wait_key; return 0; }
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case $1 in
    -v|--version)
      echo -e "s ${GREEN}v${SCRIPT_VERSION}${PLAIN}"
      exit 0 ;;
  esac

  [ "$(id -u)" -eq 0 ] || { echo -e "${RED}[✗] 权限不足: 请使用 root 用户运行${PLAIN}"; exit 1; }

  case $1 in
    --wg-pre)
      init_dirs || exit 1
      reload_net_cache
      wg_kernel_sync_ifaces || exit 1
      exit 0 ;;
    --sync)
      init_dirs || exit 1
      reload_net_cache
      wg_kernel_sync_routing || exit 1
      [ "$(state_get exit 2>/dev/null)" = wireguard ] && wg_cli_failover_ep || true
      sync_hopping_rules || exit 1
      if [ -f "$CONFIG" ] && jq -e '.inbounds[]? | select(.type=="tun")' "$CONFIG" >/dev/null 2>&1; then
        for _ in $(seq 1 25); do ip link show "$TUN_IF" >/dev/null 2>&1 && break; sleep 0.2; done
      fi
      sync_resolved_dns_route
      exit 0 ;;
    --clear-hopping)
      reload_net_cache
      clear_hopping_rules
      sync_resolved_dns_route
      exit 0 ;;
  esac

  bootstrap || exit 1

  while :; do
    ui_title "s 管理器"
        menu_item 1 "服务端管理"
    menu_item 2 "客户端管理"
    menu_item 3 "WireGuard 管理"
    menu_item 4 "WARP 管理"
    menu_item 5 "状态与更新"
    menu_item 0 "退出"
        case $(prompt "请选择") in
      1) menu_server ;;
      2) menu_client ;;
      3) menu_wireguard ;;
      4) menu_warp ;;
      5) menu_status ;;
      0) ui_clear; exit 0 ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
fi
