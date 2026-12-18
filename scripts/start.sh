#!/bin/bash
# =============================================================================
# Conan Exiles Dedicated Server — nativer Linux-Entrypoint (Enhanced, UE5)
# =============================================================================
# Bewährte Kette aus dem Enshrouded-Stack (13.10/15.10), native Variante:
# DepotDownloader (Linux-Depot 443032, -validate) -> Binary-Beweis ->
# INI-Config-Seed + Env-Overrides -> Server-Start (kein Wine/xvfb nötig).
# start.sh als :ro-Volume gemountet — Fixes greifen nach 'up' OHNE Rebuild.
# Lehre 23.09: laute Fehler, Exit-Codes gelesen, Manifest-Beweis ins Log.
# =============================================================================
set -euo pipefail

SERVER_DIR="/mnt/conan/server"
APPID="${STEAM_APPID:-443030}"
DEPOT_MANIFEST_PIN="${CONAN_MANIFEST_PIN:-}"
DD_DIR="${SERVER_DIR}/.DepotDownloader"
DD_LOG="${DD_DIR}/last-run.log"

cat /branding 2>/dev/null || true
cd "${SERVER_DIR}"

# --- Runtime-Log: alles AUCH ins gemountete Server-Verzeichnis (Diagnose
# vom Mac aus ohne docker logs — bewährtes Muster) ---
RUNTIME_LOG="${SERVER_DIR}/conan_container_runtime.log"
rt_log() { echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $1" | tee -a "${RUNTIME_LOG}"; }
# DEBUG-Trap (14.12.-Kandidat): ungeschützte Fehlexits sichtbar in den Runtime-Log schreiben
trap 'rt_log "FATAL: start.sh-Fehler — Befehl: ${BASH_COMMAND} | Zeile ~${LINENO}"' ERR

if [ -f "${RUNTIME_LOG}" ] && [ "$(stat -c%s "${RUNTIME_LOG}" 2>/dev/null || echo 0)" -gt 52428800 ]; then
    mv -f "${RUNTIME_LOG}" "${RUNTIME_LOG}.old" 2>/dev/null || true
fi

mkdir -p "${DD_DIR}" "${SERVER_DIR}/logs" \
         "${SERVER_DIR}/ConanSandbox/Saved/Config/LinuxServer" \
         "${SERVER_DIR}/ConanSandbox/Saved/Logs" \
         "${SERVER_DIR}/ConanSandbox/Mods"

# --- Ini-Handling: Seed nur falls Datei fehlt, dann gezielte Env-Overrides
# (Server schreibt bei Shutdown selbst zurück — wir überschreiben nur KEYS,
# die wir bewusst steuern; Verhalten analog zum Enshrouded-jq-Overrides) ---
ini_upsert() {
    # $1 datei, $2 section, $3 key, $4 value
    python3 - "$1" "$2" "$3" "$4" <<'PY'
import sys, re, pathlib
p = pathlib.Path(sys.argv[1]); sec, key, val = sys.argv[2], sys.argv[3], sys.argv[4]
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

# --- Mount-Guard: ohne Bind KEIN Start (Lehre 23.11: One-off-Lauf würde sonst
# still in den Install-Baum schreiben und der naechste 'up' verdeckt die Welt) ---
SAVED_MOUNT="/mnt/conan/server/ConanSandbox/Saved"
if ! grep -qE "[[:space:]]${SAVED_MOUNT}([[:space:]]|$)" /proc/self/mountinfo; then
    rt_log "FATAL: ${SAVED_MOUNT} ist kein Mountpoint (${SAVES_DIR}-Bind fehlt)."
    rt_log "       Start abgebrochen — docker-compose.yml + .env SAVES_DIR pruefen."
    exit 1
fi
rt_log "Mount-Guard OK: SAVED ist Mountpoint -> ${SAVED_MOUNT}"

# --- Spiel-Update beim Start (UPDATE_ON_START — bewährter Flow) ---
if [ "${UPDATE_ON_START:-true}" = "true" ]; then
    rt_log "DepotDownloader: App ${APPID} (alle Linux-Depots, -validate${DEPOT_MANIFEST_PIN:+, PINNED Manifest ${DEPOT_MANIFEST_PIN}})..."
    DD_EXIT=0
    MANIFEST_ARGS=""
    if [ -n "${DEPOT_MANIFEST_PIN:-}" ]; then
        MANIFEST_ARGS="-depot ${DEPOT_ID} -manifest ${DEPOT_MANIFEST_PIN}"
    fi
    timeout 600 /depotdownloader/DepotDownloader \
        -app "${APPID}" \
        -os linux \
        ${MANIFEST_ARGS} \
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
# --- Mods (CONAN_MODS = kommagetrennte Workshop-IDs der Client-App 440900) ---
# Mechanik (belegt: Pterodactyl Yolk/Egg + indifferentbroccoli-Referenz):
# PAK-Download via DepotDownloader -app 440900 -pubfile <ID> nach
# ConanSandbox/Mods/<ID>/, Liste in ConanSandbox/Mods/modlist.txt (Zeilen
# *<relativer Pfad>.pak) — Server lädt automatisch, ohne Extra-Start-Argument.
# Fail-safe: modlist.txt wird nur ersetzt, wenn ALLE Downloads klappten;
# ein hängender Download bricht nach 300 s ab.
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
    rt_log "CONAN_MODS leer — keine Mods geladen."
fi


# --- Binary-Beweis vor Start (Lehre: kein stiller Loop) ---
# V2-Befund (Verifikation 14.11): Shipping-Binary ConanSandboxServer-Linux-Shipping
# läuft mit cwd = Server-Root (Teriyakidactyl-Kontrakt: der native Launcher wechselt
# erst ins Server-Root, dann startet er das Shipping-Binary) — Shipping bevorzugt,
# Fallback: irgendein ConanSandboxServer* (Steam-Launch-Config nennt den Launcher).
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

# --- Start-Kontrakt: nativer Launcher statt direktem Shipping-Binary (14.12.) ---
# Die FLS-Registrierung braucht das Launch-Umfeld des nativen Launchers
# (cwd/LD-Pfade); belegt am funktionierenden Referenz-Docker (startet
# ConanSandboxServer.sh + Args -server -port -queryport).
LAUNCH_SH="${SERVER_DIR}/ConanSandboxServer.sh"
if [ -f "${LAUNCH_SH}" ]; then
    chmod +x "${LAUNCH_SH}"
    EXEC_PATH="${LAUNCH_SH}"
    rt_log "Launcher beweislich vorhanden: ${LAUNCH_SH} (wird statt des Shipping-Binaries gestartet)"
else
    EXEC_PATH="${BIN}"
fi

# --- Steamworks-Anbindung (FLS-Registrierung/Browser-Listung) ===
# Der Enhanced-Server registriert sich via Funcom-Backend (Fls) über Steamworks.
# Ohne steamclient.so (SDK) + AppId-Init: "LogGameSession: Warning: Autologin
# attempt failed, unable to register server!" -> Server unsichtbar im Browser.
STEAM_APP_ID="440900"          # Client-App-ID (Enhanced-Client), nicht 443030
export SteamAppId="${STEAM_APP_ID}"
export SteamGameId="${STEAM_APP_ID}"
echo "${STEAM_APP_ID}" > "${SERVER_DIR}/steam_appid.txt"
mkdir -p "$(dirname "${BIN}")"
echo "${STEAM_APP_ID}" > "$(dirname "${BIN}")/steam_appid.txt"
SDK="${HOME:-/home/steam}/.steam/sdk64"
mkdir -p "${SDK}"
SC="${SERVER_DIR}/linux64/steamclient.so"
if [ ! -f "${SC}" ]; then
    # Fallback: Steamworks SDK Redistributable (App 1007) laden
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

# --- Config: Seeds + Env-Overrides je Start ---
CFG="ConanSandbox/Saved/Config/LinuxServer"
ini_seed_if_missing "${CFG}/Engine.ini"         /opt/game/templates/Engine.ini
ini_seed_if_missing "${CFG}/ServerSettings.ini" /opt/game/templates/ServerSettings.ini
ini_seed_if_missing "${CFG}/Game.ini"           /opt/game/templates/Game.ini

ini_upsert "${CFG}/Engine.ini" URL Port "${GAME_PORT:-7777}"
ini_upsert "${CFG}/Engine.ini" OnlineSubsystemNull GameServerQueryPort "${QUERY_PORT:-27015}"
# Steam-OSS an (14.12., Phase 5): ohne diese Zeile erzeugt die Engine keine
# Steam-Instanz (Log: nur NULL+Fls, "SteamSockets: Disabled due to no Steam OSS
# running"), und der Fls-Autologin/RegisterServer scheitert. UE-Steam holt
# sein Ticket aus dem SDK (steamclient.so unter ~/.steam/sdk64). Nach dem
# 10.12.-Backend-Patch listet Funcom native Linux-Dedis ohnehin nicht mehr
# (Forum-Thread 304865) — das ist plattformseitig, nicht unsere Config.
# Steam-API an + klassisches UDP (14.12., Epic-dokumentiert):
# 1) [/Script/OnlineSubsystemSteam] bUseSteamNetworking=False verhindert, dass
#    das SteamSockets-SocketSubsystem zum Default wird — ohne das bricht es den
#    UDP-Bind (setsockopt SO_BROADCAST failed -> Failed to listen).
# 2) NetDriverDefinitions auf IpNetDriver (SteamCore-Doku-Muster, !ClearArray).
ini_upsert "${CFG}/Engine.ini" OnlineSubsystemSteam bEnabled true
ini_upsert "${CFG}/Engine.ini" OnlineSubsystemSteam bUseSteamNetworking false
# NetDriverDefinitions: IpNetDriver erzwingen (Epic/SteamCore-Muster, idempotent)
python3 - "${CFG}/Engine.ini" <<'PYX'
import sys, pathlib
p = pathlib.Path(sys.argv[1])
lines = p.read_text(errors="replace").splitlines()
lines = [l for l in lines if not l.strip().startswith(("NetDriverDefinitions", "!NetDriverDefinitions", "+NetDriverDefinitions"))]
mark = "!NetDriverDefinitions=ClearArray"
defs = "+NetDriverDefinitions=(DefName=\"GameNetDriver\",DriverClassName=\"/Script/OnlineSubsystemUtils.IpNetDriver\",DriverClassNameFallback=\"/Script/OnlineSubsystemUtils.IpNetDriver\")"
if mark not in lines:
    lines += ["[/Script/Engine.GameEngine]", mark, defs]
p.write_text("\n".join(lines) + "\n")
PYX
[ -n "${CONAN_SERVER_NAME:-}" ]     && ini_upsert "${CFG}/Engine.ini" OnlineSubsystem ServerName "${CONAN_SERVER_NAME}"
[ -n "${CONAN_SERVER_PASSWORD:-}" ] && ini_upsert "${CFG}/Engine.ini" OnlineSubsystem ServerPassword "${CONAN_SERVER_PASSWORD}"
# Doppelt abgesichert: Funcom-Doku nennt ServerPassword unter Engine.ini
# [OnlineSubsystem], LinuxGSM/Pterodactyl-Egg pflegen ihn in ServerSettings.ini
# [ServerSettings] — wenn eine Quelle veraltet ist, greift die andere.
[ -n "${CONAN_SERVER_PASSWORD:-}" ] && ini_upsert "${CFG}/ServerSettings.ini" ServerSettings ServerPassword "${CONAN_SERVER_PASSWORD}"
[ -n "${CONAN_ADMIN_PASSWORD:-}" ]  && ini_upsert "${CFG}/ServerSettings.ini" ServerSettings AdminPassword "${CONAN_ADMIN_PASSWORD}"
[ -n "${CONAN_MAX_PLAYERS:-}" ]     && ini_upsert "${CFG}/ServerSettings.ini" ServerSettings MaxPlayers "${CONAN_MAX_PLAYERS}"

# --- User-Game-Settings-Override (18.12.) ---
# settings-override.ini im Projektordner: [Section] + key=value-Zeilen
# (ServerSettings-Format). Wird NACH den .env-Overrides angewendet, je Start
# idempotent; der Server schreibt bei Shutdown eigene Änderungen zurück,
# was das Override bewusst überschreibt.
SETTINGS_OVERRIDE="${SERVER_DIR}/settings-override.ini"
if [ -f "${SETTINGS_OVERRIDE}" ]; then
    APPLIED=$(python3 - "${SETTINGS_OVERRIDE}" "${CFG}/ServerSettings.ini" <<'PY'
import sys, re, pathlib
src = pathlib.Path(sys.argv[1]).read_text(errors="replace").splitlines()
dst = pathlib.Path(sys.argv[2])
lines = dst.read_text(errors="replace").splitlines() if dst.exists() else []
section = None; pairs = []
for ln in src:
    m = re.match(r"^\\[(.+)\\]", ln)
    if m:
        section = m.group(1); continue
    m = re.match(r"^\\s*([^;#\\[\\]][^=]*)\\s*=\\s*(.*)$", ln)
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
        m = re.match(r"^\\[(.+)\\]$", l.strip())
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

if [ "${CONAN_RCON_ENABLED:-false}" = "true" ]; then
    ini_upsert "${CFG}/Game.ini" RconPlugin RconEnabled 1
    [ -n "${CONAN_RCON_PASSWORD:-}" ] && ini_upsert "${CFG}/Game.ini" RconPlugin RconPassword "${CONAN_RCON_PASSWORD}"
    [ -n "${RCON_PORT:-}" ] && ini_upsert "${CFG}/Game.ini" RconPlugin RconPort "${RCON_PORT}"
    rt_log "RCON aktiviert (Port ${RCON_PORT:-25575})."
else
    ini_upsert "${CFG}/Game.ini" RconPlugin RconEnabled 0
fi


rt_log "INI-Config gesetzt (Saves: ${SERVER_DIR}/ConanSandbox/Saved)."

# --- Start (nativ; x86_64 via Rosetta) ---
# V4-Befund (Verifikation): der Server erwartet für den sauberen Shutdown
# SIGINT (Teriyakidactyl: APP_STOP_SIGNAL="INT") — game_0.db (SQLite) braucht
# ihn, sonst Korruptionsrisiko (Quälgeist-Flag). Docker stop schickt SIGTERM
# an start.sh (PID 1) → wir leiten SIGINT an die Server-Prozessgruppe weiter.
rt_log "Starte ${EXEC_PATH} (args: -server -port/-queryport + ${CONAN_SERVER_ARGS:--log})..."
set +e
"${EXEC_PATH}" "${MAP:-/Game/Maps/ConanSandbox/ConanSandbox}" -server -port="${GAME_PORT:-7777}" -queryport="${QUERY_PORT:-27015}" ${CONAN_SERVER_ARGS:--log} 2>&1 | tee -a "${RUNTIME_LOG}" &
JOB_PID=${!}
SERVER_PGID="$(ps -o pgid= -p "${JOB_PID}" 2>/dev/null | tr -d ' ' || true)"
graceful_shutdown() {
    rt_log "Stop-Signal empfangen - graceful Shutdown (SIGINT an Server-Prozessgruppe ${SERVER_PGID:-?})..."
    if [ -n "${SERVER_PGID:-}" ]; then
        kill -INT "-${SERVER_PGID}" 2>/dev/null || kill -INT "${JOB_PID}" 2>/dev/null || true
    else
        kill -INT "${JOB_PID}" 2>/dev/null || true
    fi
}
trap graceful_shutdown TERM INT
wait "${JOB_PID}" 2>/dev/null
EXIT_CODE=$?
trap - TERM INT
set -e
rt_log "Server beendet (Exit ${EXIT_CODE})."
exit "${EXIT_CODE}"
