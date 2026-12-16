# Architecture

`S-Singbox-Manager` uses a **modular source, single-file distribution** architecture:

- **Development**: Logic is separated by architectural layer into 18 cohesive Bash modules under `src/[0-9][0-9]_*.sh`, following a uniform `<NN>_<domain>[_<layer>].sh` naming convention and standardized module header blocks.
- **Distribution**: `./scripts/build.sh` deterministically assembles `src/*.sh` into the root `s.sh`, keeping `curl ... | bash` one-line installation and the in-script self-updater (`run_update`, which checks GitHub blob SHA and parses `^SCRIPT_VERSION="..."`) 100% compatible.

## Module Map (18 Modules)

| Module | Layer | Responsibility |
| --- | --- | --- |
| `src/00_constants.sh` | Constants | Global defaults, system paths, `SCRIPT_VERSION`, and upstream DNS/WG/WARP constants. |
| `src/10_runtime.sh` | Foundation | Exit/PID cleanup traps (`cleanup_on_exit`), interactive UI & prompt helpers, string/URI/IP utilities, JSON helpers, and transactional `state.json` store. |
| `src/20_network.sh` | Network | Interface & IPv4/IPv6 stack detection (`NET_*` cache), address resolution, `systemd-resolved` DNS route sync, port/range validation, and port-hopping rules. |
| `src/30_acme.sh` | TLS / ACME | Domain validation, shared ACME challenge selector (`prompt_acme_challenge`), and `acme.sh` certificate lifecycle. |
| `src/40_singbox_compiler.sh` | Config Compiler | Pure declarative `sing-box` JSON compiler (`config_build_inbounds`, `config_build_exit`, `config_build_tun_inbounds`, `config_build_rules`, `config_build_dns`, `build_config`). |
| `src/41_singbox_service.sh` | Service Runtime | `sing-box` binary installer/updater, systemd unit & drop-in management, transactional `apply_config` and `_apply_rollback`. |
| `src/50_uri_codec.sh` | URI Codec | Protocol share-URI renderer (`render_share_uri`, `build_uri`) and inbound/outbound URI parser (`parse_uri`, `uri_to_outbound`). |
| `src/60_server_store.sh` | Server Store | Server node metadata (`server_node_meta`), storage, CRUD & domain-change transactions, rollback, and UUID/Shadowsocks validators. |
| `src/61_server_builders.sh` | Server Builders | Protocol generators (VLESS Reality/TLS/WS/gRPC, Trojan, VMess, Shadowsocks, Hysteria2, TUIC, AnyTLS, SOCKS, Snell). |
| `src/62_server_menus.sh` | Server UI | Interactive node creation, editing (`protocol_edit_*`), info display, domain switching, and server management menus. |
| `src/70_client.sh` | Client Domain | Client outbound peer store, latency/exit-IP checks, and client menus. |
| `src/80_wg_kernel.sh` | WG Kernel | Kernel WireGuard interface management (`wg_kernel_sync_ifaces`), endpoint failover, and Linux policy-routing / fwmark engine (`wg_kernel_sync_routing`). |
| `src/81_wg_store.sh` | WG Store | WireGuard config store, keypair/IP validation, file transaction helper, and status views. |
| `src/82_wg_menus.sh` | WG UI | WireGuard server/client interactive initialization, peer CRUD, editing, toggling, deletion, and menus. |
| `src/85_warp.sh` | WARP Domain | Cloudflare WARP API client, account registration/rollback, transport/tunnel selection, connectivity trace, and menu. |
| `src/90_diag_unlock.sh` | Diagnostics | Streaming, AI, and CDN unlock probe engine and `menu_unlock`. |
| `src/91_diag_purity.sh` | Diagnostics | IP purity and risk inspection engine and `menu_purity`. |
| `src/99_main.sh` | Entrypoint | Git blob SHA calculation, GitHub API curl wrapper, `run_update`, `run_uninstall`, status dashboard, `bootstrap`, and CLI flag dispatch. |

## Core Execution Pipeline

All configuration mutations follow a declarative, rollback-safe pipeline:

1. **Snapshot**: Capture current `state.json` (and relevant node/peer/cert state).
2. **Mutate**: Update `state.json` or domain JSON files under `/etc/sbm/`.
3. **Compile (`src/40_singbox_compiler.sh`)**: Purely derive `/etc/sing-box/config.json` from on-disk state (`inbounds` + `outbounds` + `route` + `dns`).
4. **Validate & Apply (`src/41_singbox_service.sh`)**: Validate via `sing-box check`, reload/restart `sing-box.service`, sync kernel routes/hopping rules; on any failure, invoke `_apply_rollback` to restore previous state cleanly.

## Extending Features

- **Adding DNS Management**: Store preferences in `state.json`, update `config_build_dns()` in `src/40_singbox_compiler.sh` (preserving `"dns-direct"` and `"dns-bootstrap"` tags), add menu entries, and call `apply_config`.
- **Adding a New Protocol**: Add its builder in `src/61_server_builders.sh`, URI codec in `src/50_uri_codec.sh`, and menu entry in `src/62_server_menus.sh`.
- **Verification**: Add a unit test in `scripts/test.sh` and run `make all`.

## Build & Verification

```bash
make build   # Assemble src/*.sh -> s.sh
make check   # Verify s.sh matches src/*.sh (enforced in CI)
make test    # Run syntax, header/boundary, contract, sync, and unit tests
make lint    # Run ShellCheck on scripts/*.sh (warning) and s.sh (error)
make all     # Run build, check, and test
```
