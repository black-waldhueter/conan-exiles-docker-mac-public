# Getting started — your own Conan Exiles server, step by step for beginners

This guide takes you from "I have nothing installed" to "I am playing on my own server" —
even if you have never used the Terminal before. Just follow the steps top to bottom.
Everything you type can be copied and pasted.

**You will need:** a Mac with an M1/M2/M3/M4 chip, an internet connection, and about
15 minutes. And the game **Conan Exiles Enhanced** — on the Mac that plays, not on the server.

**What you are building, in plain words:** a small program on this Mac (Docker) will run
the official Conan server inside a sealed container. Once started, it keeps running, updates
itself, and saves your progress automatically.

**Part 1 of this guide (Steps 1–6) gets you playing. Part 2 turns that into the
recommended long-term setup** — settings, safety, and the jobs that run by themselves.

---

# Part 1 — From zero to playing

## Before you start — 3 things to check

**1. Do you have Docker Desktop?**
Look at the top-right corner of your screen (menu bar): if you see a blue **whale icon**,
Docker is running — skip to *Step 3*.

**2. Are you on an Apple Silicon Mac?**
Click the Apple logo → "About This Mac" → "Chip" should say **Apple M1/M2/M3/M4**.

**3. Which "port" is what?**
Your server talks on port numbers (like apartment doors). You don't need to change any
of them — this guide sets everything up with the defaults (7777, 7778, 27016). Just know
these numbers for later, when friends want to connect.

## Step 1 — Install Docker Desktop (5 minutes)

**Only do this if you have no whale icon in the menu bar yet.**

