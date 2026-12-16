# ------------------------------------------------------------------------------
# Module : 41_singbox_service.sh
# Layer  : Service Runtime
# Purpose: sing-box binary installer, systemd unit/drop-in, and transactional apply/rollback
# ------------------------------------------------------------------------------

core_version(){
  [ -x "$CORE" ] || return 0
  "$CORE" version 2>/dev/null | awk '/version/{print $3; exit}'
}

asset_candidates(){
  case $(uname -m) in
    x86_64|amd64) printf '%s\n' linux-amd64 linux-amd64-glibc linux-amd64-musl ;;
    aarch64|arm64) printf '%s\n' linux-arm64 linux-arm64-glibc linux-arm64-musl ;;
    armv7l|armv8l) printf '%s\n' linux-armv7 linux-armv7-glibc linux-armv7-musl ;;
    armv6l) printf '%s\n' linux-armv6 ;;
    armv5l) printf '%s\n' linux-armv5 ;;
    i386|i686) printf '%s\n' linux-386 linux-386-glibc ;;
    riscv64) printf '%s\n' linux-riscv64 linux-riscv64-glibc ;;
    loongarch64) printf '%s\n' linux-loong64 linux-loong64-glibc ;;
    ppc64le) printf '%s\n' linux-ppc64le ;;
    s390x) printf '%s\n' linux-s390x ;;
    mips64el) printf '%s\n' linux-mips64le ;;
    mipsel) printf '%s\n' linux-mipsle ;;
  esac
}

release_json_load(){
  local json=""
  reload_net_cache
  if [ -n "$NET_IPV4" ]; then
    json=$(curl -4 -fsSL --retry 2 --retry-delay 1 --connect-timeout 10 -m 15 "$GH_API/releases/latest" 2>/dev/null) || json=""
  fi
  if [ -z "$json" ]; then
    json=$(curl -fsSL --retry 2 --retry-delay 1 --connect-timeout 10 -m 15 "$GH_API/releases/latest" 2>/dev/null) || return 1
  fi
  jq -e . >/dev/null 2>&1 <<<"$json" || return 1
  RELEASE_JSON_CACHE="$json"
}

release_json(){
  if [ -n "$RELEASE_JSON_CACHE" ]; then printf '%s' "$RELEASE_JSON_CACHE"; return 0; fi
  release_json_load || return 1
  printf '%s' "$RELEASE_JSON_CACHE"
}

remote_version(){
  local json tag
  json=$(release_json) || return 1
  tag=$(jq -er '.tag_name // empty' <<<"$json" 2>/dev/null) || return 1
  printf '%s\n' "${tag#v}"
}

