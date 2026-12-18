# Installation & Recommended Setup (Conan Exiles Enhanced, Apple Silicon/Docker Desktop)

A complete first-install walkthrough based on a validated live setup. Estimated time: 10–15 minutes plus the 2 GB payload download.

---

## 1. Prerequisites

1. **macOS 13+ on Apple Silicon** (M1/M2/M3/M4).
2. **Docker Desktop** installed and running. In *Settings → General* also enable **"Use Rosetta for x86/amd64 emulation on Apple Silicon"** (required — the server is a `linux/amd64` image).
3. **Steam client with Conan Exiles Enhanced installed** is *not* required on the server machine, but every player needs the **Enhanced client** (Steam App 440900). Isle of Siptah requires the DLC per player.
4. A folder location for the game project. Recommended: **`/Users/Shared/Docker/`** (TCC-free — launchd agents and Docker never quarrel with it; `~/Documents` is TCC-protected and will break the scheduled jobs). Cloning into `~/Documents` works for the first `up`, but move the project if you plan to use the automation.

```bash
sudo mkdir -p /Users/Shared/Docker && sudo chown $(whoami) /Users/Shared/Docker
cd /Users/Shared/Docker
git clone https://github.com/black-waldhueter/conan-exiles-docker-mac-public.git
cd conan-exiles-docker-mac-public
```

## 2. Configure `.env`

```bash
cp .env.example .env
nano .env
```

Recommended minimum:

| Key | Value | Why |
|---|---|---|
| `CONAN_SERVER_NAME` | your server name | shows in the browser/direct-connect |
| `CONAN_SERVER_PASSWORD` | a password | keeps the server from being joined by strangers |
| `CONAN_ADMIN_PASSWORD` | a password | in-game admin panel (`CONAN_ADMIN_PASSWORD`) |
| `CONAN_MAX_PLAYERS` | e.g. `10` | slot limit |
| `QUERY_PORT` | `27015` | Steam query |
| `UPDATE_CHECK_HOURS` | `1` | hourly check-first update check |
| `SAVES_DIR` | see step 3 | where the worlds live |
| `MEMORY_LIMIT` / `MEMORY_RESERVATION` | `16G` / `4G` (or defaults from compose) | both world regions are loaded |
| `CONAN_RCON_ENABLED` | leave unset | RCON off = one less TCP port to protect |

Leave empty what you don't want to override — empty values fall back to the compose defaults (ports 7777/7778/27015, `TZ` from the system).

## 3. Choose the saves location (`./run.sh setup` wizard)

```bash
./run.sh setup
```

The wizard asks where the **world data** should live:

- `[1]` default: `~/Documents/Docker/Dedicated Server/ConanExiles_<SERVERNAME>` — iCloud-synced, so the worlds are backed up online automatically.
- `[2]` custom path — e.g. a folder inside your synced iCloud Documents directory (recommended: keep saves on a synced/backed-up location).
- `[3]` project-internal (`data/saves`) — no sync.

**Recommended:** option `[2]` with a path in your synced iCloud Documents area. iCloud gives you off-site backups for free and lets you manage retention yourself. Do not point into the cloned repo folder.

## 4. Install the automation and start

```bash
./run.sh schedule    # launchd agents: hourly update check, daily 04:30 restart, daily 05:30 backup
./run.sh build       # builds the linux/amd64 image (first run takes a few minutes)
./run.sh up          # pulls the ~2 GB server payload on first start
./run.sh logs        # follow the runtime log (Ctrl+C detaches; server keeps running)
```

## 5. Verify your install (the four green lines)

Open `./logs/` / `./run.sh status`. A healthy first boot shows in the runtime log:

```
DepotDownloader OK (… for depot 443032)
Steamworks SDK verknüpft: …/linux64/steamclient.so -> …/steamclient.so (AppId 440900)
LogOnline: STEAM: [AppId: 440900] Game Server API initialized 1
LogNet: Name:GameNetDriver Def:GameNetDriver IpNetDriver … IpNetDriver listening on port 7777
LogWorld: Bringing World /Game/Maps/ConanSandbox/ConanSandbox.ConanSandbox up for play
```

Then test from a player machine (same LAN): in-game → *Server Browser → Direct Connect* → `<host-ip>:7777`.

## 6. Game settings you actually care about

Copy `settings-override.example` to **`settings-override.ini`** in the project folder and put your `[ServerSettings]` values there. It is applied automatically on **every** start (the server's own shutdown-writes lose against it). The safest way to find the exact keys: let the server boot once and open `data/server-files/ConanSandbox/Saved/Config/LinuxServer/ServerSettings.ini` — it contains every valid key with its current value. `./run.sh settings` shows the current override.

## 7. What runs automatically from here on

| Job | When | What |
|---|---|---|
| Update check | hourly | probe → payload refresh → **restart only if Funcom shipped a new build** |
| Backup | daily 05:30 | world checkpoint into `backups/`, oldest pruned beyond `BACKUP_KEEP` |
| Restart | daily 04:30 | snapshot → stop → start (memory hygiene) |

Updates to this repo are a plain `git pull + ./run.sh build` (only when the Dockerfile/scripts change; payload updates are pulled automatically).

## 8. Uninstall (clean)

```bash
./run.sh uninstall    # removes launchd agents, stops container
git rm -rf . && rm -rf data logs backups backups  # optional, keeps saves if you chose SAVES_DIR outside
```

Keep `${SAVES_DIR}` — it contains your worlds.

---

## Troubleshooting quick links

- Server not in the browser / registration → README *Troubleshooting* section (Steam bootstrap + Funcom FLS note)
- `Failed to listen` → ensure `bUseSteamNetworking=false` and the IpNetDriver override are in the generated Engine.ini (the shipped `start.sh` sets both)
- TCC/launchd errors → move the project to `/Users/Shared/Docker/`
