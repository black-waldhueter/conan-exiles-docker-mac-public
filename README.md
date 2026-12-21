# Conan Exiles Enhanced Dedicated Server (native Linux, Apple Silicon)

A community Docker setup to run the **native Linux Conan Exiles Enhanced Dedicated Server** on Apple Silicon (M1–M4) via `linux/amd64` emulation — one container, framework-driven, no Wine.

Built and validated on the same stack that hosts our live server.

---

## Important Disclaimer

- This project does **not** include or redistribute proprietary game binaries.
- You must own the relevant Steam content and comply with Valve/Funcom terms.
- This is a community setup and comes **without warranty**.

---

## Why this project exists

Since **Conan Exiles Enhanced** (May 2026, UE5) Funcom ships a **native x86_64 Linux dedicated server** (Steam AppID **443030**, Linux depot **443032**) — no Wine needed. This repo wraps it for Docker Desktop on macOS:

- `linux/amd64` runtime container (Debian + .NET 8 + DepotDownloader + config bootstrap)
- DepotDownloader pull of the Linux dedicated depot with `-validate` (all Linux depots)
- Framework-driven operation: `run.sh` + `game.conf` profile + hourly **check-first update checks** (restart only when the Steam manifest changed), daily 04:30 restart, daily 05:30 backups with retention cleanup
- **Steamworks SDK handling built in**: `steamclient.so` from the depot → `~/.steam/sdk64`, `steam_appid.txt` = 440900 (client app), `SteamAppId`/`SteamGameId` exported — this is what the FLS server-browser registration path requires
- Classic `IpNetDriver` forced via Engine.ini (`bUseSteamNetworking=false` + `NetDriverDefinitions`) — the SteamSockets socket subsystem breaks UDP binding in containers (`InitBindSockets` → `Failed to listen`)

Server browser note: after the 10 Dec 2026 FLS backend migration, registration briefly failed for native Linux dedicated servers (see Troubleshooting). This setup carries the required Steamworks bootstrap and a **verified working internet listing** (public server reachable and listed again, Dec 2026).

## Requirements

- macOS on Apple Silicon (Mac mini / MacBook / Mac Studio)
- Docker Desktop with **Rosetta for x86/amd64 emulation** enabled
- Project folder outside `~/Documents` (TCC-protected) — e.g. `/Users/Shared/Docker/…`

## Quick start

**Beginner walkthrough — every click explained**: **[QUICKSTART.md](QUICKSTART.md)** — from a plain Mac to a running server and the full recommended setup, no prior knowledge needed.

```bash
cp .env.example .env     # edit: server name, ports, SAVES_DIR, passwords
./run.sh schedule        # install launchd agents (backup / restart / hourly update check)
./run.sh build
./run.sh up
./run.sh logs
```

First start downloads the server payload (~2 GB) into `./data/server-files`.

## Ports

| Port | Purpose | Config |
|---|---|---|
| 7777/udp | Game | `GAME_PORT` |
| 7778/udp | Pinger (game port + 1, host mapping fixed) | — |
| 27016/udp | Steam query / server list (27015 is reserved for Steamworks itself) | `QUERY_PORT` |
| 25575/tcp | RCON (off by default, `CONAN_RCON_ENABLED=true`) | `RCON_PORT` |

TCP 7777 (EGS-client mod download) is intentionally not mapped.

## Maps (Enhanced "merged worlds")

Exiled Lands and Isle of Siptah are **regions of one shared world** — both load in the standard save, same characters, in-game travel via the NPC "Adherents of the Outer Dark" (official Funcom FAQ; players teleporting between lands without restart). Isle of Siptah access requires the DLC per player.

- A Siptah-only server is officially not possible.
- To save RAM you can unload Siptah via Engine.ini `[Regions] ExcludedRegions=IsleOfSiptah` (official server docs). Default: both regions active.

## Automation (macOS LaunchAgents, gui domain)

Installed by `./run.sh schedule`:

| Job | Label | Schedule |
|---|---|---|
| Backup | `com.waldhueter.conanexiles.backup` | daily 05:30 (`BACKUP_HOUR/MINUTE` in `game.conf`), retention cleanup (`BACKUP_KEEP`) |
| Restart | `com.waldhueter.conanexiles.restart` | daily 04:30 (snapshot → stop → start) |
| Update check | `com.waldhueter.conanexiles.update` | hourly (`UPDATE_CHECK_HOURS=1`), check-first — restart only on manifest change |

Status/logs: `./run.sh schedule-status`, job transcripts in `./logs/`.

## Commands (`run.sh`)

```bash
./run.sh setup|build|up|down|logs|status
./run.sh update            # check + apply update (restart only if changed)
./run.sh check-update      # manifest probe only
./run.sh checkpoint|backups|restore
./run.sh schedule|unschedule|schedule-status|schedule-run
./run.sh uninstall|purge-saves|test
```

## Data and persistence