install_core(){
  local json url asset candidate tmp found digest
  reload_net_cache
  json=$(release_json) || { tell_warn "获取版本信息失败或遭遇 API 限流"; return 1; }
  for candidate in $(asset_candidates); do
    url=$(jq -er --arg s "$candidate.tar.gz" '.assets[]?|select(.name|endswith($s))|.browser_download_url' <<<"$json" 2>/dev/null | head -1) || url=
    digest=$(jq -er --arg s "$candidate.tar.gz" '.assets[]?|select(.name|endswith($s))|.digest // empty' <<<"$json" 2>/dev/null | head -1) || digest=
    [ -n "$url" ] && { asset=$candidate; break; }
  done
  [ -n "$url" ] || { tell_warn "未找到匹配架构的安装包"; return 1; }
  mkdir -p /root || { tell_warn "/root 目录不可用"; return 1; }
  tmp=$(mktemp -d /root/.sbm-core.XXXXXX) || { tell_warn "临时目录创建失败"; return 1; }
  INSTALL_TMP_DIR="$tmp"
  if ! gh_curl_fetch "$url" "$tmp/core.tar.gz" 240 3; then
    rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "安装包下载失败"; return 1
  fi
  if [ -z "$digest" ]; then
    rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "发布元数据未提供安装包 SHA-256, 拒绝安装"; return 1
  fi
  local expected actual
  expected=${digest#sha256:}
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || { rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "安装包 SHA-256 格式无效"; return 1; }
  actual=$(sha256sum "$tmp/core.tar.gz" | awk '{print $1}')
  [ "${actual,,}" = "${expected,,}" ] || { rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "安装包 SHA-256 校验失败"; return 1; }
  tar -xzf "$tmp/core.tar.gz" -C "$tmp" || { rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "安装包解压失败"; return 1; }
  found=$(find "$tmp" -type f -name sing-box | head -1)
  [ -n "$found" ] || { rm -rf "$tmp"; INSTALL_TMP_DIR=""; tell_warn "未找到二进制文件"; return 1; }
  local had_bak=0
  if [ -f "$CORE" ]; then cp -a "$CORE" "${CORE}.bak" && had_bak=1; fi
  if ! { cp "$found" "${CORE}.new" && chmod 755 "${CORE}.new" && mv -f "${CORE}.new" "$CORE"; }; then
    rm -f "${CORE}.new"
    [ "$had_bak" = 1 ] && rm -f "${CORE}.bak"
    rm -rf "$tmp"; INSTALL_TMP_DIR=""
    tell_warn "sing-box 二进制安装失败"
    return 1
  fi
  rm -rf "$tmp" || return 1
  INSTALL_TMP_DIR=""
  state_set asset "$asset" || return 1
  tell_ok "sing-box 内核已安装: $(core_version) [$asset]"
}

write_service(){
  local tmp changed=0
  tmp=$(mktemp) || return 1
  cat >"$tmp" <<EOF
[Unit]
Description=sing-box
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$SB_DIR
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
NoNewPrivileges=true
ExecStart=$CORE -D /var/lib/sing-box -c $CONFIG run
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
  if [ ! -f "$SERVICE_UNIT" ] || ! cmp -s "$tmp" "$SERVICE_UNIT"; then
    install -m644 "$tmp" "$SERVICE_UNIT" || { rm -f "$tmp"; return 1; }
    changed=1
  fi
  rm -f "$tmp"
  write_dropin || return 1
  if [ "$changed" = 1 ]; then
    SERVICE_UNIT_CHANGED=1
  fi
  if [ "$SERVICE_UNIT_CHANGED" = 1 ]; then
    systemctl daemon-reload || return 1
  fi
  return 0
}

write_dropin(){
  local tmp
  mkdir -p "$DROPIN_DIR" || return 1
  tmp=$(mktemp) || return 1
  cat >"$tmp" <<EOF
[Service]
ExecStartPre=-$SHORTCUT --wg-pre
ExecStartPost=-$SHORTCUT --sync
ExecStopPost=-$SHORTCUT --clear-hopping
EOF
  if [ ! -f "$DROPIN" ] || ! cmp -s "$tmp" "$DROPIN"; then
    install -m644 "$tmp" "$DROPIN" || { rm -f "$tmp"; return 1; }
    SERVICE_UNIT_CHANGED=1
  fi
  rm -f "$tmp"
  return 0
}

run_core_reinstall(){
  local success_msg=$1 apply_fail_msg=$2 install_fail_msg=$3
  if install_core; then
    if apply_config; then
      tell_ok "$success_msg"
      rm -f "${CORE}.bak"
    else
      tell_warn "$apply_fail_msg"
      if [ -f "${CORE}.bak" ]; then
        mv -f "${CORE}.bak" "$CORE" && apply_config_quiet || true
      fi
    fi
  else
    tell_warn "$install_fail_msg"
  fi
}

restore_config(){
  local backup=$1
  wg_kernel_clear_routing
  if [ -n "$backup" ] && [ -s "$backup" ]; then
    install -m600 "$backup" "$CONFIG" || return 1
    wg_kernel_sync_ifaces || true
    timeout 15 systemctl restart sing-box >/dev/null 2>&1 || return 1
    systemctl is-active --quiet sing-box || return 1
    wg_kernel_sync_routing || true
    sync_resolved_dns_route
  else
    rm -f "$CONFIG" || return 1
    wg_kernel_teardown_all
    timeout 15 systemctl stop sing-box >/dev/null 2>&1 || return 1
    systemctl is-active --quiet sing-box && return 1 || true
    sync_resolved_dns_route
  fi
}

_apply_rollback(){
  local prev_conf=$1
  if ! restore_config "$prev_conf"; then
    cleanup_release "$prev_conf"; flock -u 8; exec 8>&-; return 2
  fi
  APPLY_CONFIG_INSTALLED=0
  cleanup_release "$prev_conf"
  sync_hopping_rules || { flock -u 8; exec 8>&-; return 2; }
  flock -u 8; exec 8>&-; return 1
}

apply_config(){
  local tmp build_err error line guard=0 prev_conf=""
  APPLY_CONFIG_INSTALLED=0
  APPLY_LAST_ERR=""
  exec 8>"$CONFIG_LOCK" || { tell_warn "配置锁创建失败"; return 1; }
  flock -w 30 8 || { tell_warn "配置正在被其他任务修改"; exec 8>&-; return 1; }
  tmp=$(mktemp) || { flock -u 8; exec 8>&-; return 1; }
  register_cleanup "$tmp"
  if [ -f "$CONFIG" ]; then
    prev_conf=$(mktemp) || { cleanup_release "$tmp"; flock -u 8; exec 8>&-; tell_warn "配置备份文件创建失败"; return 1; }
    register_cleanup "$prev_conf"
    cp "$CONFIG" "$prev_conf" || { cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-; tell_warn "配置备份失败"; return 1; }
  fi
  build_err=$(mktemp) || { cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-; return 1; }
  register_cleanup "$build_err"
  if ! build_config >"$tmp" 2>"$build_err"; then
    if [ -s "$build_err" ]; then
      while IFS= read -r line; do tell "$line"; done <<<"$(head -4 "$build_err")"
    fi
    cleanup_release "$tmp" "$prev_conf" "$build_err"; flock -u 8; exec 8>&-; tell_warn "配置生成失败"; return 1
  fi
  cleanup_release "$build_err"
  [ -s "$tmp" ] || { cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-; tell_warn "配置写入异常"; return 1; }
  if ! error=$("$CORE" check -c "$tmp" 2>&1); then
    tell_warn "配置校验未通过:"
    while IFS= read -r line; do tell "$line"; done <<<"$(head -4 <<<"$error")"
    cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-; return 1
  fi
  if ! install -m600 "$tmp" "$CONFIG"; then
    cleanup_release "$tmp" "$prev_conf"; flock -u 8; exec 8>&-
    tell_warn "配置安装失败"
    return 1
  fi
  APPLY_CONFIG_INSTALLED=1
  cleanup_release "$tmp"
  if ! wg_kernel_sync_ifaces; then
    tell_warn "内核 WireGuard 网卡初始化失败${APPLY_LAST_ERR:+ (${APPLY_LAST_ERR})}, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  if ! timeout 15 systemctl restart sing-box >/dev/null 2>&1; then
    tell_warn "sing-box 重载/重启失败, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  sleep 1
  if systemctl is-failed --quiet sing-box 2>/dev/null; then
    tell_warn "sing-box 重载后进入失败状态, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  while ! systemctl is-active --quiet sing-box; do
    sleep 0.2; guard=$((guard+1)); [ "$guard" -gt 50 ] && break
  done
  if ! systemctl is-active --quiet sing-box; then
    tell_warn "服务启动异常:"
    while IFS= read -r line; do tell "$line"; done <<<"$(journalctl -u sing-box -n 5 --no-pager 2>/dev/null)"
    _apply_rollback "$prev_conf"; return $?
  fi
  if ! wg_kernel_sync_routing; then
    tell_warn "内核 WireGuard 策略路由同步失败${APPLY_LAST_ERR:+ (${APPLY_LAST_ERR})}, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  if ! sync_hopping_rules; then
    tell_warn "跳跃规则同步失败, 正在回滚配置"
    _apply_rollback "$prev_conf"; return $?
  fi
  cleanup_release "$prev_conf"
  sync_resolved_dns_route
  flock -u 8; exec 8>&-
  return 0
}

apply_config_quiet(){ apply_config >/dev/null 2>&1; }
