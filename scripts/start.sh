#!/bin/bash
# Author:  Waldhüter (github.com/black-waldhueter)
# Project: conan-exiles-docker-mac-public
# License: see LICENSE
#
# =============================================================================
# Conan Exiles Dedicated Server — native Linux entrypoint (Enhanced, UE5)
# =============================================================================
# Proven chain from the Enshrouded stack, native variant:
# DepotDownloader (Linux depot 443032, -validate) -> binary proof ->
# INI config seed + env overrides -> server start (no Wine/xvfb needed).
# start.sh mounted as a :ro volume — fixes take effect after 'up' WITHOUT rebuild.
# Loud errors, exit codes read, manifest proof into the log.
# =============================================================================
set -euo pipefail

SERVER_DIR="/mnt/conan/server"
APPID="${STEAM_APPID:-443030}"
DEPOT_ID="${CONAN_DEPOT:-443032}"
DD_DIR="${SERVER_DIR}/.DepotDownloader"
DD_LOG="${DD_DIR}/last-run.log"

cat /branding 2>/dev/null || true
cd "${SERVER_DIR}"

# --- Runtime log: everything ALSO into the mounted server directory (diagnosis
# from the Mac without docker logs — proven pattern) ---
RUNTIME_LOG="${SERVER_DIR}/conan_container_runtime.log"
rt_log() { echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $1" | tee -a "${RUNTIME_LOG}"; }


if [ -f "${RUNTIME_LOG}" ] && [ "$(stat -c%s "${RUNTIME_LOG}" 2>/dev/null || echo 0)" -gt 52428800 ]; then
    mv -f "${RUNTIME_LOG}" "${RUNTIME_LOG}.old" 2>/dev/null || true
fi

mkdir -p "${DD_DIR}" "${SERVER_DIR}/logs" \
         "${SERVER_DIR}/ConanSandbox/Saved/Config/LinuxServer" \
         "${SERVER_DIR}/ConanSandbox/Saved/Logs" \
         "${SERVER_DIR}/ConanSandbox/Mods"

# --- INI handling: seed only if the file is missing, then targeted env overrides
# (the server writes its own state back at shutdown — we override only KEYs
# we deliberately control; behavior analogous to the Enshrouded jq overrides) ---
ini_upsert() {
    # $1 file, $2 section, $3 key, $4 value
    python3 - "$1" "$2" "$3" "$4" <<'PY'
import sys, re, pathlib
sec, key, val = sys.argv[2], sys.argv[3], sys.argv[4]
# Injection guard: a line break in any part would smuggle extra lines into the INI.
for part in (sec, key, val):
    if '\n' in part or '\r' in part:
        sys.exit("Value contains a line break - rejected")
p = pathlib.Path(sys.argv[1])
if not p.exists():
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text("", encoding="utf-8")
lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
out, in_sec, done, sec_found = [], False, False, False
for ln in lines:
    s = ln.strip()
    m = re.match(r'^\[(.+)\]$', s)
    if m:
        if in_sec and not done:
            out.append(f"{key}={val}"); done = True
        in_sec = (m.group(1) == sec)
        sec_found = sec_found or in_sec
        out.append(ln); continue
    if in_sec and re.match(r'^' + re.escape(key) + r'\s*=', s):
        if not done:
            out.append(f"{key}={val}"); done = True
        continue
    out.append(ln)
if not sec_found:
    out.append(f"[{sec}]"); out.append(f"{key}={val}")
elif not done:
    out.append(f"{key}={val}")
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
}

ini_seed_if_missing() {
    local f="$1" tpl="$2"
    if [ ! -f "${f}" ] && [ -f "${tpl}" ]; then
        cp "${tpl}" "${f}"
        rt_log "Config aus Vorlage erzeugt: $(basename "${f}")"
    fi
}

# --- Mount guard: without a bind mount NO start (a one-off run would otherwise
# silently write into the install tree and the next 'up' would hide the world) ---
SAVED_MOUNT="/mnt/conan/server/ConanSandbox/Saved"
if ! grep -qE "[[:space:]]${SAVED_MOUNT}([[:space:]]|$)" /proc/self/mountinfo; then
    rt_log "FATAL: ${SAVED_MOUNT} ist kein Mountpoint (${SAVES_DIR}-Bind fehlt)."
    rt_log "       Start abgebrochen — docker-compose.yml + .env SAVES_DIR pruefen."
    exit 1
fi
rt_log "Mount-Guard OK: SAVED ist Mountpoint -> ${SAVED_MOUNT}"

# --- Game update at start (UPDATE_ON_START — proven flow) ---
if [ "${UPDATE_ON_START:-true}" = "true" ]; then
    rt_log "DepotDownloader: App ${APPID} (alle Linux-Depots, -validate)..."
    DD_EXIT=0
    timeout 600 /depotdownloader/DepotDownloader \
        -app "${APPID}" \
        -os linux \
        -dir "${SERVER_DIR}" \
        -validate > "${DD_LOG}" 2>&1 || DD_EXIT=$?

    tail -n 3 "${DD_LOG}" 2>/dev/null || true
    if [ "${DD_EXIT}" -ne 0 ]; then
        rt_log "FEHLER: DepotDownloader Exit ${DD_EXIT} - Details: .DepotDownloader/last-run.log"
    else
        M="$(grep -m1 'Already have manifest' "${DD_LOG}" 2>/dev/null || true)"
        rt_log "DepotDownloader OK ${M:+(${M#*Already have manifest })}"
    fi
else
    rt_log "UPDATE_ON_START=false - Depot-Check übersprungen."
fi
# --- Mods (CONAN_MODS = comma-separated workshop IDs of client app 440900) ---
# Mechanics (proven: Pterodactyl Yolk/Egg + indifferentbroccoli reference):
# PAK download via DepotDownloader -app 440900 -pubfile <ID> into
# ConanSandbox/Mods/<ID>/, list in ConanSandbox/Mods/modlist.txt (lines
# *<relative path>.pak) — the server loads automatically, without extra start argument.
# Fail-safe: modlist.txt is only replaced if ALL downloads succeeded;
# a hanging download aborts after 300 s.
if [ -n "${CONAN_MODS:-}" ]; then
    MODS_DIR="./ConanSandbox/Mods"
    mkdir -p "${MODS_DIR}"
    MODLIST_TMP="${MODS_DIR}/modlist.new"
    : > "${MODLIST_TMP}"
    MOD_FAIL=0
    for MOD_ID in ${CONAN_MODS//,/ }; do
        MOD_ID="${MOD_ID//[[:space:]]/}"
        case "${MOD_ID}" in ''|*[!0-9]*) rt_log "WARN: ungültige Mod-ID '${MOD_ID}' — übersprungen."; MOD_FAIL=$((MOD_FAIL+1)); continue;; esac
        rt_log "Mod ${MOD_ID}: Download via DepotDownloader (App 440900, -pubfile)..."
        if timeout 300 /depotdownloader/DepotDownloader -app 440900 -pubfile "${MOD_ID}" \
               -dir "${MODS_DIR}/${MOD_ID}" -validate \
               > "${DD_LOG%.log}-mod-${MOD_ID}.log" 2>&1; then
            rt_log "Mod ${MOD_ID}: Download OK."
        else
            rt_log "WARN: Mod ${MOD_ID} Download fehlgeschlagen/Timeout — Details: ${DD_LOG%.log}-mod-${MOD_ID}.log"
            MOD_FAIL=$((MOD_FAIL+1))
        fi
        find "${MODS_DIR}/${MOD_ID}" -maxdepth 2 -name "*.pak" -type f 2>/dev/null | while IFS= read -r PAK; do
            echo "*${PAK#"${MODS_DIR}/"}" >> "${MODLIST_TMP}"
        done
    done
    MOD_COUNT=$(grep -c '\*' "${MODLIST_TMP}" 2>/dev/null || true)
    if [ "${MOD_FAIL}" -eq 0 ]; then
        mv -f "${MODLIST_TMP}" "${MODS_DIR}/modlist.txt"
        rt_log "Modlist aktualisiert: ${MOD_COUNT} PAKe → ConanSandbox/Mods/modlist.txt"
    else
        rm -f "${MODLIST_TMP}"
        [ -f "${MODS_DIR}/modlist.txt" ] || : > "${MODS_DIR}/modlist.txt"
        rt_log "WARN: ${MOD_FAIL} Mod-Fehler — modlist.txt NICHT ersetzt (alter Stand: $(grep -c '\*' "${MODS_DIR}/modlist.txt" 2>/dev/null || echo 0) PAKe)."
    fi
else
    rt_log "CONAN_MODS leer — modlist.txt UNVERÄNDERT lassen (bestehende Mods bleiben aktiv)."
fi


# --- Binary proof before start (no silent loop) ---
# Shipping-binary note (verified 2026-11-14): ConanSandboxServer-Linux-Shipping
# runs with cwd = server root (the native launcher changes
# into the server root first, then starts the shipping binary) — shipping preferred,
# fallback: any ConanSandboxServer* (the Steam launch config names the launcher).
BIN="$(find ConanSandbox/Binaries/Linux -maxdepth 1 -type f -name 'ConanSandboxServer-Linux-Shipping' 2>/dev/null | head -n1 || true)"
if [ -z "${BIN}" ]; then
    BIN="$(find ConanSandbox/Binaries/Linux -maxdepth 1 -type f -name 'ConanSandboxServer*' 2>/dev/null | head -n1 || true)"
fi
if [ -z "${BIN}" ]; then
    rt_log "ERROR: kein ConanSandboxServer* unter ConanSandbox/Binaries/Linux gefunden."
    rt_log "       Depot falsch/geplatzt? .DepotDownloader/last-run.log + SteamDB-Doku prüfen."
    exit 1
fi
chmod +x "${BIN}"
rt_log "Binary beweislich vorhanden: ${BIN}"

# --- Start contract: native launcher instead of direct shipping binary (2026-12-14) ---
# The FLS registration needs the launch environment of the native launcher
# (cwd/LD paths); proven against the working reference Docker (it launches
# ConanSandboxServer.sh + Args -server -port -queryport).
LAUNCH_SH="${SERVER_DIR}/ConanSandboxServer.sh"
if [ -f "${LAUNCH_SH}" ]; then
    chmod +x "${LAUNCH_SH}"
    EXEC_PATH="${LAUNCH_SH}"
    rt_log "Launcher beweislich vorhanden: ${LAUNCH_SH} (wird statt des Shipping-Binaries gestartet)"
else
    EXEC_PATH="${BIN}"
fi

# --- Steamworks integration (FLS registration/browser listing) ===
# The Enhanced server registers itself via the Funcom backend (Fls) over Steamworks.
# Without steamclient.so (SDK) + AppId init: "LogGameSession: Warning: Autologin
# attempt failed, unable to register server!" -> server invisible in the browser.
STEAM_APP_ID="440900"          # Client app ID (Enhanced client), not 443030
export SteamAppId="${STEAM_APP_ID}"
export SteamGameId="${STEAM_APP_ID}"
echo "${STEAM_APP_ID}" > "${SERVER_DIR}/steam_appid.txt"
mkdir -p "$(dirname "${BIN}")"
echo "${STEAM_APP_ID}" > "$(dirname "${BIN}")/steam_appid.txt"
SDK="${HOME:-/home/steam}/.steam/sdk64"
mkdir -p "${SDK}"
SC="${SERVER_DIR}/linux64/steamclient.so"
if [ ! -f "${SC}" ]; then
    # Fallback: fetch the Steamworks SDK Redistributable (App 1007)
    rt_log "steamclient.so fehlt im Payload - lade Steamworks SDK Redist (App 1007)..."
    /depotdownloader/DepotDownloader \
        -app 1007 -os linux -dir "${SERVER_DIR}/.steamworks" \
        -validate > "${DD_LOG%.log}-sdk.log" 2>&1 || true
    SC="$(find "${SERVER_DIR}/.steamworks" -name 'steamclient.so' 2>/dev/null | head -n1)"
fi
if [ -n "${SC}" ] && [ -f "${SC}" ]; then
    ln -sf "${SC}" "${SDK}/steamclient.so"
    rt_log "Steamworks SDK verknüpft: ${SC} -> ${SDK}/steamclient.so (AppId ${STEAM_APP_ID})"
else
    rt_log "WARNUNG: steamclient.so nicht verfügbar - FLS-Registrierung bleibt defekt."
fi

# --- Config: seeds + env overrides per start ---
CFG="ConanSandbox/Saved/Config/LinuxServer"
ini_seed_if_missing "${CFG}/Engine.ini"         /opt/game/templates/Engine.ini
ini_seed_if_missing "${CFG}/ServerSettings.ini" /opt/game/templates/ServerSettings.ini
ini_seed_if_missing "${CFG}/Game.ini"           /opt/game/templates/Game.ini

ini_upsert "${CFG}/Engine.ini" URL Port "${GAME_PORT:-7777}"
ini_upsert "${CFG}/Engine.ini" OnlineSubsystemNull GameServerQueryPort "${QUERY_PORT:-27016}"
# Steam OSS on (2026-12-14, phase 5): without this line the engine does not create
# a Steam instance (log: only NULL+Fls, "SteamSockets: Disabled due to no Steam OSS
# running"), and the Fls autologin/RegisterServer fails. UE-Steam gets
# its ticket from the SDK (steamclient.so under ~/.steam/sdk64). Since the
# 2026-12-10 backend patch, Funcom no longer lists native Linux dedis anyway
# (forum thread 304865) — that is platform-side, not our config.
# --- Server list / A2S resolver (final state, 2026-12-21) ---
# Proven today with four A/B boots: as soon as the Steamworks "Game Server API"
# initializes inside this container (steamclient.so chain, added 12/14), the
# engine's SourceServerQueries (A2S, UDP 27015 and 27016 alike) fails to bind
# ("FUdpSocketBuilder ... Error code 20", then "It will be disabled") and the
# server disappears from the Steam browser. Without that init (November state,
# proven by boots 2026-12-21 10:51 and 11:58) the responder binds fine and the
# server is listed. Funcom fixed its own FLS list bug server-side on 12/19
# (forum thread 304758), so the Steam-OSS chain is no longer needed here.
# Note: the Steamworks SDK files (steamclient.so/steam_appid.txt) stay linked
# for identity purposes; what stays OUT of the engine's socket path is the
# OnlineSubsystemSteam init (no [OnlineSubsystemSteam] instance is created).
# DO NOT re-enable an OnlineSubsystemSteam init here; the A2S responder keeps
# its own QUERY_PORT (27016 default) so it can never collide with the
# Steamworks query port 27015.
# This strip is idempotent: it removes the persisted IpNetDriver-forcing lines
# the 12/14-era boots wrote into Engine.ini, so old installations heal.
python3 - "${CFG}/Engine.ini" <<'PYY'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
lines = p.read_text(errors="replace").splitlines()
lines = [l for l in lines if not l.strip().startswith(("NetDriverDefinitions", "!NetDriverDefinitions", "+NetDriverDefinitions"))]
p.write_text("\n".join(lines) + "\n")
PYY
[ -n "${CONAN_SERVER_NAME:-}" ]     && ini_upsert "${CFG}/Engine.ini" OnlineSubsystem ServerName "${CONAN_SERVER_NAME}"
[ -n "${CONAN_SERVER_PASSWORD:-}" ] && ini_upsert "${CFG}/Engine.ini" OnlineSubsystem ServerPassword "${CONAN_SERVER_PASSWORD}"
# Double-safed: Funcom docs name ServerPassword under Engine.ini
# [OnlineSubsystem], while LinuxGSM/Pterodactyl eggs keep it in ServerSettings.ini
# [ServerSettings] — if one source is outdated, the other one applies.
[ -n "${CONAN_SERVER_PASSWORD:-}" ] && ini_upsert "${CFG}/ServerSettings.ini" ServerSettings ServerPassword "${CONAN_SERVER_PASSWORD}"
[ -n "${CONAN_ADMIN_PASSWORD:-}" ]  && ini_upsert "${CFG}/ServerSettings.ini" ServerSettings AdminPassword "${CONAN_ADMIN_PASSWORD}"
[ -n "${CONAN_MAX_PLAYERS:-}" ]     && ini_upsert "${CFG}/ServerSettings.ini" ServerSettings MaxPlayers "${CONAN_MAX_PLAYERS}"

# --- User game settings override (2026-12-18) ---
# settings-override.ini inside the server container (host side:
# data/server-files/settings-override.ini, template: settings-override.example
# in the project folder): [Section] + key=value lines
# (ServerSettings format). Applied AFTER the .env overrides, idempotent per start;
# the server writes its own changes back at shutdown,
# which this override deliberately overwrites.
SETTINGS_OVERRIDE="${SERVER_DIR}/settings-override.ini"
if [ -f "${SETTINGS_OVERRIDE}" ]; then
    APPLIED=$(python3 - "${SETTINGS_OVERRIDE}" "${CFG}/ServerSettings.ini" <<'PY'
import sys, re, pathlib
src = pathlib.Path(sys.argv[1]).read_text(errors="replace").splitlines()
dst = pathlib.Path(sys.argv[2])
lines = dst.read_text(errors="replace").splitlines() if dst.exists() else []
section = None; pairs = []
for ln in src:
    m = re.match(r"^\[(.+)\]", ln)
    if m:
        section = m.group(1); continue
    m = re.match(r"^\s*([^;#\[\]][^=]*)\s*=\s*(.*)$", ln)
    if m and section:
        pairs.append((section, m.group(1).strip(), m.group(2).strip()))
for sec, key, val in pairs:
    if not lines:
        lines = [f"[{sec}]"]; continue
    sec_found = any(l.strip() == f"[{sec}]" for l in lines)
    if not sec_found:
        lines += ["", f"[{sec}]"]
    in_sec, done = False, False
    out = []
    for l in lines:
        m = re.match(r"^\[(.+)\]$", l.strip())
        if m:
            if in_sec and not done:
                out.append(f"{key}={val}"); done = True
            in_sec = (m.group(1) == sec); out.append(l); continue
        if in_sec and l.strip().startswith(key + "="):
            out.append(f"{key}={val}"); done = True; continue
        out.append(l)
    if not done:
        if in_sec: out.append(f"{key}={val}")
        else: out += [f"[{sec}]", f"{key}={val}"]
    lines = out
applied = len(pairs)
dst.write_text("\n".join(lines) + "\n")
print(applied)
PY
)
    rt_log "Settings-Override angewendet: ${APPLIED} Einträge aus $(basename "${SETTINGS_OVERRIDE}")"
fi

if [ "${CONAN_RCON_ENABLED:-false}" != "true" ]; then
    ini_upsert "${CFG}/Game.ini" RconPlugin RconEnabled 0
elif [ -z "${CONAN_RCON_PASSWORD:-}" ]; then
    # Fail-fast: RCON enabled without a password stays OFF. Deliberately NOT
    # an exit: with restart: unless-stopped an exit would loop - the server
    # keeps running without RCON (RconEnabled=0, no password written).
    # An old persisted Game.ini with RconEnabled=1 is corrected here on every start.
    rt_log "RCON deaktiviert (CONAN_RCON_ENABLED=true, aber CONAN_RCON_PASSWORD leer) - RconEnabled=0."
    ini_upsert "${CFG}/Game.ini" RconPlugin RconEnabled 0
else
    ini_upsert "${CFG}/Game.ini" RconPlugin RconEnabled 1
    ini_upsert "${CFG}/Game.ini" RconPlugin RconPassword "${CONAN_RCON_PASSWORD}"
    ini_upsert "${CFG}/Game.ini" RconPlugin RconPort "${RCON_PORT:-25575}"
    rt_log "RCON aktiviert (Port ${RCON_PORT:-25575}, nur localhost-Publish via compose)."
fi


rt_log "INI-Config gesetzt (Saves: ${SERVER_DIR}/ConanSandbox/Saved)."

# --- Start (native; x86_64 via Rosetta) ---
# The server expects SIGINT for a clean shutdown
# (APP_STOP_SIGNAL="INT") - game_0.db (SQLite) needs it, otherwise
# there is a corruption risk. docker stop sends SIGTERM to start.sh (PID 1).
# A ${!} behind a pipe is the tee PID, not the one of the server, so the
# server runs in its own session (setsid), logging via FIFO;
# the SIGINT goes to the real server process group, not to tee.
rt_log "Starte ${EXEC_PATH} (args: -server -port/-queryport + Server-Args, siehe unten)..."
set +e
LOG_FIFO_DIR="$(mktemp -d "/tmp/conan-log.XXXXXX")"
chmod 700 "${LOG_FIFO_DIR}"
LOG_FIFO="${LOG_FIFO_DIR}/log.fifo"
mkfifo -m 600 "${LOG_FIFO}"
tee -a "${RUNTIME_LOG}" < "${LOG_FIFO}" &
TEE_PID=$!
# Break the extra server args into a proper word array (no unquoted
# expansion left to the shell; default: '-log').
SERVER_ARGS=()
read -ra SERVER_ARGS <<< "${CONAN_SERVER_ARGS:--log}"
rt_log "Zusaetzliche Server-Args: ${SERVER_ARGS[*]}"
# setsid is always present in the Debian image; without its own process group
# clean signal forwarding would not be guaranteed.
command -v setsid >/dev/null 2>&1 || { rt_log "FEHLER: setsid fehlt - kein sicheres Signal-Handling moeglich."; exit 1; }
setsid "${EXEC_PATH}" "${MAP:-/Game/Maps/ConanSandbox/ConanSandbox}" -server -port="${GAME_PORT:-7777}" -queryport="${QUERY_PORT:-27016}" "${SERVER_ARGS[@]}" > "${LOG_FIFO}" 2>&1 &
SERVER_PID=$!

server_group_up() { kill -0 "-${SERVER_PID}" 2>/dev/null || kill -0 "${SERVER_PID}" 2>/dev/null; }

# stop_grace_period: 180s in docker-compose.yml - we wait up to ~170s,
# then force the stop ourselves before Docker sends SIGKILL.
graceful_shutdown() {
    rt_log "Stop-Signal empfangen - graceful Shutdown (SIGINT an Server-Prozessgruppe ${SERVER_PID})..."
    kill -INT "-${SERVER_PID}" 2>/dev/null || kill -INT "${SERVER_PID}" 2>/dev/null || true
    local i
    for i in $(seq 1 170); do
        server_group_up || break
        sleep 1
    done
    if server_group_up; then
        rt_log "Server reagiert nicht mehr - forciere Beende (KILL)."
        kill -KILL "-${SERVER_PID}" 2>/dev/null || kill -KILL "${SERVER_PID}" 2>/dev/null || true
    fi
    wait "${SERVER_PID}" 2>/dev/null || true
    EXIT_CODE=$?
}
trap graceful_shutdown TERM INT

wait "${SERVER_PID}" 2>/dev/null
MAIN_EXIT=$?
# If the stop signal arrived during the wait, the trap has saved the real exit
# code of the server in EXIT_CODE. The leader can end earlier
# than the group with the ConanSandboxServer.sh wrapper (without exec) —
# which is why we additionally wait for the whole group.
EXIT_CODE="${EXIT_CODE:-${MAIN_EXIT}}"
# Max. 180s after the grace period so an orphaned child does not hang the
# container forever
for i in $(seq 1 180); do
    server_group_up || break
    sleep 1
done
trap - TERM INT
# tee gets EOF as soon as the server (last writer) is gone; briefly
# drain so the last log lines get flushed.
for i in $(seq 1 10); do
    kill -0 "${TEE_PID}" 2>/dev/null || break
    sleep 0.2
done
kill "${TEE_PID}" 2>/dev/null || true
wait "${TEE_PID}" 2>/dev/null || true
rm -rf "${LOG_FIFO_DIR}"
set -e
rt_log "Server beendet (Exit ${EXIT_CODE})."
exit "${EXIT_CODE}"