- `./data/server-files/` — game install + `ConanSandbox/Saved` (save DB `game_0.db`, server INIs under `Saved/Config/LinuxServer`)
- `${SAVES_DIR}` — world saves location (point it at a synced/backed-up path)
- `templates/` — INI seeds (used only when the config file is missing; every start re-applies `.env` overrides)

## Game settings (ServerSettings.ini)

Three ways to set your preferred values:

1. **User override (recommended):** copy `settings-override.example` to
   `settings-override.ini` in the project folder. Format: plain ini sections
   (`[ServerSettings]` + `key=value`). Applied automatically on **every start** —
   even after the server writes its own changes back on shutdown.
   `./run.sh settings` shows the path and current content; the runtime log
   confirms application (`Settings-Override angewendet: N Eintraege`).
2. **Direct edit** of `data/server-files/ConanSandbox/Saved/Config/LinuxServer/ServerSettings.ini`.
   Note: the server rewrites this file on shutdown — an override (option 1) wins
   again on the next start.
3. **In-game admin panel:** with `CONAN_ADMIN_PASSWORD` set in `.env`, rule the
   server from inside the game (the panel persists into the same ServerSettings.ini).

The safest way to get the exact keys: let the server start once and open the
generated `ServerSettings.ini` — it contains every valid key with its current
value. Copy the lines you want into the override. Frequently used keys ship
pre-commented in `settings-override.example`.

## Docker Hub## Docker Hub

`.github/workflows/dockerhub.yml` builds and pushes the runtime image on `v*` tags or manual dispatch:

- `black-waldhueter/conan-exiles-dedicated-mac-server:<tag>` / `:latest`

Requires repo secrets `DOCKERHUB_USERNAME` + `DOCKERHUB_TOKEN`.

## Troubleshooting

### Server not listed in the server browser

**Current status (Dec 2026):** the in-game serverlist registration for native Linux
dedicated servers is **broken platform-side by Funcom's Dec-10 FLS backend migration** —
server configurations do not fix it. The symptom matches the community reports in
“[Linux Dedicated Server | Server not listed since ~Dec 10](https://forums.funcom.com/t/linux-dedicated-server-server-not-listed-since-dec-10/304865)”:

```
LogGameSession: Warning: Autologin attempt failed, unable to register server!
```

The FLS backend host (`exiles-fls-live.azurewebsites.net`) is up, but its
`/api/GetActiveEvents` endpoint answers **HTTP 404** (measured 18 Dec 2026) — the same
endpoint connection failure reported by other admins on 12 Dec (see
[forum thread 304767](https://forums.funcom.com/t/dedicated-server-fails-to-connect-to-exiles-fls-live-azurewebsites-net-api-getactiveevents/304767)).
Even rolling the dedicated server back to the **pre-10 Dec depot manifest** (the build
Funcom's own official servers were moved to) does not restore the listing — verified.

**What still works:** players join via **Direct Connect (IP:7777)** — the server runs,
carries mods and accepts players; only the browser listing is affected.

**How to watch for the fix:** the runtime log is the source of truth — once Funcom
ships the fix, the `Autologin attempt failed` line disappears and the server appears in
the in-game browser again. Automated parts (update checks, backups) keep running either
way. Please also
[report to Funcom support/helpshift](https://funcom.helpshift.com/) — more reports help
prioritizing the fix.
### Steamworks SDK not loading
The container needs `steamclient.so` under `~/.steam/sdk64` and an app id initialization. This is automated in `scripts/start.sh` (depot payload → symlink; fallback: Steamworks SDK redistributable, App 1007). Check the runtime log for `STEAM: [AppId: 440900] Game Server API initialized`.

### SteamSockets bind failures (`InitBindSockets` / `Failed to listen`)
Keep `bUseSteamNetworking=false` and the `NetDriverDefinitions` override in the generated Engine.ini — the shipped `start.sh` manages both.

### Wine prefix / wineserver errors
Native Linux server — those errors indicate a wrong binary (legacy Wine stack). Ensure the deployment pulls with `-os linux`.

---

## Acknowledgements

This project does not invent its building blocks:

| Component | Role | Link |
|---|---|---|
| **Conan Exiles Enhanced** | game & server payload (native Linux dedicated server) | https://conanexiles.com · [Funcom](https://www.funcom.com/) |
| **Steam / Steamworks** | Steam SDK runtime required by the server (`steamclient.so`) | https://store.steampowered.com · Steamworks SDK Redistributable (App 1007) |
| **DepotDownloader (SteamRE)** | payload download/update without a full Steam client | https://github.com/SteamRE/DepotDownloader |
| **Debian** | base image (`bookworm-slim`) | https://www.debian.org |
| **Docker Desktop + Rosetta** | x86/amd64 emulation on Apple Silicon | https://docs.docker.com/desktop/apple-silicon/ |

No proprietary game binaries are distributed in this repository — the payload is fetched via DepotDownloader with your own Steam entitlements.

### Development notes

This project was developed with a mix of manual engineering and **AI-assisted implementation/debugging**.

If you fork it, please keep this note (or an equivalent attribution) so users understand the development process and validation context.
