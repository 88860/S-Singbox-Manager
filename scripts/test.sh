#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Script : scripts/test.sh
# Purpose: Validate syntax, module headers/boundaries, sync, contracts, and units
# Usage  : ./scripts/test.sh
# ------------------------------------------------------------------------------
set -euo pipefail
export LC_ALL=C

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT_FILE="$ROOT_DIR/s.sh"

echo "[1/6] Checking syntax of src/*.sh, scripts/*.sh, and s.sh..."
for f in "$ROOT_DIR"/src/[0-9][0-9]_*.sh "$ROOT_DIR"/scripts/*.sh "$OUT_FILE"; do
  bash -n "$f"
done

echo "[2/6] Checking module headers & boundaries..."
for f in "$ROOT_DIR"/src/[0-9][0-9]_*.sh; do
  mod_name=$(basename "$f")
  grep -Fqx "# Module : ${mod_name}" "$f" || {
    echo "Error: $mod_name missing standardized header '# Module : ${mod_name}'" >&2
    exit 1
  }
done
DUP_FNS=$(grep -hE '^[a-zA-Z_][a-zA-Z0-9_]*\(\)\{' "$ROOT_DIR"/src/[0-9][0-9]_*.sh \
  | sed 's/().*//' | sort | uniq -d || true)
if [ -n "$DUP_FNS" ]; then
  echo "Error: duplicate function definitions across src/*.sh:" >&2
  printf '%s\n' "$DUP_FNS" >&2
  exit 1
fi

echo "[3/6] Verifying build synchronization..."
bash "$ROOT_DIR/scripts/build.sh" --check

echo "[4/6] Verifying distribution & self-update contract..."
[ -x "$OUT_FILE" ] || { echo "Error: s.sh is not executable" >&2; exit 1; }
EXPECTED_VER=$(sed -n 's/^SCRIPT_VERSION="\([^"]*\)"/\1/p' "$OUT_FILE" | head -n 1)
[ -n "$EXPECTED_VER" ] || { echo "Error: missing SCRIPT_VERSION at column 0" >&2; exit 1; }

echo "[5/6] Checking CLI --version output..."
VER_OUT=$(bash "$OUT_FILE" --version)
[[ "$VER_OUT" == *"v${EXPECTED_VER}"* ]] || {
  echo "Unexpected --version output: '$VER_OUT' (expected to contain v${EXPECTED_VER})" >&2
  exit 1
}

echo "[6/6] Running functional unit tests in isolated sandbox..."
TMP_SANDBOX=$(mktemp -d)
trap 'rm -rf "$TMP_SANDBOX"' EXIT

bash -c '
  set -eo pipefail
  # shellcheck disable=SC1090
  source "$1"
  SBM_DIR="$2/sbm"
  SB_DIR="$2/sb"
  NODE_DIR="$SBM_DIR/nodes"
  PEER_DIR="$SBM_DIR/peers"
  WG_DIR="$SBM_DIR/wg"
  STATE="$SBM_DIR/state.json"
  ACME_DIR="$SBM_DIR/acme"
  CONFIG="$SB_DIR/config.json"
  PKG_LOG="$SBM_DIR/apt_installed"
  mkdir -p "$NODE_DIR" "$PEER_DIR" "$WG_DIR" "$ACME_DIR" "$SB_DIR"

  # 1. State store round-trip & snapshot/restore
  state_init
  state_set domain "example.com"
  [ "$(state_get domain)" = "example.com" ]
  snap=$(state_snapshot)
  state_set domain "changed.example.com"
  [ "$(state_get domain)" = "changed.example.com" ]
  state_restore "$snap"
  [ "$(state_get domain)" = "example.com" ]

  # 2. String & IP helpers
  [ "$(sanitize_domain "  https://example.com:443/path  ")" = "example.com" ]
  [ "$(normalize_ip "1.1.1.1")" = "1.1.1.1" ]
  enc=$(uri_encode "hello world/test")
  [ "$(uri_decode "$enc")" = "hello world/test" ]
  validate_range "10000-20000"

  # 3. server_node_meta single-jq helper
  sample_node="$NODE_DIR/test-node.json"
  printf "{\"name\":\"demo\",\"kind\":\"vless-reality\",\"tls_mode\":\"reality\"}\n" > "$sample_node"
  IFS=$'\''\t'\'' read -r n_name n_kind n_tls < <(server_node_meta "$sample_node")
  [ "$n_name" = "demo" ] && [ "$n_kind" = "vless-reality" ] && [ "$n_tls" = "reality" ]

  # 4. config_build_dns across all exit modes & stacks
  for mode_spec in \
    "prefer_ipv4|direct||both||1|" \
    "ipv4_only|direct||v4||0|" \
    "ipv6_only|direct||v6||1|" \
    "prefer_ipv4|wireguard||both|example.org|1|wg-client" \
    "ipv4_only|wireguard||v4|example.org|0|wg-client" \
    "prefer_ipv4|warp|dual|both||1|warp" \
    "ipv4_only|warp|ipv4|v4||0|warp" \
    "ipv6_only|warp|ipv6|v6||1|warp" \
    "prefer_ipv4|peer-1||both|proxy.example.com|1|"; do
    IFS="|" read -r strat final wmode pstack phost v6k eif <<<"$mode_spec"
    dns_json=$(config_build_dns "$strat" "$final" "$wmode" "$pstack" "$phost" "$v6k" "$eif")
    jq -e ".servers | length >= 3" <<<"$dns_json" >/dev/null
    jq -e ".servers[] | select(.tag == \"dns-direct\")" <<<"$dns_json" >/dev/null
    jq -e ".servers[] | select(.tag == \"dns-bootstrap\")" <<<"$dns_json" >/dev/null
  done

  # 5. URI parsing (parse_uri -> uri_to_outbound)
  ctx_vless=$(parse_uri "vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443?encryption=none&security=tls&sni=example.com&type=tcp#demo")
  out_vless=$(uri_to_outbound "peer-vless" "$ctx_vless")
  jq -e ".type == \"vless\" and .server == \"1.2.3.4\" and .server_port == 443 and .tag == \"peer-vless\"" <<<"$out_vless" >/dev/null

  ctx_hy2=$(parse_uri "hysteria2://secretpass@1.2.3.4:8443?sni=example.com#hy2demo")
  out_hy2=$(uri_to_outbound "peer-hy2" "$ctx_hy2")
  jq -e ".type == \"hysteria2\" and .server == \"1.2.3.4\" and .server_port == 8443 and .tag == \"peer-hy2\"" <<<"$out_hy2" >/dev/null

  echo "ALL_UNIT_TESTS_PASSED"
' _ "$OUT_FILE" "$TMP_SANDBOX"
