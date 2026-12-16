# Architectural Boundaries & Hard Invariants

This document defines the non-negotiable engineering boundaries of `S-Singbox-Manager`. Any refactor, new feature (such as DNS management or new protocols), or optimization **must** preserve every invariant below.

## 1. End-to-End Composite Dual-Stack Egress Parity

A client connected to the server (via any sing-box inbound protocol or `wg-server`) **must inherit the server's complete composite IPv4 + IPv6 egress**, never losing either stack when the server mixes tunnel and native exits:

| Server Physical Stack | Active Exit Mode | Required Client & Server Effective Egress |
| :--- | :--- | :--- |
| Dual-Stack (`v4 + v6`) | `warp` (`ipv4`) | **WARP IPv4 + Native IPv6** (both stacks intact) |
| Dual-Stack (`v4 + v6`) | `warp` (`ipv6`) | **Native IPv4 + WARP IPv6** (both stacks intact) |
| Dual-Stack (`v4 + v6`) | `warp` (`dual`) | **WARP IPv4 + WARP IPv6** |
| IPv4-Only (`v4`) | `warp` (`ipv6`) | **Native IPv4 + WARP IPv6** |
| IPv4-Only (`v4`) | `warp` (`dual`) | **WARP IPv4 + WARP IPv6** |
| IPv6-Only (`v6`) | `warp` (`ipv4`) | **WARP IPv4 + Native IPv6** |
| IPv6-Only (`v6`) | `warp` (`dual`) | **WARP IPv4 + WARP IPv6** |
| Any | `wireguard` / `peer-*` | Exact egress of the upstream peer/server (recursively) |

### Mechanisms Enforcing This Invariant
- **sing-box Route Split (`src/40_singbox_compiler.sh` → `config_build_rules`)**: In single-stack WARP modes (`ipv4` / `ipv6`), `0.0.0.0/0` and `::/0` are explicitly routed to `warp` vs `direct` both before and after `{action: "resolve"}`.
- **Non-Collapsing DNS Strategy (`src/40_singbox_compiler.sh` → `build_config`)**: `dns_strategy` only narrows to `ipv4_only` / `ipv6_only` when the kernel or combined physical+WARP stacks genuinely lack the other family. On dual-stack or complementary single-stack + WARP combinations, `prefer_ipv4` / `prefer_ipv6` is preserved so both `A` and `AAAA` records resolve.
- **Per-Family Kernel Policy Routing (`src/80_wg_kernel.sh` → `wg_kernel_sync_routing`)**: `need_v4` / `need_v6` installs table `51821` (`WG_TABLE_WARP`) only for the WARP-managed address family, leaving the other family on `main` (native egress).
- **Scoped Kill Switch & NAT (`src/80_wg_kernel.sh`)**: `forward_guard` restricts `wg-server` egress strictly per `meta nfproto ipv4` / `meta nfproto ipv6` in single-stack WARP mode, and `postrouting_nat` masquerades both `oifname "$exit_if"` and `iifname "$WG_SRV_IF" oifname != "$WG_SRV_IF"`.

## 2. Full-Chain Hybrid Client+Server Forwarding & Multi-Hop Cascading

- **Unified Exit & DNS Parity**: Host traffic, `wg-server` downstream traffic, and sing-box inbound traffic all share the exact same exit and DNS resolution path. Clients always observe the server's exact egress IP(s) and DNS exit.
- **Multi-Hop Cascading (`Client → Server A → Server B → ...`)**: When Server A chains to Server B via `peer-*` (TUN) or `wg-client` (kernel WG), all inner business traffic and DNS queries (`dns-remote` with `detour` or `bind_interface`) cascade upward transparently to Server B and recursively inherit Server B's composite egress and DNS. Only the outer transport handshake to `peer_host` bypasses via `dns-direct` / `main`.
- **Zero Traffic & DNS Leaks**:
  - `forward_guard` drops any `wg-server` packet attempting to bypass the active exit interface on its managed address family.
  - `prerouting_dns` (for `wg-server`) and `output_dns` (for host, bypassing `0x200` / `0xca6c` / `0x400`) redirect port 53 TCP/UDP into sing-box `:1053` (`WG_DNS_PORT`); `input_guard` blocks external access to `:1053`.
  - In TUN mode (`use_tun=1`), `tun-in` hijacks DNS (`action: "hijack-dns"`) while `route_exclude_address` and `bypass` rules protect host reachability and `peer_host`.

## 3. Host Reachability: Ping (ICMP/ICMPv6) & Port-Agnostic SSH Always Direct

- **Ping (ICMP / ICMPv6) Always Direct**:
  - **Kernel WG / WARP mode (`src/80_wg_kernel.sh` → `output_mangle`)**: All host outbound `icmp` and `icmpv6` packets are marked with `WG_FWMARK_BYPASS` (`0x200` → `pref 110 lookup main`) so host ping always exits directly via the physical NIC, with the sole surgical exception of `ip daddr != ${wg_peer4}` / `ip6 daddr != ${wg_peer6}` for internal WireGuard tunnel health-check probes (`_wg_cli_probe_tunnel`).
  - **TUN mode (`src/40_singbox_compiler.sh` → `config_build_rules`)**: `{inbound: ["tun-in"], network: "icmp", action: "bypass", outbound: "direct"}` bypasses TUN directly.
  - **Inbound Ping**: Handled via `prerouting_mangle` (`ct mark 0x200`) → `output_mangle` (`meta mark set ct mark`) → `pref 110 lookup main`.
