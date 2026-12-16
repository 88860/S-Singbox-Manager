#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Module : 00_constants.sh
# Layer  : Constants
# Purpose: Global defaults, system paths, version, and upstream DNS/WG/WARP constants
# ------------------------------------------------------------------------------

# Shell environment
export LC_ALL=C
shopt -s nullglob

# Runtime & rollback state
CERT_BG_PID=""
CERT_PENDING_NODE=""
CERT_PENDING_APPLIED=0
APPLY_CONFIG_INSTALLED=0
WARP_ROLLBACK_ACTIVE=0
WARP_ROLLBACK_APPLIED=0
WARP_ROLLBACK_PREV=""
WARP_ROLLBACK_WG=0
WARP_ROLLBACK_STARTED=""
WARP_ROLLBACK_TF=""
INSTALL_TMP_DIR=""
CERT_PRE_STATE=""
WARP_PRE_REG_BAK=""
RELEASE_JSON_CACHE=""
SERVICE_UNIT_CHANGED=0
PEER_LIST_CACHE=""
PEER_FILES_CACHE=()
CLEANUP_PATHS=()
CLEANUP_PIDS=()

# ANSI terminal palette
RED=$'\033[1;31m'
GREEN=$'\033[1;32m'
CYAN=$'\033[1;36m'
YELLOW=$'\033[1;33m'
PURPLE=$'\033[1;35m'
SKY=$'\033[38;5;117m'
WHITE=$'\033[1;37m'
BROWN=$'\033[1;38;5;208m'
DIM=$'\033[38;5;117m'
BOLD=$'\033[1m'
PLAIN=$'\033[0m'

# System & manager paths
SB_DIR=/etc/sing-box
CONFIG=$SB_DIR/config.json
SBM_DIR=/etc/sbm
NODE_DIR=$SBM_DIR/nodes
PEER_DIR=$SBM_DIR/peers
WG_DIR=$SBM_DIR/wg
WG_SRV_CONF=$WG_DIR/server.json
WG_CLI_CONF=$WG_DIR/client.json
STATE=$SBM_DIR/state.json
ACME_DIR=$SBM_DIR/acme
PKG_LOG=$SBM_DIR/apt_installed
NET_CACHE=$SBM_DIR/net_cache
CONFIG_LOCK=$SBM_DIR/config.lock
WG_ROUTE_LOCK=$SBM_DIR/wg_route.lock
APPLY_LAST_ERR=""

# Script identity & core service metadata (SCRIPT_VERSION must stay at column 0)
SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
SCRIPT_VERSION="26.12.16"
SHORTCUT=/usr/local/bin/s
CORE=/usr/local/bin/sing-box
SERVICE_UNIT=/etc/systemd/system/sing-box.service
DROPIN_DIR=/etc/systemd/system/sing-box.service.d
DROPIN=$DROPIN_DIR/sbm.conf
GH_API=https://api.github.com/repos/SagerNet/sing-box

# Network interfaces, WireGuard routing marks & WARP endpoints
TUN_IF=singbox
WG_SRV_IF=wg-server
WG_CLI_IF=wg-client
WARP_IF=warp
WG_NFT_TABLE=sbm_wg
WG_DNS_PORT=1053
WG_FWMARK_OUTER=0xca6c
WG_FWMARK_BYPASS=0x200
WG_FWMARK_BYPASS_DEC=512
WG_FWMARK_TUN_DNS=0x400
WG_FWMARK_TUN_DNS_DEC=1024
WG_TABLE_CLI=51820
WG_TABLE_WARP=51821
WARP_DIR=$SBM_DIR/warp
WARP_CONF=$WARP_DIR/config.json
WARP_API=https://api.cloudflareclient.com/v0a2158/reg
WARP_TRACE=https://www.cloudflare.com/cdn-cgi/trace
CERT_TAG=acme-cert
HOP_TABLE=sbm_hop

# Upstream DNS defaults
DNS_CF_HOST="cloudflare-dns.com"
DNS_CF_V4='["1.1.1.1","1.0.0.1"]'
DNS_CF_V6='["2606:4700:4700::1111","2606:4700:4700::1001"]'
DNS_GG_HOST="dns.google"
DNS_GG_V4='["8.8.8.8","8.8.4.4"]'
DNS_GG_V6='["2001:4860:4860::8888","2001:4860:4860::8844"]'