1. Open your web browser and go to: **https://www.docker.com/products/docker-desktop/**
2. Click **"Download for Mac — Apple Silicon"** (a `.dmg` file downloads to your Downloads folder).
3. Open the downloaded `Docker.dmg` from the Downloads folder.
4. In the window that appears, **drag the whale icon onto the Applications folder** (arrow points at it).
5. Open **Applications** (Finder → left sidebar), double-click **Docker**. A window asks for
   permissions — click **Accept / Open** and type your Mac password if prompted (your typing is invisible — that's normal on a Mac).
6. When the whale icon appears in the menu bar, Docker is ready.

**Now the important setting — don't skip this:**
7. Right-click the whale icon → **Settings** (gear).
8. Go to **General** → scroll down → tick **"Use Rosetta for x86/amd64 emulation on Apple Silicon"**.
9. Click **"Apply & restart"** and wait until the whale returns.

> Why: our server program is written for a different processor type. Rosetta is the
> built-in translation tool that lets your Mac run it anyway. Without this switch, the
> server cannot start.

## Step 2 — Open the Terminal

**What is the Terminal?** A window where you give the Mac direct text commands. You will
not type much yourself — you'll copy & paste.

1. Press **⌘ + Space** (opens Spotlight — a search bar in the middle of the screen).
2. Type `Terminal` and press **Enter**.
3. A window opens with a mostly empty screen and a line ending in `$` or `%`.

**How to use it:** whatever looks like a grey/dark code block in this guide is a
**command box**: copy the whole box, click into the Terminal, paste with **⌘ + V**,
press **Enter**. Sometimes you paste several lines at once — the Terminal will run
them one after another.

> Tip: if a command runs and nothing seems to happen for a minute — that's normal.
> Waiting is part of computing. The next step tells you what to expect.

## Step 3 — Download the server project (1 minute)

Copy this whole box, paste it into the Terminal, press **Enter**:

```bash
sudo mkdir -p /Users/Shared/Docker && sudo chown $(whoami) /Users/Shared/Docker
cd /Users/Shared/Docker
git clone https://github.com/black-waldhueter/conan-exiles-docker-mac-public.git
cd conan-exiles-docker-mac-public
cp .env.example .env
```

**What you will see:**
- After the first line: `Password:` — type your **Mac password** (invisible typing, then Enter).
- Then some "clone" output scrolling by, ending with something like `Receiving objects: 100%`.

**In plain words:** this creates a folder `/Users/Shared/Docker`, downloads our entire
server project into it, opens that folder, and prepares a configuration file called
`.env` for you.

**Check it worked:** run

```bash
ls
```

You should see names like `run.sh`, `README.md`, `.env`. If yes — perfect, continue.

**If you see an error instead:** most likely one of these —
- `git: command not found` → a popup offered to install developer tools; accept, wait, then paste the block again.
- `Password is incorrect` → try once more; Mac passwords are case-sensitive.

## Step 4 — Give your server a name and a password (2 minutes)

1. Copy this, paste it, press **Enter**:

```bash
nano .env
```

The screen changes into a simple text editor (a blue bar on the bottom).

- **Move** with the arrow keys (the mouse doesn't work here).
- Find the two lines near the top that say:

```
CONAN_SERVER_NAME=
CONAN_SERVER_PASSWORD=
```

- Type your server name after `CONAN_SERVER_NAME=` — e.g. `CONAN_SERVER_NAME=Peters Fun Server`.
- Type a password after `CONAN_SERVER_PASSWORD=` — make it something you'll remember,
  players must enter it to join.
- Ignore everything else in the file for now (Part 2 fills in the favourites).

**Save:** press **Ctrl + O**, then **Enter**. **Leave the editor:** press **Ctrl + X**.

(German keyboard: `o` is O, `x` is X — the Ctrl key, not ⌘.)

> In plain words: this file is your server's "settings card": name, password, how many
> players may join, how fast the world plays. Every empty = sensible default.

## Step 5 — Start your server (5–10 minutes)

Copy this box, paste, **Enter**:

```bash
./run.sh schedule
./run.sh build
```

**What you will see:** a flood of technical text scrolling by (blue, green, white lines).
Do not read it — this is the server being built from parts. It takes **2–5 minutes**.
The last line should end with something green/white and no red `ERROR`.

Copy the next box, paste, **Enter**:

```bash
./run.sh up
```

**What you will see:** a **download progress bar** — the game server itself (~2 GB) is
being downloaded. This takes as long as your internet: **3–10 minutes**.

Then copy this, paste, **Enter**:

```bash
./run.sh logs
```

**How you know it worked:** scroll to the bottom. Look for a line like:

```
LogNet: Name:GameNetDriver Def:GameNetDriver IpNetDriver ... IpNetDriver listening on port 7777
```

There it is — your server is listening and waiting for players. 🎉

Leave the log view with **Ctrl + C** (that only detaches the viewer — the server keeps running).

## Step 6 — Play

**On this same Mac:**
Start the game **Conan Exiles Enhanced** → in the main menu open the
**server browser → Direct Connect** → type `localhost:7777` → enter your Step-4 password → join.

**With friends (same WLAN/home network):**
1. They need the game + your password.
2. You need **your Mac's network address**: open a second Terminal window (`⌘ + Space` → `Terminal`),
   paste:

```bash
ipconfig getifaddr en0
```

A short address appears, e.g. `192.168.178.20`. Friends type **that address + `:7777`**
in the Direct Connect window (e.g. `192.168.178.20:7777`).

**With friends (outside your network):**
This needs your **public internet address** and two small settings in your router
("port forwarding" for the numbers 7777 and 7778, type UDP). Every router does this a
little differently — search for "Portfreigabe" + your router's brand name. In the game,
friends type your public address + `:7777`.

---

# Part 2 — Recommended setup (what we run in production)

Part 1 got you a working out-of-the-box server. This part makes it the setup we trust:
safe folder, synced worlds, verified boot, automatic backups — and how to change
game rules when you feel like it.

## Step 7 — Move the worlds to a synced folder (why + how)

Out of the box, worlds are saved inside the project folder (`data/saves`). That works,
but it has a weakness: if the machine dies, the worlds are only as safe as this disk.

**Recommended:** keep the worlds in a folder your Mac syncs (iCloud, or any backup tool
you use). The setup wizard does this for you:

```bash
./run.sh setup
```

- `[1]` default: `~/Documents/Docker/Dedicated Server/ConanExiles_<SERVERNAME>` —
  iCloud-synced, which is exactly why "your worlds are safe" holds.
- `[2]` custom path — if your sync lives somewhere else.
- `[3]` project-internal — no sync (only if you know you have another backup).

Pick one. The wizard updates `.env` (`SAVES_DIR=…`) and creates the folder. A restart
(`./run.sh down && ./run.sh up`) moves the running server onto the new location.

> Why `/Users/Shared/Docker` for the project but Documents for the worlds?
> The project folder should stay OUT of `~/Documents` (macOS protects it — scheduled
> jobs fail there). World data in Documents is fine and gets the iCloud bonus.

## Step 8 — The settings card, full version

In Part 1 you set two fields. Here is the full recommended card (edit `.env` with
`nano .env`, save with `Ctrl + O` + Enter, leave with `Ctrl + X`):

| Key | Recommended | In plain words |
|---|---|---|
| `CONAN_SERVER_NAME` | your realm name | what players see when joining |
| `CONAN_SERVER_PASSWORD` | a password | keeps strangers off |
| `CONAN_ADMIN_PASSWORD` | a password | your in-game admin access |
| `CONAN_MAX_PLAYERS` | e.g. `10` | how many may join at once |
| `UPDATE_CHECK_HOURS` | `1` | hourly update check; restarts only if Funcom shipped something |
| `MEMORY_LIMIT=16G` + `MEMORY_RESERVATION=4G` | defaults | both world regions want room |
| `SAVES_DIR` | filled by the wizard | where the worlds live |

## Step 9 — Verify your server, like we do

Run:

```bash
./run.sh logs
```

and scroll until you find these four lines (in this order):

```
DepotDownloader OK (… for depot 443032)
LogOnline: STEAM: [AppId: 440900] Game Server API initialized 1
LogNet: Name:GameNetDriver Def:GameNetDriver IpNetDriver … IpNetDriver listening on port 7777
LogWorld: Bringing World … up for play
```

All four = download works, Steam connection works, the world is listening, players can
log in. Then do the **join test** from another device (Step 6) — that's the full circle.

## Step 10 — Custom game rules (harvest, XP, damage…)

1. Copy the example into your own rules file:

```bash
cp settings-override.example data/server-files/settings-override.ini
```

2. Open it: `nano data/server-files/settings-override.ini`. There is a line like:

```
;   HarvestAmountMultiplier=1.0
```

Remove the leading `;` and change the number, e.g. `HarvestAmountMultiplier=2.0`.
(Names for every possible rule: let the server boot once, then open
`data/server-files/ConanSandbox/Saved/Config/LinuxServer/ServerSettings.ini` —
it lists all valid keys with their current values. Copy the ones you like.)

3. Save, leave, restart:

```bash
./run.sh restart
```

Your rules are applied automatically on every start — even after the server rewrites
its own settings. Check `./run.sh settings` anytime to see your current override.

## What runs automatically now

| Every hour | Every night 04:30 | Every night 05:30 |
|---|---|---|
| Checks if Funcom released an update. If yes: updates and restarts. If no: does nothing. | Saves your world, then restarts the server to keep it fresh. | Makes a backup copy of your world. Old backups are cleaned up automatically. |

**Backups live here:** the project folder, subfolder `backups/` — the last
`BACKUP_KEEP=10` are kept, older ones are pruned automatically.

## Uninstall (clean, if you ever need it)

```bash
./run.sh uninstall    # removes the automatic jobs, stops the container
```

The worlds live in `SAVES_DIR` (Step 7) — delete it only if you are truly done.

## If something goes wrong

| What you see | What to do |
|---|---|
| `docker: command not found` | Docker Desktop is not running — click the whale icon first. |
| `port is already allocated` | The server is probably already on — try Direct Connect first. |
| Nothing happens for 5+ minutes during download | Your internet is slow — wait; it's a ~2 GB payload. |
| Friends can connect but you can't reach the server from outside | Router port forwarding (7777/78 UDP) — see Step 6. |
| Any red `ERROR` you don't understand | Copy the last 10 lines of `./run.sh logs` and open a ticket on the project's GitHub page. |

Have fun in the Exiled Lands. 🏜️