- **SSH Always Direct — Never Assume or Hardcode Port 22**:
  - **6-Source Dynamic Port Discovery (`src/20_network.sh` → `ssh_ports`)**: Dynamically aggregates SSH ports from `$SSH_CONNECTION`, live `ss -Hlntp` sockets (`sshd`/`sshd-session`/`dropbear`), systemd `ssh.socket`/`sshd.socket`, `/etc/ssh/sshd_config`, `/etc/ssh/sshd_config.d/*.conf`, and `sshd -T`. Never hardcodes port `22`; also feeds `protected_ports()` to prevent protocol or port-hopping collisions.
  - **Multi-Layer Direct Bypass**:
    1. Kernel WG / WARP mode: `ct mark 0x200` source-return (`prerouting_mangle` + `output_mangle` + `pref 110`) protects inbound SSH on any port.
    2. TUN route exclusion (`config_build_tun_inbounds`): Excludes `$SSH_CONNECTION` client IP and all physical local IPs.
    3. TUN dynamic source-port bypass: `source_port: $ssh_ports` (`action: "bypass", outbound: "direct"`).
    4. TUN process-name bypass: `process_name: ["ssh", "sshd", "sshd-session", "sshd-auth", "dropbear"]` (protects both inbound SSH servers and outbound `ssh` sessions).
    5. TUN client-IP bypass + protocol-sniff fallback: bypasses `$SSH_CONNECTION` client IP CIDR and routes `{protocol: "ssh", action: "route", outbound: "direct"}` after `{action: "sniff"}`.

## 4. Kernel Data-Plane, Anti-Loop & Source-Return Isolation

- **Pure Kernel WireGuard / WARP (`use_tun=0`)**: Never force `wireguard` or `warp` exits through userspace TUN.
- **Three `fwmark` Classes & `ip rule` Priority Chain**:
  - `0x200` (`512`, `WG_FWMARK_BYPASS`): Inbound return traffic (via `ct mark`), sing-box `direct`, `dns-direct`, and host ICMP/ICMPv6 → `pref 110 lookup main`.
  - `0xca6c` (`WG_FWMARK_OUTER`): WireGuard/WARP outer UDP encapsulation → `pref 120 lookup main` (prevents routing loops).
  - `0x400` (`1024`, `WG_FWMARK_TUN_DNS`): sing-box `bind_interface` tunnel outbound & remote DNS → `pref 130 oif "$iface" lookup <table>` and bypassed by `output_dns`.
  - Strict `ip rule` order: `100` (`suppress_prefixlength 0`) → `105` (physical src IP) → `108` (endpoint IP) → `110` (`0x200`) → `120` (`0xca6c`) → `130` (`oif`) → `200` (default tunnel table `51820` / `51821`).
- **Kernel WARP 3-Byte `reserved` Injection**:
  - IPv4 endpoints: `nftables` `warp_egress` / `warp_ingress` (`@th,72,24` + `udp checksum set 0`).
  - IPv6 endpoints: physical NIC `tc clsact` + `flower` + `pedit` (offsets `49`/`50`) + `action csum udp`.

## 5. Native Dual-Stack DNS & Strict Modern sing-box (1.12+) Syntax

- **Full-Chain Dual-Stack DNS**: Provision `dns-in-v4`, `dns-in-v6`, `dns-in-wg4`, `dns-in-wg6` as applicable; maintain `dns-bootstrap` (hosts) scoped to physically reachable IPs to prevent DoH bootstrap deadlock; run dual-stack Cloudflare + Google race DNS across direct, WG, WARP, and proxy exits.
- **Zero Legacy sing-box Syntax**:
  - Typed DNS servers only (`type: "https" | "udp" | "hosts"`, `server`, `server_port`, `path`, `tls`, `predefined`) — never legacy `address` or `address_resolver`.
  - Race rules using `action: "evaluate"`, `match_response`, `response_rcode`, `action: "respond"`, `race: true`, `optimistic: true`.
  - Route rule actions only (`action: "route" | "hijack-dns" | "resolve" | "sniff" | "bypass"`) — never legacy `dns-out` / `block` outbounds or inbound `sniff: true`.
  - `route.default_domain_resolver`, outbound `domain_resolver`, and top-level `certificate_providers` — never legacy `domain_strategy` or inline ACME blocks.

## 6. Distribution, Build & Self-Update Contract

- Root `s.sh` is deterministically generated from `src/[0-9][0-9]_*.sh` via `./scripts/build.sh` (`make all`), keeping `^SCRIPT_VERSION="..."` at column 0 for `run_update()` Git blob SHA-1 and version verification.
- All configuration changes must flow through `build_config()` → `apply_config()` (`flock` + `sing-box check` + `_apply_rollback`) and systemd drop-in hooks (`--wg-pre`, `--sync`, `--clear-hopping`).
