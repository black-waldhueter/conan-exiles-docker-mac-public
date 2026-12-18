# Quickstart: from zero to a running server in ~10 minutes

Copy-paste only. No decisions, no questions — every command works as-is on a Mac with Apple Silicon.

**You need:** a Mac (M1/M2/M3/M4) with **Docker Desktop** installed. That's it.

---

## Step 1 — Install Docker Desktop (skip if already installed)

1. Download: https://www.docker.com/products/docker-desktop/ (choose "Mac with Apple chip")
2. Open it once (drag to Applications, start it, accept the default dialogs).
3. In Docker Desktop: **⚙ Settings → General → enable "Use Rosetta for x86/amd64 emulation on Apple Silicon" → Apply & restart**.
4. Keep Docker Desktop running (a whale icon in the menu bar).

## Step 2 — Open the Terminal

Spotlight (`⌘ + Space`), type `Terminal`, press Enter.

## Step 3 — Get the project (copy & paste, then Enter)

```bash
sudo mkdir -p /Users/Shared/Docker && sudo chown $(whoami) /Users/Shared/Docker
cd /Users/Shared/Docker
git clone https://github.com/black-waldhueter/conan-exiles-docker-mac-public.git
cd conan-exiles-docker-mac-public
cp .env.example .env
```

(Paste the whole block at once; `sudo` asks for your Mac password — typing appears invisible, that's normal.)

## Step 4 — Set your server name + password

```bash
nano .env
```

Find/edit these two lines (navigate with arrow keys):

```
CONAN_SERVER_NAME=My Conan Server
CONAN_SERVER_PASSWORD=choose-a-password
```

Save and exit: `Ctrl+O`, `Enter`, `Ctrl+X`.

> These are the two fields that matter — everything else out of the box.

## Step 5 — Start everything

```bash
./run.sh schedule   # installs the automatic jobs (updates, backups, restarts)
./run.sh build      # builds the container image (2–5 min)
./run.sh up         # downloads the server payload (~2 GB) and boots it
```

First boot downloads ~2 GB — grab a coffee. Then:

```bash
./run.sh logs
```

You're done when you see this line (Ctrl+C leaves the server running):

```
LogNet: Name:GameNetDriver Def:GameNetDriver IpNetDriver ... listening on port 7777
```

## Step 6 — Play

**On the same Mac:** start the game (Conan Exiles Enhanced) → Server Browser → **Direct Connect** → `localhost:7777` → enter your password.

**With friends:** they run Direct Connect with **your Mac's IP** + `:7777`. Find it on the host Mac:

```bash
ipconfig getifaddr en0
```

Friends outside your WLAN need your **public IP** (ask an IP-checker website on the Mac) — and both ports `7777/udp` and `7778/udp` forwarded to this Mac in your router. Your Steam query/listing runs on `27015/udp`.

---

## What runs automatically now

| Job | When |
|---|---|
| Update check | hourly — applies Funcom updates, restarts only if a new build exists |
| World backup | daily 05:30, kept in the project folder (`backups/`) |
| Server restart | daily 04:30 |

## Everyday commands

```bash
./run.sh logs          # watch the server console
./run.sh down          # stop the server
./run.sh up            # start it again
./run.sh backups       # list your world backups
./run.sh settings      # show/prepare custom game settings (harvest rates etc.)
```

Want your worlds to live in an iCloud-synced folder (free off-site backup)? Run `./run.sh setup` afterwards — it asks where to store them and keeps the running server as-is. Details in **[INSTALL.md](INSTALL.md)**.

Troubleshooting (server not listed, Steam errors, TCC warnings): **[README → Troubleshooting](https://github.com/black-waldhueter/conan-exiles-docker-mac-public#troubleshooting)**.
