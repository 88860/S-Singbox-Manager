<div align="center">


# S-Singbox-Manager


**Pure Bash Single-File · Full-Featured Interactive sing-box Manager**


[![Version](https://img.shields.io/badge/Version-v26.12.16-00b894?style=flat-square)](https://github.com/88860/S-Singbox-Manager)
[![Shell](https://img.shields.io/badge/Shell-Bash-4eaa25?style=flat-square&logo=gnu-bash&logoColor=white)](https://www.gnu.org/software/bash/)
[![Core](https://img.shields.io/badge/Core-sing--box-0984e3?style=flat-square)](https://github.com/SagerNet/sing-box)
[![OS](https://img.shields.io/badge/OS-Debian%20%7C%20Ubuntu-e84393?style=flat-square&logo=debian&logoColor=white)](#quick-start)
[![Network](https://img.shields.io/badge/Network-IPv4%20%2F%20IPv6%20Dual--Stack-6c5ce7?style=flat-square)](#architecture--security-highlights)
[![CI](https://img.shields.io/github/actions/workflow/status/88860/S-Singbox-Manager/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/88860/S-Singbox-Manager/actions/workflows/ci.yml)


[简体中文](README.md) | **English**


[Quick Start](#quick-start) · [Core Features](#core-features) · [Protocol Matrix](#protocol-matrix) · [Architecture & Security](#architecture--security-highlights) · [Operations & Layout](#operations--layout) · [Architecture & Development](#architecture--development)


</div>


---


## Overview


`S-Singbox-Manager` (CLI shortcut: `s`) is a pure Bash, single-file interactive operations manager built around **sing-box**. It integrates **multi-protocol server management, transparent TUN global takeover, kernel WireGuard tunnels (concurrent server & client), kernel Cloudflare WARP exit routing, IP purity & unlock checks, and automated ACME certificate issuance** with strict transactional rollbacks and supply-chain integrity verification.


> [!IMPORTANT]
> **Requirements**: **Root privileges** on **Debian / Ubuntu** (`apt` + `systemd`), `sing-box` ≥ `v1.14.0` (installed automatically on first run). Supports IPv4-only, IPv6-only, and Dual-Stack hosts.


---


## Quick Start


### One-Line Install & Run


```bash
curl -fsSL https://raw.githubusercontent.com/88860/S-Singbox-Manager/main/s.sh -o /root/s.sh && chmod 700 /root/s.sh && bash /root/s.sh
```


On first launch, the script installs missing dependencies, fetches the latest architecture-matched `sing-box` binary (with mandatory SHA-256 verification), configures the `systemd` unit, and registers the global shortcut `/usr/local/bin/s`.


### CLI Quick Reference


| Command | Description |
| :--- | :--- |
| `s` | Launch the interactive main menu |
| `s -v` / `s --version` | Display the current script version (e.g., `s v26.12.16`) |


---


## Core Features


* **Multi-Protocol Server Management**: Create, delete, and hot-edit 9 protocol families / 15 transport combinations. Automatically generates standard share URIs using your bound domain or physical NIC public IPv4 / IPv6 addresses.
* **Client & Transparent TUN Takeover**: Import external nodes via standard URIs with strict anti-loopback validation (blocking loopback and local NIC/public IPs) and concurrent dual-stack latency probing. Routes host traffic transparently through `singbox` while syncing `systemd-resolved` default routes.
* **Kernel WireGuard**: Powered by kernel `wireguard` interfaces with `nftables` + `ip rule` policy routing (MTU `1420`), supporting independent **Server mode** (`wg-server`, multi-client management & dual-stack subnet allocation) and **Client mode** (`wg-client`, global exit takeover, dual-stack endpoint failover & tunnel latency probing) concurrently.
* **Kernel Cloudflare WARP**: One-click free registration and token refresh with automatic `client_id` → `reserved` byte extraction (`nftables` for IPv4, `tc clsact` + `csum udp` for valid IPv6 UDP checksums). Supports independent **IPv4 / IPv6 / Dual-Stack** takeover, dual-stack endpoint fallback, and live `cdn-cgi/trace` verification.
* **Unlock & IP Purity Checks**: Concurrent dual-stack probing of 14 unlock targets (AI: ChatGPT / Claude / Gemini / Grok; Streaming: Netflix / Disney+ / YouTube Premium / Spotify; CDN: YouTube / Cloudflare / CloudFront / Fastly / Bunny / Gcore) plus built-in **IP Purity Check** (concurrent ProxyCheck.io / Scamalytics / ipquery.io risk scoring & classification), online updates, and clean uninstallation.


---


## Protocol Matrix


### Server Inbound Protocols


| Protocol | Supported Variants / Features | Transport | TLS / Security |
| :--- | :--- | :--- | :--- |
| **VLESS** | Reality (`xtls-rprx-vision`), TLS (`xtls-rprx-vision`), WS + TLS, gRPC + TLS | TCP | Auto-probes Reality target for TLS 1.3 / h2 / X25519; ACME for others |
| **Trojan** | TLS, WebSocket + TLS, gRPC + TLS | TCP | Automated ACME |
| **Hysteria2** | BBR (`conservative`/`standard`/`aggressive`) or Brutal bandwidth; Salamander / Gecko obfs (512–2048B); `nftables` port hopping | UDP | Automated ACME + ALPN `h3` |
| **TUIC** | v5, `bbr`/`cubic`/`new_reno` congestion control, `native` UDP relay | UDP | Automated ACME + ALPN `h3` |
| **Shadowsocks** | 2022 (`AES-128-GCM` / `AES-256-GCM` / `ChaCha20-Poly1305`) & classic AEAD, Multiplex enabled | TCP + UDP | Strict key length validation |
| **VMess** | TLS, WebSocket + TLS, gRPC + TLS, HTTP + TLS | TCP | Automated ACME |
| **AnyTLS** | Standard TLS + optional `client_metadata` | TCP | Automated ACME |
| **SOCKS5** | Username / password authentication | TCP | Auth credentials |
| **Snell** | v6, custom PSK (12–255 bytes), traffic shaping (`default` / `unshaped` / `unsafe-raw`) | TCP | Pre-Shared Key (PSK) |


### ACME Challenge Providers


| Method | Port Requirement | Use Case |
| :--- | :--- | :--- |
| **HTTP-01** | TCP `80` open | Recommended for quick single-domain issuance |
| **TLS-ALPN-01** | TCP `443` open | Recommended when port 80 is unavailable |
| **Cloudflare DNS** | None | Uses Cloudflare API Token (no public HTTP required) |
| **AliDNS** | None | Uses Aliyun AccessKeyId / AccessKeySecret |
| **ACME-DNS** | None | Uses self-hosted or third-party ACME-DNS credentials |


---


## Architecture & Security Highlights


```mermaid
flowchart LR
    subgraph DNS["Dual-Stack DoH Race (optimistic)"]
        direction TB
        B["dns-bootstrap<br/>(Deadlock Prevention)"] --> CF["Cloudflare DoH<br/>IPv4 / IPv6"]
        B --> GG["Google DoH<br/>IPv4 / IPv6"]
    end


    subgraph Core["sing-box + Kernel Routing Engine"]
        IN["Inbounds<br/>(VLESS / Hy2 / TUIC / SS)"]
        TUN["TUN Takeover (singbox)<br/>Bypass SSH"]
        R{"Routing<br/>Physical / Exit Stack"}
        IN --> R
        TUN --> R
        DNS -.-> R
    end


    subgraph Exit["Outbound Engines"]
        D["Direct"]
        P["External Peer"]
        WG["Kernel WireGuard<br/>(wg-server / wg-client)"]
        W["Kernel Cloudflare WARP<br/>(warp · v4 / v6 / Dual)"]
    end


    R --> D
    R --> P
    R --> WG
    R --> W
```


* **Native Dual-Stack & DoH Racing**: Uses `dns-bootstrap` to eliminate resolution deadlocks while racing Cloudflare and Google DoH over IPv4/IPv6 (`optimistic: true`, 3s timeout), cleanly decoupling the physical host stack from the proxy exit stack.
* **Zero-Downtime Domain Migration**: Switching domains spawns an isolated temporary `sing-box` instance to pre-issue and verify the new certificate (checking public/private key match and expiry) before atomically cutting over; failures roll back losslessly.
* **SSH Anti-Lockout Guard**: Enabling global TUN takeover automatically bypasses the active SSH client IP, local SSH listening ports, `sshd`/`dropbear` processes, and local interface addresses.
* **Atomic Transactions & Rollbacks**: Protected by `flock` config locking, `sing-box check` pre-validation, and atomic `0600` temp-file replacement. Service startup failures automatically restore the previous config and port-hopping rules.
* **Supply-Chain Integrity**: `sing-box` core downloads enforce GitHub Release **SHA-256** verification; manual in-menu script updates track the latest official GitHub Release with **Release Tag + Git Blob SHA-1 + `bash -n`** checks and explicit user confirmation.
* **Least Privilege & Zero Log Bloat**: `systemd` grants only required Capabilities with `NoNewPrivileges=true`. No persistent disk logs are written by the script; runtime logs are delegated to `systemd-journald` for automatic rotation.


---


## Operations & Layout


<details>
<summary><b>Expand: Full Interactive Menu Structure</b></summary>


```text
s Manager v26.12.16
├── 1. Server Management
│   ├── 1. Create Protocol (VLESS / Trojan / Hysteria2 / TUIC / Shadowsocks / VMess / AnyTLS / SOCKS5 / Snell)
│   ├── 2. Delete Protocol (optionally cleans domain & certs when no ACME nodes remain)
│   ├── 3. Modify Config (name / port / credentials / transport / CC / obfs / port hopping)
│   ├── 4. Server Info (listening status, dual-stack/domain URIs, cert expiry)
│   ├── 5. Change Domain (isolated pre-issuance + automatic rollback)
│   ├── 6. Restart Service
│   └── 7. Stop Service
├── 2. Client Management
│   ├── 1. Add Node (URI parser + anti-loopback + sing-box check)
│   ├── 2. Select Node (concurrent dual-stack latency probe, Enter to refresh + TUN takeover)
│   ├── 3. Delete Node (Enter to refresh latency)
│   ├── 4. Stop Proxy (restore direct)
│   └── 5. Client Status (active exit + dual-stack IP / Geo / ASN)
├── 3. WireGuard Management
│   ├── 1. Server Management (init / clients CRUD / port & tunnel IPs / toggle / status / delete)
│   ├── 2. Client Management (init / remote peer & tunnel IPs / toggle / latency & DNS status / delete)
│   └── 3. All Status (combined server & client overview)
├── 4. WARP Management
│   ├── 1. Fetch Exit IP (IPv4 / IPv6 / Dual-Stack)
│   ├── 2. View WARP Status
│   ├── 3. Enable / Disable WARP
│   └── 4. Delete Config (with remote deregistration)
└── 5. Status & Updates
    ├── 1. Unlock Check (Dual-stack AI / Streaming / Popular CDNs)
    ├── 2. IP Purity Check (ProxyCheck.io / Scamalytics / ipquery.io)
    ├── 3. Check Updates (sing-box core + s.sh script)
    └── 4. Uninstall (cleans service, kernel WG/WARP, rules, configs & optional apt packages)
```


</details>


<details>
<summary><b>Expand: Core Files &amp; Directory Layout</b></summary>


| Path | Purpose |
| :--- | :--- |
| `/root/s.sh` | Main script (`0700`) |
| `/usr/local/bin/s` | Global CLI symlink |
| `/usr/local/bin/sing-box` | sing-box core binary |
| `/etc/sing-box/config.json` | Generated runtime config (`0600`) |
| `/etc/sbm/nodes/*.json` | Server inbound node metadata |
| `/etc/sbm/peers/*.json` | Client outbound peer configs |
| `/etc/sbm/wg/server.json` | WireGuard server config & client list |
| `/etc/sbm/wg/client.json` | WireGuard client config |
| `/etc/sbm/warp/config.json` | Cloudflare WARP registration & runtime state |
| `/etc/sbm/acme/` | ACME certificate storage |
| `/etc/sbm/state.json` | Global exit state, domain, and ACME challenge settings |
| `/etc/sbm/apt_installed` | List of script-installed `apt` packages for clean removal |
| `/etc/systemd/system/sing-box.service` | systemd service unit (with `--wg-pre` / `--sync` Drop-in hooks) |


</details>


<details>
<summary><b>Expand: Viewing Logs &amp; Tuning journald Limits</b></summary>


Follow live `sing-box` logs:
```bash
journalctl -u sing-box -f --no-pager
```


Cap `systemd-journald` disk usage to `50M` / `7 days` on small-disk VPS instances:
```bash
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/size.conf <<'EOF'
[Journal]
SystemMaxUse=50M
MaxRetentionSec=7day
EOF
systemctl restart systemd-journald
```


</details>


> [!TIP]
> To completely remove the tool and all configurations, select **`5. Status & Updates` → `4. Uninstall`** from the menu. It stops the service, tears down kernel WireGuard/WARP interfaces, flushes `nftables`/`tc` rules, removes config directories, and prompts to remove script-installed dependencies.



## Architecture & Development

This project uses a **modular source, single-file distribution** layout: source logic is split across 18 layered modules under `src/[0-9][0-9]_*.sh` and deterministically assembled into the root `s.sh` via `./scripts/build.sh`, preserving 100% compatibility with one-line installation and single-file deployment. See [ARCHITECTURE.md](ARCHITECTURE.md) for the module map and [BOUNDARIES.md](BOUNDARIES.md) for non-negotiable network and syntax invariants.

```bash
make build   # Assemble src/*.sh into s.sh
make check   # Verify s.sh is in sync with src/*.sh (enforced by CI)
make test    # Run syntax checks, build-sync verification, and sandbox unit tests
```
