#!/bin/bash
# =============================================================================
# Dedicated Game Server - Run Script (Framework, spielagnostisch)
# =============================================================================
# Steuerung EVERYTHING über dieses Skript: Betrieb, Backups, Automatik.
# Spiel-Profil: game.conf  |  Container/Betrieb: .env
# Neues Spiel-Projekt anlegen: ./new-game.sh  (im Framework-Ordner)
# Autor: Waldhüter
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
ENV_FILE="${SCRIPT_DIR}/.env"
GAME_CONF="${SCRIPT_DIR}/game.conf"

# launchd-Jobs bekommen keinen interaktiven PATH - hier fest setzen
export PATH="/opt/homebrew/bin:/usr/local/bin:/Applications/Docker.app/Contents/Resources/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

LOG_DIR="${SCRIPT_DIR}/logs"
LOCK_DIR="${SCRIPT_DIR}/.run-sh.lock"
LOCK_MAX_AGE=14400
BACKUP_KEEP="${BACKUP_KEEP:-10}"

# Save-Games/Weltdaten: Standard-Root (iCloud-Sync = Online-Backup der Welten!)
# Projekt-spezifischer Zielordner via SAVES_DIR in .env (Wizard: ./new-game.sh / ./run.sh setup)
SAVES_DEFAULT_ROOT="${HOME}/Documents/Docker/Dedicated Server"

# Colors - nur im TTY (Logdateien bleiben clean)
if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; NC=''
fi

# Log-Helfer: Zeile mit Zeitstempel; warn/error nach stderr, error beendet
log()   { echo -e "${GREEN}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $1"; }
warn()  { echo -e "${YELLOW}[$(date '+%Y-%m-%d %H:%M:%S')] WARNING:${NC} $1"; }
error() { echo -e "${RED}[$(date '+%Y-%m-%d %H:%M:%S')] ERROR:${NC} $1"; exit 1; }

# --- game.conf lesen (Spiel-Profil; wird von new-game.sh geschrieben) ---
load_game_conf() {
    if [ ! -f "${GAME_CONF}" ]; then
        if [ -f "${GAME_CONF}.example" ] && [ -f "${SCRIPT_DIR}/new-game.sh" ]; then
            error "game.conf fehlt - das ist die Framework-VORLAGE. Neues Spiel-Projekt anlegen mit: ./new-game.sh"
        fi
        error "game.conf fehlt: ${GAME_CONF}"
    fi
    # shellcheck source=/dev/null
    source "${GAME_CONF}"

    : "${GAME_ID:?game.conf: GAME_ID fehlt}"
    : "${GAME_NAME:?game.conf: GAME_NAME fehlt}"
    : "${GAME_DIRNAME:?game.conf: GAME_DIRNAME fehlt}"
    : "${BACKUP_HOUR:?game.conf: BACKUP_HOUR fehlt}"
    : "${BACKUP_MINUTE:?game.conf: BACKUP_MINUTE fehlt}"
    : "${UPDATE_HOUR:?game.conf: UPDATE_HOUR fehlt}"
    : "${UPDATE_MINUTE:?game.conf: UPDATE_MINUTE fehlt}"

    # Täglicher Restart: Zeitpunkt optional (Default 04:30). Fehlende Keys in
    # altem game.conf greifen auf die Defaults zurück (rückwärtskompatibel).
    # RESTART_ENABLED=false in game.conf stellt den Restart-Agent ab.
    RESTART_ENABLED="${RESTART_ENABLED:-true}"
    RESTART_HOUR="${RESTART_HOUR:-4}"
    RESTART_MINUTE="${RESTART_MINUTE:-30}"

    # LaunchAgent-Labels (pro Spiel eindeutig)
    AGENT_LABEL="com.waldhueter.${GAME_ID}.update"
    AGENT_LABEL_BACKUP="com.waldhueter.${GAME_ID}.backup"
    AGENT_LABEL_RESTART="com.waldhueter.${GAME_ID}.restart"
    # Legacy-Muster für Zombie-Sweep (optional in game.conf: LEGACY_PATTERNS)
    LEGACY_PATTERNS="${LEGACY_PATTERNS:-${GAME_ID}}"
}

# Einzelnen Wert aus .env lesen (robust gegen CR, Quotes, '=' im Wert)
read_env_var() {
    local KEY="$1"
    grep -E "^${KEY}=" "${ENV_FILE}" 2>/dev/null | head -n1 | cut -d= -f2- \
        | sed -e 's/\r$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Wert in .env setzen (vorhandene Zeile ersetzen, sonst anhängen).
# '|' ist sed-Delimiter (Pfade enthalten Spaces/NBSP); '&', '\' und '|' im
# VALUE müssen escaped werden, sonst bricht der sed-Ersatz.
write_env_var() {
    local KEY="$1" VALUE="$2" ESCAPED
    ESCAPED="$(printf '%s' "${VALUE}" | sed -e 's/[\\&|]/\\&/g')"
    if grep -qE "^${KEY}=" "${ENV_FILE}" 2>/dev/null; then
        sed -i '' "s|^${KEY}=.*|${KEY}=\"${ESCAPED}\"|" "${ENV_FILE}"
    else
        printf '\n%s="%s"\n' "${KEY}" "${VALUE}" >> "${ENV_FILE}"
    fi
}

# Servername für Ordner-/Dateinamen sicher machen
sanitize_name() {
    printf '%s' "$1" | tr ' ' '_' | tr -d '/:*?"<>|' | sed -e 's/\r$//' -e 's/[[:space:]]*$//' || true
}

# Effektives Saves-Verzeichnis (aus .env, sonst projekt-intern)
saves_dir_effective() {
    local ENV_SAVES
    ENV_SAVES="$(read_env_var SAVES_DIR)"
    if [ -n "${ENV_SAVES}" ]; then
        printf '%s' "${ENV_SAVES}"
    else
        printf '%s' "${SCRIPT_DIR}/data/saves"
    fi
}

# Warten bis Docker Desktop erreichbar ist (startet ihn ggf. selbst)
wait_for_docker() {
    local TIMEOUT="${1:-300}"
    local STARTED
    STARTED="$(date +%s)"

    if docker info >/dev/null 2>&1; then
        log "Docker ist bereit."
        return 0
    fi

    warn "Docker nicht bereit - versuche Docker Desktop zu starten..."
    open -a "Docker" 2>/dev/null || warn "Konnte Docker Desktop nicht per 'open' starten."

    while ! docker info >/dev/null 2>&1; do
        if (( $(date +%s) - STARTED >= TIMEOUT )); then
            error "Docker nach ${TIMEOUT}s nicht erreichbar. Läuft Docker Desktop? (Auto-Login aktiv?)"
        fi
        sleep 5
    done
    log "Docker bereit (nach $(( $(date +%s) - STARTED ))s)."
}

# Lock gegen parallele Läufe (manuell + geplant)
acquire_lock() {
    local NOW MTIME AGE OWNER
    NOW="$(date +%s)"

    if mkdir "${LOCK_DIR}" 2>/dev/null; then
        printf '%s\n' "$$" > "${LOCK_DIR}/pid"
        trap 'rm -rf -- "${LOCK_DIR}" 2>/dev/null || true' EXIT INT TERM
        return 0
    fi

    MTIME="$(stat -f %m "${LOCK_DIR}" 2>/dev/null || printf '0')"
    AGE=$((NOW - MTIME))
    OWNER="$(cat "${LOCK_DIR}/pid" 2>/dev/null || printf 'unbekannt')"

    if (( AGE > LOCK_MAX_AGE )); then
        warn "Verwaistes Lock (${AGE}s alt, PID ${OWNER}) wird entfernt."
        rm -rf -- "${LOCK_DIR}"
        mkdir "${LOCK_DIR}" || error "Lock konnte nicht übernommen werden."
        printf '%s\n' "$$" > "${LOCK_DIR}/pid"
        trap 'rm -rf -- "${LOCK_DIR}" 2>/dev/null || true' EXIT INT TERM
    else
        error "Ein anderer Lauf ist aktiv (PID ${OWNER}, Lock-Alter ${AGE}s)."
    fi
}

# Pflicht-Variablen aus .env prüfen (Liste in game.conf: REQUIRED_ENV, Komma-getrennt)
validate_required_env() {
    local KEY VAL
    for KEY in ${REQUIRED_ENV:-}; do
        VAL="$(read_env_var "${KEY}")"
        if [ -z "${VAL}" ] || [[ "${VAL}" == CHANGE_ME* ]]; then
            error "${KEY} ist nicht gesetzt (oder Platzhalter) in ${ENV_FILE}!
${GAME_NAME} braucht diesen Wert - siehe README/Setup-Hinweise."
        fi
    done
}

# Saves als tar.gz sichern - via Docker-Container (launchd-sicher):
# geplante Läufe (launchd-bash) dürfen NICHT direkt in geschützte Ordner
# schreiben; Docker Desktop braucht dafür nur seine EINMALIGE Freigabe.
# Fällt auf bash zurück, wenn das Image fehlt (nur projekt-interner Pfad).
# DEST = vollständiger tar.gz-Pfad; Archiv enthält Saves relativ zu SRC.
backup_saves_targz() {
    local DEST="$1"
    local SRC
    SRC="$(saves_dir_effective)"
    local IMAGE
    IMAGE="$(read_env_var IMAGE_NAME)"
    IMAGE="${IMAGE:-gameserver:latest}"

    if [ ! -d "${SRC}" ]; then
        warn "Kein saves-Verzeichnis gefunden: ${SRC}"
        return 1
    fi

    mkdir -p "$(dirname "${DEST}")"

    if docker images -q "${IMAGE}" 2>/dev/null | grep -q .; then
        # --entrypoint tar ist PFLICHT: das Image hat ENTRYPOINT init.sh
        if docker run --rm --entrypoint tar \
            -v "${SRC}:/src:ro" \
            -v "$(cd "$(dirname "${DEST}")" && pwd):/dst" \
            "${IMAGE}" \
            -czf "/dst/$(basename "${DEST}")" -C /src . 2>/dev/null; then
            return 0
        fi
        warn "Docker-Backup fehlgeschlagen - versuche direktes tar (funktioniert nur interaktiv!)..."
    fi

    tar -czf "${DEST}" -C "$(dirname "${SRC}")" "$(basename "${SRC}")" 2>/dev/null
}

# Saves aus tar.gz wiederherstellen (INTERAKTIV - Terminal hat die Freigaben;
# niemals aus geplanten Läufen benutzen!). Versteht beide Tar-Formate:
# Docker-Backup (./datei…) und alte Checkpoints (saves/…)
restore_saves_targz() {
    local TAR_FILE="$1"
    local SRC TMP
    SRC="$(saves_dir_effective)"
    # Temp-Ordner NEBEN SRC (nicht darin): der mv-Loop würde sonst über den
    # eigenen Temp-Ordner stolpern
    TMP="${SRC}.restore-tmp-$$"

    mkdir -p "${SRC}" "${TMP}"
    tar -xzf "${TAR_FILE}" -C "${TMP}" 2>/dev/null || {
        rm -rf "${TMP}"
        error "Tar konnte nicht entpackt werden: ${TAR_FILE}"
    }

    # Falls das Archiv genau EINEN Unterordner enthält (altes Format), dessen
    # Inhalt eine Ebene hochziehen
    local ENTRIES INNER
    ENTRIES=$(ls -A "${TMP}" 2>/dev/null | wc -l | tr -d ' ')
    if [ "${ENTRIES}" = "1" ]; then
        for INNER in "${TMP}"/* "${TMP}"/.*; do
            [ -d "${INNER}" ] || continue
            case "$(basename "${INNER}")" in
                "."|"..") continue ;;
            esac
            mv "${INNER}"/* "${TMP}/" 2>/dev/null || true
            mv "${INNER}"/.[!.]* "${TMP}/" 2>/dev/null || true
            rmdir "${INNER}" 2>/dev/null || true
            break
        done
    fi

    # Inhalt (inkl. Dotfiles) ins Saves-Verzeichnis
    ( shopt -s dotglob; mv "${TMP}"/* "${SRC}/" 2>/dev/null ) || true
    rm -rf "${TMP}"
}

# Schutz gegen misskonfigurierte SAVES_DIR (purge/restore löschen den Pfad!)
validate_saves_dir_safety() {
    local S="$1"
    case "${S}" in
        "/"|"/Users"|"/Volumes"|"/System"|"/private"|"/etc"|"/var"|"/usr"|"/bin"|"/sbin"|"/Applications"|"/tmp"|"/opt"|"/home" \
        |"${HOME}"|"${HOME}/Documents"|"${HOME}/Desktop"|"${HOME}/Downloads"|"${HOME}/Library" \
        |"${HOME}/Music"|"${HOME}/Pictures"|"${HOME}/Movies"|"${HOME}/Public"|"${HOME}/Applications")
            error "Unsicherer Save-Pfad (Schutz verweigert): ${S}
Bitte einen dedizierten Unterordner wählen (z. B. ~/Documents/Docker/Dedicated Server/…)."
            ;;
    esac
    local SLASHES
    SLASHES="$(printf '%s' "${S}" | tr -cd '/' | wc -c | tr -d ' ')"
    if [ "${SLASHES}" -lt 4 ]; then
        error "Save-Pfad zu flach (Schutz): ${S} - bitte einen dedizierten Unterordner wählen."
    fi
}

# Voraussetzungen: game.conf + .env + docker compose; setzt CONTAINER_NAME/IMAGE
check_prerequisites() {
    load_game_conf

    command -v docker >/dev/null 2>&1 || error "Docker ist nicht installiert"

    if command -v docker-compose >/dev/null 2>&1; then
        DOCKER_COMPOSE="docker-compose"
    elif command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
        DOCKER_COMPOSE="docker compose"
    else
        error "docker-compose (legacy) oder 'docker compose' (Plugin) ist erforderlich"
    fi
    export DOCKER_COMPOSE

    if [ ! -f "${ENV_FILE}" ]; then
        if [[ ! -t 0 ]]; then
            error ".env fehlt (${ENV_FILE}) - geplante Läufe erzeugen sie NICHT automatisch. Bitte einmalig interaktiv anlegen."
        fi
        warn ".env fehlt - lege aus .env.example an..."
        if [ -f "${SCRIPT_DIR}/.env.example" ]; then
            cp "${SCRIPT_DIR}/.env.example" "${ENV_FILE}"
            warn "Erstellt. Bitte Werte setzen (Pflicht: ${REQUIRED_ENV:-STEAM_APPID,CONTAINER_BINARY,PROCESS_NAME})!"
        else
            error ".env.example nicht gefunden!"
        fi
    fi

    CONTAINER_NAME="$(read_env_var CONTAINER_NAME)"
    IMAGE_NAME="$(read_env_var IMAGE_NAME)"
    CONTAINER_NAME="${CONTAINER_NAME:-gameserver}"
    IMAGE_NAME="${IMAGE_NAME:-gameserver:latest}"
}

# Build the Docker image
# Cache-freundlich: nur geänderte Layer neu bauen (start.sh-Iterationen dauern
# sonst Minuten). --no-cache nur bei bewusstem Frischbau nötig.
cmd_build() {
    log "Building Docker image (${IMAGE_NAME})..."
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" build
    log "Build complete!"
}

# Start the server
cmd_up() {
    log "Starting ${GAME_NAME} server..."

    # Ersteinrichtung: Save-Ordner wählen (nur interaktiv)
    if [[ -t 0 ]] && [ -z "$(read_env_var SAVES_DIR)" ] && [ ! -f "${ENV_FILE}.saves-internal" ]; then
        log "Ersteinrichtung: Wo sollen Save-Games/Weltdaten liegen?"
        cmd_setup
    fi

    validate_required_env

    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" up -d
    log "Server starting... Use './run.sh logs' to view output."
    local GAME_PORT_EFF
    GAME_PORT_EFF="$(read_env_var GAME_PORT)"
    log "Server wird erreichbar sein auf UDP-Port ${GAME_PORT_EFF:-7777}"
}

# Stop the server
cmd_down() {
    log "Stopping server..."
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" down
    log "Server stopped."
}

# View logs
cmd_logs() {
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" logs -f
}

# Setup-Wizard: Save-Ordner wählen + in .env hinterlegen
cmd_setup() {
    log "=== Setup: Save-Games/Weltdaten-Ordner (${GAME_NAME}) ==="
    echo ""

    local SERVER_SLUG DEFAULT_DIR SAVES_DIR SAVE_CHOICE
    SERVER_SLUG="$(sanitize_name "$(read_env_var SERVER_NAME)")"
    [ -n "${SERVER_SLUG}" ] || SERVER_SLUG="$(sanitize_name "${GAME_NAME}")"
    DEFAULT_DIR="${SAVES_DEFAULT_ROOT}/${GAME_DIRNAME}_${SERVER_SLUG}"

    echo "Standard-Pfad (iCloud-Sync = Online-Backup deiner Welten):"
    echo "  ${DEFAULT_DIR}"
    echo ""
    echo "  [1] Standard-Pfad verwenden   (empfohlen - iCloud-Sync sichert die Welten)"
    echo "  [2] Eigenen Pfad angeben"
    echo "  [3] Projekt-intern (data/saves im Server-Ordner, kein iCloud-Sync)"
    echo ""
    read -r -p "Auswahl [1/2/3, Enter=1]: " SAVE_CHOICE
    SAVE_CHOICE="${SAVE_CHOICE:-1}"

    case "${SAVE_CHOICE}" in
        1)
            SAVES_DIR="${DEFAULT_DIR}"
            ;;
        2)
            read -r -p "Vollständiger Pfad zum Save-Ordner: " SAVES_DIR
            SAVES_DIR="${SAVES_DIR%"${SAVES_DIR##*[![:space:]]}"}"   # trailing spaces weg
            [ -n "${SAVES_DIR}" ] || error "Kein Pfad angegeben."
            ;;
        3)
            SAVES_DIR=""
            ;;
        *)
            warn "Ungültige Auswahl - Standard wird verwendet."
            SAVES_DIR="${DEFAULT_DIR}"
            ;;
    esac

    if [ -n "${SAVES_DIR}" ]; then
        # Gleicher Schutz wie restore/purge: kein System-/Home-Ordner als Save-Pfad
        validate_saves_dir_safety "${SAVES_DIR}"
        if [ ! -d "${SAVES_DIR}" ]; then
            read -r -p "Ordner existiert nicht. Anlegen? (${SAVES_DIR}) (yes/no): " MKDIR_OK
            if [ "${MKDIR_OK}" = "yes" ]; then
                mkdir -p "${SAVES_DIR}"
            else
                log "Setup abgebrochen - Save-Ordner bleibt unverändert."
                return 1
            fi
        fi
        write_env_var SAVES_DIR "${SAVES_DIR}"
        rm -f "${ENV_FILE}.saves-internal" 2>/dev/null || true
        log "Save-Ordner gesetzt: ${SAVES_DIR}"
        log "→ docker-compose.yml mountet diesen Pfad automatisch."

        # Docker-Freigabe (TCC) JETZT interaktiv anstoßen, damit geplante
        # Backups später nicht daran scheitern
        log "Prüfe Docker-Zugriff auf den Ordner (macOS fragt ggf. nach Freigabe)..."
        if docker run --rm -v "${SAVES_DIR}:/probe" alpine sh -c 'touch /probe/.rw-probe 2>/dev/null && rm -f /probe/.rw-probe' >/dev/null 2>&1; then
            log "Docker-Zugriff auf Save-Ordner OK ✓"
        else
            warn "Docker konnte nicht in den Ordner schreiben!"
            warn "Falls macOS nach Freigabe gefragt hat: Docker erlauben und erneut versuchen."
            warn "Test später wiederholen mit: ./run.sh test"
        fi
    else
        write_env_var SAVES_DIR ""
        printf 'internal\n' > "${ENV_FILE}.saves-internal"
        log "Save-Ordner: projekt-intern (${SCRIPT_DIR}/data/saves)"
    fi

    log "Setup abgeschlossen ✓"
}

# Alte Backups aufräumen (behält die BACKUP_KEEP neuesten jeder Sorte):
#   1. tar.gz-Dateien: Checkpoints (cmd_checkpoint) + pre-update-Backups (cmd_update)
#   2. pre-restore-* Ordner: entstehen nur bei alten Versionen (jetzt: tar.gz) -
#      Aufräumen bleibt als Legacy-Behandlung bestehen
cmd_prune_backups() {
    local BACKUP_DIR="${SCRIPT_DIR}/backups"
    local KEEP="${BACKUP_KEEP}"
    local COUNT

    [ -d "${BACKUP_DIR}" ] || return 0
    [[ "${KEEP}" =~ ^[0-9]+$ ]] || error "BACKUP_KEEP muss eine Zahl sein."

    # Pro Backup-Sorte die neuesten KEEP behalten - sonst würde sich die Menge
    # der täglichen Restart-Backups die Update-/Checkpoint-Backups aus dem
    # Zeitfenster drängen. Legacy-Namenskonvention <game-id>-backup-* ebenfalls.
    prune_tar_family() {
        local PATTERN="$1" COUNT_F=0 FILE
        while IFS=$'\t' read -r _ FILE; do
            COUNT_F=$((COUNT_F + 1))
            if (( COUNT_F > KEEP )); then
                rm -f -- "${FILE}"
                log "Altes Backup entfernt (${PATTERN%%.tar.gz}): $(basename "${FILE}")"
            fi
        done < <(
            find "${BACKUP_DIR}" -maxdepth 1 -type f -name "${PATTERN}" -print0 2>/dev/null \
                | xargs -0 stat -f '%m%t%N' 2>/dev/null \
                | sort -rn
        )
    }

    prune_tar_family "pre-update-*.tar.gz"
    prune_tar_family "pre-restart-*.tar.gz"
    prune_tar_family "pre-restore-*.tar.gz"
    prune_tar_family "${GAME_ID}-backup-*.tar.gz"

    COUNT=0
    while IFS=$'\t' read -r _ DIR; do
        COUNT=$((COUNT + 1))
        if (( COUNT > KEEP )); then
            rm -rf -- "${DIR}"
            log "Altes Backup-Verzeichnis entfernt: $(basename "${DIR}")"
        fi
    done < <(
        find "${BACKUP_DIR}" -maxdepth 1 -type d -name 'pre-restore-*' -print0 2>/dev/null \
            | xargs -0 stat -f '%m%t%N' 2>/dev/null \
            | sort -rn
    )
}

# Server starten und verifizieren (mit Wiederholungsversuchen).
# Gemeinsamer Pfad von update + daily-restart: geplante Läufe brauchen einen
# BEWEISEN aktiven Container am Ende (Lehre 23.09: kein OK ohne Artefakt).
start_server_verified() {
    if ! cmd_up; then
        warn "Start fehlgeschlagen - letzter Versuch..."
        sleep 5
        ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" up -d \
            || error "Container startet nicht - bitte './run.sh logs' prüfen."
    fi

    # Verifizieren
    sleep 20
    if ! docker ps --format '{{.Names}}' | grep -Fxq "${CONTAINER_NAME}"; then
        warn "Container nicht aktiv - letzter Versuch..."
        ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" up -d || true
        sleep 20
        if ! docker ps --format '{{.Names}}' | grep -Fxq "${CONTAINER_NAME}"; then
            error "Container startet nicht - bitte './run.sh logs' prüfen."
        fi
    fi
}

# ============================================================================
# Update-Check (check-first, portiert aus RS-Live 13.10): DepotDownloader
# ladet IMMER zuerst das aktuelle Manifest. Wir vergleichen diese ID mit dem
# letzten bekannten Stand (.last-known-manifest):
#   gleich  -> kein Update -> Server bleibt an (kein unnötiger Neustart!)
#   anders  -> Update da  -> normaler update-Flow (Backup -> Stop -> Start)
# Technik: kurzlebiger Wegwerf-Container aus dem Projekt-Image; bricht
# SOBALD die Manifest-ID im Log steht ab (kill nach Fund, max 60s) -
# es wird nur das Manifest gelesen, KEINE Spiel-Dateien.
# ============================================================================
KNOWN_MANIFEST_FILE="${SCRIPT_DIR}/.last-known-manifest"

# Fragt Steam nach dem AKTUELLEN Manifest-Stand (ohne den Server anzuhalten!)
# und gibt die Manifest-ID auf stdout aus; leer = Check fehlgeschlagen.
probe_latest_manifest() {
    local PROBE_LOG="${SCRIPT_DIR}/logs/manifest-probe.log"
    local PROBE_ID="" APPID DEPOT IMAGE DPID

    APPID="$(read_env_var STEAM_APPID)"
    APPID="${APPID:-443030}"
    DEPOT="$(read_env_var CONAN_DEPOT)"
    DEPOT="${DEPOT:-443032}"
    IMAGE="$(read_env_var IMAGE_NAME)"
    IMAGE="${IMAGE:-conanexiles-server:latest}"

    mkdir -p "${SCRIPT_DIR}/logs"
    docker run --rm --name "manifest-probe-$$" \
        --entrypoint /depotdownloader/DepotDownloader \
        "${IMAGE}" \
        -app "${APPID}" \
        -depot "${DEPOT}" \
        -os linux \
        -dir /tmp/manifest-probe \
        -validate > "${PROBE_LOG}" 2>&1 &
    DPID=$!

    PROBE_ID=""
    for _ in $(seq 1 60); do
        PROBE_ID="$(grep -m1 -oE 'manifest [0-9]{15,25}' "${PROBE_LOG}" 2>/dev/null \
            | grep -oE '[0-9]{15,25}' | head -n1 || true)"
        [ -n "${PROBE_ID}" ] && break
        sleep 1
    done
    # Fix 03.10 (Beweis 25.09): 'docker kill' verunreinigt die Ausgabe —
    # >/dev/null 2>&1 ist PFLICHT.
    docker kill "manifest-probe-$$" >/dev/null 2>&1 || true
    wait "${DPID}" 2>/dev/null || true

    if [ -z "${PROBE_ID}" ]; then
        return 1
    fi
    printf '%s\n' "${PROBE_ID}"
    return 0
}

# FALSCH-POSITIV-BRILLE: gültige Manifest-ID = 16-19 Ziffen. Buchstaben/
# Bindestriche = Schrott (z. B. Containername) — Reset auf bewiesenen Stand
# aus last-run.log statt stündlichen Fehlalarm.
sanitize_known_manifest() {
    local KMF_VAL PROVEN
    KMF_VAL="$(cat "${KNOWN_MANIFEST_FILE}" 2>/dev/null | head -n1 || true)"
    if [[ "${KMF_VAL}" =~ ^[0-9]{16,19}$ ]]; then
        printf '%s\n' "${KMF_VAL}"
        return 0
    fi
    PROVEN="$(grep -m1 -oE 'Already have manifest [0-9]{15,25}' \
        "${SCRIPT_DIR}/data/server-files/.DepotDownloader/last-run.log" 2>/dev/null \
        | grep -oE '[0-9]{15,25}' | head -n1 || true)"
    if [ -n "${PROVEN}" ]; then
        printf '%s\n' "${PROVEN}" > "${KNOWN_MANIFEST_FILE}"
        warn "Manifest-Referenz war verunreinigt (${KMF_VAL:-leer}) - auf bewiesenen Stand ${PROVEN} zurückgesetzt."
        printf '%s\n' "${PROVEN}"
        return 0
    fi
    return 1
}

check_for_game_update() {
    local LATEST KNOWN

    log "Prüfe auf Spiel-Update (Manifest-Abgleich via DepotDownloader)..."
    LATEST="$(probe_latest_manifest || true)"

    # LATEST hart validieren BEVOR etwas geschrieben wird
    LATEST="$(printf '%s\n' "${LATEST}" | head -n1 | grep -oE '^[0-9]{16,19}$' || true)"
    if [ -z "${LATEST}" ]; then
        warn "Manifest-Check lieferte keine gültige ID - Details: ${SCRIPT_DIR}/logs/manifest-probe.log"
        return 2
    fi

    KNOWN="$(sanitize_known_manifest || true)"
    log "Aktueller Steam-Stand: ${LATEST} | Bekannt: ${KNOWN:-keiner}"

    if [ -z "${KNOWN}" ]; then
        printf '%s\n' "${LATEST}" > "${KNOWN_MANIFEST_FILE}"
        log "Erste Referenz gespeichert (kein Zwangs-Update beim ersten Check)."
        return 1
    fi

    if [ "${LATEST}" != "${KNOWN}" ]; then
        printf '%s\n' "${LATEST}" > "${KNOWN_MANIFEST_FILE}"
        log "NEUER MANIFEST-STAND ERKANNT: ${KNOWN} -> ${LATEST}"
        return 0
    fi

    log "Kein neues Update (Steam-Stand unverändert)."
    return 1
}

# Prüft auf Spiel-Update OHNE den Server anzuhalten (nur Manifest-Abgleich)
cmd_check_update() {
    wait_for_docker
    local RC=0
    check_for_game_update || RC=$?
    if [ "${RC}" -eq 0 ]; then
        log "Ein Update ist verfügbar! Anwenden mit: ./run.sh update"
    elif [ "${RC}" -eq 1 ]; then
        log "Kein Update verfügbar - Server ist auf dem aktuellen Stand."
    else
        warn "Check fehlgeschlagen - Details: ${SCRIPT_DIR}/logs/manifest-probe.log"
        return 2
    fi
}

# Haupt-Update: Backup -> Stop -> Start (nur wenn der Server läuft;
# ein bewusst gestoppter Server bleibt gestoppt - der Nachlauf soll
# niemanden überraschend wecken).
# CHECK-FIRST (13.10): Neustart NUR bei echtem Manifest-Wechsel (oder force).
# Das Spiel-Update selbst läuft beim CONTAINER-START (UPDATE_ON_START=true
# -> scripts/start.sh -> DepotDownloader). Ein 'docker compose build' würde
# nur Runtime-Layer neu bauen (reine Wartezeit, kein Spiel-Update).
cmd_update() {
    local BACKUP_TAR=""
    local FORCE="${1:-}"

    wait_for_docker

    if ! docker ps --format '{{.Names}}' | grep -Fxq "${CONTAINER_NAME}"; then
        log "Server läuft nicht - kein Update nötig. Start mit './run.sh up'."
        return 0
    fi

    if [ "${FORCE}" != "force" ]; then
        local CHECK_RC=0
        check_for_game_update || CHECK_RC=$?
        if [ "${CHECK_RC}" -eq 1 ]; then
            log "Kein Update nötig - Server bleibt ungestörtert laufen."
            return 0
        elif [ "${CHECK_RC}" -eq 2 ]; then
            warn "Update-Check fehlgeschlagen - Server bleibt AN, kein Neustart ohne Beweis."
            warn "Manuell erzwingen: ./run.sh update force"
            return 2
        fi
        log "Update bestätigt - führe Backup + Neustart durch."
    else
        log "Erzwungener Update-Lauf (--force) - Backup + Neustart."
    fi

    # Pflicht-Variablen VOR dem Stoppen prüfen (Server läuft sonst nicht wieder an)
    validate_required_env

    # Backup saves before update (tar.gz via Docker - launchd-sicher)
    BACKUP_TAR="${SCRIPT_DIR}/backups/pre-update-$(date +%Y%m%d-%H%M%S)-$$.tar.gz"
    if ! backup_saves_targz "${BACKUP_TAR}"; then
        # Lehre 03.10: Kein Neustart ohne rettendes Backup — besser das
        # Update wartet einen Zyklus, als Saves blind zu riskieren.
        error "Backup fehlgeschlagen/zu klein — Abbruch OHNE Neustart (Server bleibt AN). Erst Saves prüfen!"
    fi
    log "Saves backed up to ${BACKUP_TAR}"

    # Stoppen (sauber, inkl. Netzwerk)
    cmd_down || warn "compose down meldete Fehler - fahre fort."

    # Neu starten - Spiel-Update zieht beim Start
    log "Starte Server neu (Spiel-Update läuft beim Start)..."
    start_server_verified

    cmd_prune_backups
    log "Update abgeschlossen. Server läuft wieder."
}

# Server status
cmd_status() {
    echo -e "${BLUE}=== Server Status (${GAME_NAME}) ===${NC}"
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" ps

    echo ""
    echo -e "${BLUE}=== Container Stats ===${NC}"
    docker stats --no-stream "${CONTAINER_NAME}" 2>/dev/null || echo "Container not running"

    echo ""
    echo -e "${BLUE}=== Save-Ordner ===${NC}"
    echo "  $(saves_dir_effective)"
}

# Restart server (beweist am Ende den laufenden Container)
cmd_restart() {
    log "Restarting server..."
    cmd_down || true
    sleep 2
    start_server_verified
    log "Server läuft wieder."
}

# Täglicher Restart (LaunchAgent): Backup -> Stop -> Start. Frischt den Server
# ab (Memory/Session-Leaks) und läuft UNABHÄNGIG vom Spiel-Update.
# Nur wenn der Server läuft - ein bewusst gestoppter Server bleibt gestoppt
# (gleiche Regel wie cmd_update).
cmd_daily_restart() {
    wait_for_docker

    if ! docker ps --format '{{.Names}}' | grep -Fxq "${CONTAINER_NAME}"; then
        log "Server läuft nicht - kein Restart nötig (gestoppte Server bleiben gestoppt)."
        return 0
    fi

    # Pflicht-Variablen VOR dem Stoppen prüfen (Server läuft sonst nicht wieder an)
    validate_required_env

    # Saves vor dem Stop sichern (tar.gz via Docker - launchd-sicher)
    local BACKUP_TAR="${SCRIPT_DIR}/backups/pre-restart-$(date +%Y%m%d-%H%M%S)-$$.tar.gz"
    if backup_saves_targz "${BACKUP_TAR}"; then
        log "Saves backed up to ${BACKUP_TAR}"
    else
        warn "Backup fehlgeschlagen - Restart wird fortgesetzt (Vorsicht!)."
    fi

    log "Täglicher Restart (Backup -> Stop -> Start)..."
    cmd_down || warn "compose down meldete Fehler - fahre fort."
    sleep 2
    start_server_verified

    cmd_prune_backups
    log "Täglicher Restart abgeschlossen. Server läuft wieder."
}

# Create backup of saves (auch vom Backup-LaunchAgent aufgerufen)
cmd_checkpoint() {
    local BACKUP_DIR="${SCRIPT_DIR}/backups"
    local TIMESTAMP
    TIMESTAMP=$(date +%Y%m%d-%H%M%S)
    local BACKUP_PATH="${BACKUP_DIR}/${GAME_ID}-backup-${TIMESTAMP}.tar.gz"

    # Docker ggf. selbst starten (Backup läuft sonst TCC-gefährdet über bash)
    wait_for_docker

    mkdir -p "${BACKUP_DIR}"

    log "Creating backup: $(basename "${BACKUP_PATH}")"
    if backup_saves_targz "${BACKUP_PATH}"; then
        log "Backup created: ${BACKUP_PATH}"

        echo ""
        echo -e "${BLUE}=== Recent Backups ===${NC}"
        ls -lh "${BACKUP_DIR}"/*.tar.gz 2>/dev/null | tail -5 || echo "No backups found."
        cmd_prune_backups
    else
        error "Backup fehlgeschlagen."
    fi
}

# List backups
cmd_backups() {
    local BACKUP_DIR="${SCRIPT_DIR}/backups"

    if [ -d "${BACKUP_DIR}" ]; then
        echo -e "${BLUE}=== Available Backups ===${NC}"
        ls -lht "${BACKUP_DIR}"/*.tar.gz 2>/dev/null || echo "No backups found."
    else
        echo "No backup directory found."
    fi
    echo ""
    echo -e "${BLUE}=== Save-Ordner ===${NC}"
    echo "  $(saves_dir_effective)"
}

# Restore saves from backup - INTERAKTIV (Terminal hat die Freigaben für
# geschützte Save-Ordner; niemals aus geplanten Läufen benutzen!).
# Ablauf: Datei prüfen -> Bestätigung -> Server stoppen -> aktuelle Saves
# sichern -> Zielpfad-Sicherheitsprüfung -> Ziel leeren -> entpacken
cmd_restore() {
    local BACKUP_DIR="${SCRIPT_DIR}/backups"

    if [ -z "${1:-}" ]; then
        echo -e "${BLUE}=== Available Backups ===${NC}"
        ls -lht "${BACKUP_DIR}"/*.tar.gz 2>/dev/null || error "No backups found."
        echo ""
        echo "Usage: ./run.sh restore <backup-filename>"
        return 1
    fi

    local BACKUP_FILE="${BACKUP_DIR}/$1"

    if [ ! -f "${BACKUP_FILE}" ]; then
        error "Backup not found: ${BACKUP_FILE}"
    fi

    log "Restoring from backup: $1"

    read -r -p "This will OVERWRITE current saves. Continue? (yes/no): " CONFIRM
    if [ "${CONFIRM}" != "yes" ]; then
        log "Restore cancelled."
        return 0
    fi

    if docker ps --format "{{.Names}}" | grep -Fxq "${CONTAINER_NAME}"; then
        warn "Server is running. Stopping first..."
        cmd_down
    fi

    # Aktuelle Saves sichern (tar.gz, launchd-sicher via Docker)
    local CURRENT_BACKUP="${BACKUP_DIR}/pre-restore-$(date +%Y%m%d-%H%M%S)-$$"
    if backup_saves_targz "${CURRENT_BACKUP}.tar.gz"; then
        log "Current saves backed up to ${CURRENT_BACKUP}.tar.gz"
    else
        warn "Konnte aktuelle Saves nicht sichern - Restore bricht ab."
        return 1
    fi

    local SAVES_TARGET
    SAVES_TARGET="$(saves_dir_effective)"
    validate_saves_dir_safety "${SAVES_TARGET}"
    rm -rf "${SAVES_TARGET}"
    restore_saves_targz "${BACKUP_FILE}"

    log "Restore complete! Start server with './run.sh up'"
}

# Eine LaunchAgent-Plist schreiben + in gui-Domain laden (kein sudo)
install_agent_plist() {
    # INTERVAL (optional, 5. Parameter): gesetzt = StartInterval-Modus (alle N
    # Sekunden, z. B. stündlicher Update-Check); leer = StartCalendarInterval
    # (täglich zu HOUR:MINUTE). Beides ist launchd-nativ.
    local LABEL="$1" SUBCOMMAND="$2" HOUR="$3" MINUTE="$4" INTERVAL="${5:-}"
    local PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
    local SCHEDULE_BLOCK

    if [ -n "${INTERVAL}" ]; then
        SCHEDULE_BLOCK="    <key>StartInterval</key>
    <integer>${INTERVAL}</integer>"
    else
        SCHEDULE_BLOCK="    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>${HOUR}</integer>
        <key>Minute</key>
        <integer>${MINUTE}</integer>
    </dict>"
    fi

    cat > "${PLIST_PATH}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${SCRIPT_DIR}/run.sh</string>
        <string>${SUBCOMMAND}</string>
    </array>

    <key>WorkingDirectory</key>
    <string>${SCRIPT_DIR}</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/Applications/Docker.app/Contents/Resources/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>HOME</key>
        <string>${HOME}</string>
    </dict>

${SCHEDULE_BLOCK}

    <key>StandardOutPath</key>
    <string>${LOG_DIR}/$(basename "${LABEL}").out.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR}/$(basename "${LABEL}").err.log</string>

    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>
PLIST

    plutil -lint "${PLIST_PATH}" || error "Ungültige LaunchAgent-Plist: ${PLIST_PATH}"

    launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "${PLIST_PATH}"
    launchctl enable "gui/$(id -u)/${LABEL}"

    if launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1; then
        log "LaunchAgent installiert und geladen ✓  ${LABEL}"
    else
        error "LaunchAgent konnte nicht geladen werden: ${LABEL}"
    fi
}

# Installiert beide Automatik-Agents (Backup + Update) und räumt alte tote
# Jobs weg (generischer Sweep über LEGACY_PATTERNS aus game.conf).
cmd_schedule() {
    log "Installing automatic schedules (LaunchAgents, gui/UID) - ${GAME_NAME}..."

    command -v plutil >/dev/null 2>&1 || error "plutil fehlt (macOS Command Line Tools installieren)."
    command -v launchctl >/dev/null 2>&1 || error "launchctl fehlt (unmoeglich auf macOS)."
    mkdir -p "${HOME}/Library/LaunchAgents" "${LOG_DIR}"

    # --- Alte, tote Jobs entfernen (generischer Zombie-Sweep) ---
    # Kommas im Muster werden zu Regex-Alternativen ('a,b' -> 'a|b')
    local LEGACY_E
    LEGACY_E="$(printf '%s' "${LEGACY_PATTERNS}" | tr ',' '|')"
    log "Raeume alte toten Jobs auf (Muster: ${LEGACY_E})..."

    for SYSTEM_PLIST in /Library/LaunchDaemons/*.plist; do
        if [ -f "${SYSTEM_PLIST}" ] && grep -qiE "${LEGACY_E}" "${SYSTEM_PLIST}" 2>/dev/null; then
            SYSTEM_LABEL="$(basename "${SYSTEM_PLIST}" .plist)"
            log "  System-Job gefunden: ${SYSTEM_LABEL} - entferne (sudo-Passwort kann kommen)..."
            sudo launchctl bootout "system/${SYSTEM_LABEL}" 2>/dev/null || true
            sudo launchctl unload "${SYSTEM_PLIST}" 2>/dev/null || true
            sudo rm -f "${SYSTEM_PLIST}"
            log "  Entfernt ✓"
        fi
    done

    for USER_PLIST in "${HOME}/Library/LaunchAgents/"*.plist; do
        if [ -f "${USER_PLIST}" ] \
            && [ "$(basename "${USER_PLIST}" .plist)" != "${AGENT_LABEL}" ] \
            && [ "$(basename "${USER_PLIST}" .plist)" != "${AGENT_LABEL_BACKUP}" ] \
            && [ "$(basename "${USER_PLIST}" .plist)" != "${AGENT_LABEL_RESTART}" ] \
            && grep -qiE "${LEGACY_E}" "${USER_PLIST}" 2>/dev/null; then
            USER_LABEL="$(basename "${USER_PLIST}" .plist)"
            launchctl bootout "gui/$(id -u)/${USER_LABEL}" 2>/dev/null || true
            rm -f "${USER_PLIST}"
            log "  User-Agent (Zombie) entfernt: ${USER_LABEL} ✓"
        fi
    done

    # --- TCC-Hartprüfung: In geschützten Ordnern stirbt der geplante Lauf.
    # Besonderer Hinweis, wenn es die Framework-VORLAGE ist (Verwechslungs-Fall).
    case "${SCRIPT_DIR}" in
        /Users/*/Documents/*|/Users/*/Desktop/*|/Users/*/Downloads/*)
            if [ -f "${SCRIPT_DIR}/new-game.sh" ]; then
                error "Dies ist die Framework-VORLAGE - hier gehört kein Zeitplan hin.
Neues Spiel-Projekt anlegen: ./new-game.sh
Danach in dessen Ordner './run.sh schedule' ausführen."
            fi
            error "Projekt liegt in einem TCC-geschuetzten Ordner (${SCRIPT_DIR}).
Geplante launchd-Laeufe bekommen dort 'Operation not permitted' (bewiesen am alten Daemon).
Sauberste Loesung: Projektordner nach /Users/Shared/Docker/ verschieben (nicht geschuetzt),
dann hier erneut './run.sh schedule' ausfuehren."
            ;;
    esac

    # --- Zeiten prüfen (launchd frisst Schrott sonst lautlos nicht mal) ---
    local T_VAL
    local HOUR_KEYS=("${BACKUP_HOUR}" "${UPDATE_HOUR}")
    local MINUTE_KEYS=("${BACKUP_MINUTE}" "${UPDATE_MINUTE}")
    if [ "${RESTART_ENABLED:-true}" = "true" ]; then
        HOUR_KEYS+=("${RESTART_HOUR}")
        MINUTE_KEYS+=("${RESTART_MINUTE}")
    fi
    for T_VAL in "${HOUR_KEYS[@]}"; do
        [[ "${T_VAL}" =~ ^[0-9]+$ ]] && [ "${T_VAL}" -le 23 ] || error "Stunde muss eine Zahl 0-23 sein ('$T_VAL')."
    done
    for T_VAL in "${MINUTE_KEYS[@]}"; do
        [[ "${T_VAL}" =~ ^[0-9]+$ ]] && [ "${T_VAL}" -le 59 ] || error "Minute muss eine Zahl 0-59 sein ('$T_VAL')."
    done

    # Führende Nullen weg ("05"->"5"): launchd-XML-Integer vermeiden;
    # 10#-Prefix, damit "08"/"09" nicht als (ungültige) Oktale gelten.
    # Validation hat oben digits-only bewiesen - Arithmetik ist hier sicher.
    BACKUP_HOUR=$((10#${BACKUP_HOUR:-0})); BACKUP_MINUTE=$((10#${BACKUP_MINUTE:-0}))
    UPDATE_HOUR=$((10#${UPDATE_HOUR:-0})); UPDATE_MINUTE=$((10#${UPDATE_MINUTE:-0}))
    if [ "${RESTART_ENABLED:-true}" = "true" ]; then
        RESTART_HOUR=$((10#${RESTART_HOUR:-4})); RESTART_MINUTE=$((10#${RESTART_MINUTE:-30}))
    fi

    # --- Deaktivierte Agenten entfernen, falls sie schon installiert waren
    # (RESTART_ENABLED=false beim Re-Schedule darf den Restart-Agent nicht
    #  am Leben lassen - sonst feuert ein Ghost täglich weiter) ---
    if [ "${RESTART_ENABLED:-true}" != "true" ]; then
        if launchctl print "gui/$(id -u)/${AGENT_LABEL_RESTART}" >/dev/null 2>&1 || [ -f "${HOME}/Library/LaunchAgents/${AGENT_LABEL_RESTART}.plist" ]; then
            launchctl bootout "gui/$(id -u)/${AGENT_LABEL_RESTART}" 2>/dev/null || true
            rm -f "${HOME}/Library/LaunchAgents/${AGENT_LABEL_RESTART}.plist"
            log "Restart-Agent entfernt (in game.conf deaktiviert) ✓"
        fi
    fi

    # --- Agents installieren (Zeiten aus game.conf) ---
    # UPDATE_CHECK_HOURS (aus .env): gesetzt + Zahl > 0 = Update-Prüfung alle N
    # Stunden (StartInterval-Modus; läuft './run.sh update' = check-first:
    # Server bleibt an außer echtes Update). Leer = tägliche Uhrzeit.
    local UCH
    UCH="$(read_env_var UPDATE_CHECK_HOURS)"
    case "${UCH}" in ''|*[!0-9]*) UCH="" ;; esac
    [ "${UCH:-0}" -gt 0 ] 2>/dev/null || UCH=""

    if [ -n "${UCH}" ]; then
        install_agent_plist "${AGENT_LABEL}" "update" "" "" "$((UCH * 3600))"
    else
        install_agent_plist "${AGENT_LABEL}" "update" "${UPDATE_HOUR}" "${UPDATE_MINUTE}"
    fi
    install_agent_plist "${AGENT_LABEL_BACKUP}" "checkpoint" "${BACKUP_HOUR}" "${BACKUP_MINUTE}"
    if [ "${RESTART_ENABLED:-true}" = "true" ]; then
        install_agent_plist "${AGENT_LABEL_RESTART}" "daily-restart" "${RESTART_HOUR}" "${RESTART_MINUTE}"
    fi

    log ""
    log "Zeitpläne (gui-Domain, LaunchAgents):"
    log "  Backup:   täglich $(printf '%02d:%02d' "${BACKUP_HOUR}" "${BACKUP_MINUTE}") Uhr (Saves-Checkpoint)"
    if [ -n "${UCH}" ]; then
        log "  Update:   alle ${UCH} Stunde(n) (Check-first: prüft Manifest, Neustart nur bei echtem Update)"
    else
        log "  Update:   täglich $(printf '%02d:%02d' "${UPDATE_HOUR}" "${UPDATE_MINUTE}") Uhr (Check-first: Neustart nur bei echtem Update)"
    fi
    if [ "${RESTART_ENABLED:-true}" = "true" ]; then
        log "  Restart:  täglich $(printf '%02d:%02d' "${RESTART_HOUR}" "${RESTART_MINUTE}") Uhr (frischer Restart - nur wenn laufend)"
    else
        log "  Restart:  deaktiviert (RESTART_ENABLED=false in game.conf)"
    fi
    log "Testen des geplanten Wegs:  ./run.sh schedule-run [update|restart|backup]  (async, Logs danach prüfen)"
    log "Status:                     ./run.sh schedule-status"
}

# Deinstalliere die LaunchAgents
cmd_unschedule() {
    log "Removing automatic schedules..."

    for LABEL in "${AGENT_LABEL}" "${AGENT_LABEL_BACKUP}" "${AGENT_LABEL_RESTART}"; do
        launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
        rm -f "${HOME}/Library/LaunchAgents/${LABEL}.plist"
        log "LaunchAgent entfernt: ${LABEL} ✓"
    done
}

# Status der LaunchAgents anzeigen
cmd_schedule_status() {
    local UID_N
    UID_N="$(id -u)"

    local STATUS_LABELS=("${AGENT_LABEL}" "${AGENT_LABEL_BACKUP}")
    if [ "${RESTART_ENABLED:-true}" = "true" ]; then
        STATUS_LABELS+=("${AGENT_LABEL_RESTART}")
    fi

    for LABEL in "${STATUS_LABELS[@]}"; do
        echo ""
        log "LaunchAgent-Status (${LABEL}):"
        if launchctl print "gui/${UID_N}/${LABEL}" >/dev/null 2>&1; then
            log "Agent ist geladen ✓"
            launchctl print "gui/${UID_N}/${LABEL}" | grep -E 'state|program ' || true
        else
            warn "LaunchAgent ist NICHT geladen. Installieren: ./run.sh schedule"
        fi
    done

    echo ""
    log "Update-Läufe (${LOG_DIR}/$(basename "${AGENT_LABEL}").out.log):"
    tail -20 "${LOG_DIR}/$(basename "${AGENT_LABEL}").out.log" 2>/dev/null || echo "  (noch keine)"
    echo ""
    log "Update-Fehler (${LOG_DIR}/$(basename "${AGENT_LABEL}").err.log):"
    tail -10 "${LOG_DIR}/$(basename "${AGENT_LABEL}").err.log" 2>/dev/null || echo "  (keine)"

    # Restart-Tails nur zeigen, wenn der Agent aktiviert ist
    if [ "${RESTART_ENABLED:-true}" = "true" ]; then
        echo ""
        log "Restart-Läufe (${LOG_DIR}/$(basename "${AGENT_LABEL_RESTART}").out.log):"
        tail -20 "${LOG_DIR}/$(basename "${AGENT_LABEL_RESTART}").out.log" 2>/dev/null || echo "  (noch keine)"
        echo ""
        log "Restart-Fehler (${LOG_DIR}/$(basename "${AGENT_LABEL_RESTART}").err.log):"
        tail -10 "${LOG_DIR}/$(basename "${AGENT_LABEL_RESTART}").err.log" 2>/dev/null || echo "  (keine)"
    fi

    echo ""
    log "Backup-Läufe (${LOG_DIR}/$(basename "${AGENT_LABEL_BACKUP}").out.log):"
    tail -10 "${LOG_DIR}/$(basename "${AGENT_LABEL_BACKUP}").out.log" 2>/dev/null || echo "  (noch keine)"
}

# Startet den geplanten Weg SOFORT (echter Test des Autoupdate-Pfads).
# 'kickstart -p' wartet NICHT auf das Ende - der Update läuft async.
cmd_schedule_run() {
    local UID_N
    UID_N="$(id -u)"

    local WHICH="${1:-update}"
    local RUNNING
    case "${WHICH}" in
        update)                RUNNING="${AGENT_LABEL}" ;;
        restart|daily-restart) RUNNING="${AGENT_LABEL_RESTART}" ;;
        backup|checkpoint)     RUNNING="${AGENT_LABEL_BACKUP}" ;;
        *)                     error "Unbekannter Agent '${WHICH}' - erlaubt: update, restart, backup." ;;
    esac

    if ! launchctl print "gui/${UID_N}/${RUNNING}" >/dev/null 2>&1; then
        error "LaunchAgent ist nicht installiert. Erst: ./run.sh schedule"
    fi
    log "Starte geplanten Lauf (${WHICH}) JETZT (läuft async im Hintergrund)..."
    launchctl kickstart -p "gui/${UID_N}/${RUNNING}" || error "kickstart fehlgeschlagen."
    log "Lauf wurde angestoßen. Fortschritt/Fertig-Status prüfen mit:"
    log "  ./run.sh schedule-status"
    log "  tail -40 ${LOG_DIR}/$(basename "${RUNNING}").out.log"
}

# Teste die Umgebung (sinnvoll vor ./run.sh schedule)
cmd_test() {
    log "Testing environment (${GAME_NAME})..."

    command -v bash >/dev/null 2>&1 || error "bash fehlt."
    command -v docker >/dev/null 2>&1 || error "docker fehlt im PATH: ${PATH}"
    command -v plutil >/dev/null 2>&1 || error "plutil fehlt (macOS Command Line Tools installieren)."

    [ -f "${COMPOSE_FILE}" ] || error "docker-compose.yml fehlt: ${COMPOSE_FILE}"

    # Pflicht-Variablen früh prüfen (mit klarer Meldung statt späterem Stillstand)
    validate_required_env

    # TCC-Prognose: In geschützten Ordnern wird der geplante Lauf sterben.
    case "${SCRIPT_DIR}" in
        /Users/*/Documents/*|/Users/*/Desktop/*|/Users/*/Downloads/*)
            warn "Projekt liegt in TCC-geschuetztem Ordner - geplante Läufe brauchen eine Freigabe."
            warn "Sauberste Loesung: Projekt nach /Users/Shared/Docker/ verschieben."
            ;;
        *)
            local TCC_PROBE="${SCRIPT_DIR}/.run-sh-write-test"
            if touch "${TCC_PROBE}" 2>/dev/null; then
                rm -f "${TCC_PROBE}"
                log "Schreibrechte im Projektordner OK ✓"
            else
                error "Keine Schreibrechte im Projektordner: ${SCRIPT_DIR}"
            fi
            ;;
    esac

    # Docker-Zugriff auf den Save-Ordner beweisen (geplante Backups brauchen das)
    local SAVES_TARGET
    SAVES_TARGET="$(saves_dir_effective)"
    if [ -d "${SAVES_TARGET}" ] && docker info >/dev/null 2>&1; then
        if docker run --rm -v "${SAVES_TARGET}:/probe:ro" alpine true >/dev/null 2>&1; then
            log "Docker-Zugriff auf Save-Ordner OK ✓  ${SAVES_TARGET}"
        else
            warn "Docker hat KEINEN Zugriff auf den Save-Ordner (TCC-Freigabe fehlt?)."
            warn "Geplante Backups würden scheitern - einmalig 'Docker' erlauben."
        fi
    fi

    if ! docker info >/dev/null 2>&1; then
        warn "Docker-Daemon nicht erreichbar - Docker Desktop startet evtl. noch."
        warn "Das Update-Skript wartet beim Lauf automatisch (bis zu 300s)."
    fi

    log "Umgebungsprüfung erfolgreich ✓"
    log "Nächster Schritt: ./run.sh schedule (Zeitplan installieren)"
}

# Purge ALL game saves — DANGER! Deletes the configured saves directory.
cmd_purge_saves() {
    log "=== ⚠️  PURGE GAME SAVES (${GAME_NAME}) ==="
    log ""
    echo -e "${RED}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} THIS WILL DELETE ALL GAME SAVES AND WORLD DATA!"
    echo -e "${RED}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} This action CANNOT be undone!"
    echo ""

    local SAVES_DIR
    SAVES_DIR="$(saves_dir_effective)"
    validate_saves_dir_safety "${SAVES_DIR}"

    if [ ! -d "${SAVES_DIR}" ]; then
        warn "No saves directory found at ${SAVES_DIR}"
        warn "Nothing to delete."
        return 0
    fi

    log "The following will be PERMANENTLY DELETED:"
    log "  Directory: ${SAVES_DIR}"
    log "  Contents:"
    ls -lah "${SAVES_DIR}/" 2>/dev/null | tail -n +2 | while read line; do
        log "    ${line}"
    done
    log ""

    read -r -p "Are you ABSOLUTELY SURE? Type 'DELETE' to continue: " CONFIRM1
    if [ "${CONFIRM1}" != "DELETE" ]; then
        log "Purge cancelled."
        return 0
    fi

    read -r -p "Type 'DESTROY ALL SAVES' to confirm permanent deletion: " CONFIRM2
    if [ "${CONFIRM2}" != "DESTROY ALL SAVES" ]; then
        log "Purge cancelled."
        return 0
    fi

    log ""
    log "Creating final backup before purge..."
    cmd_checkpoint

    log ""
    log "Deleting saves directory..."
    rm -rf "${SAVES_DIR}"

    log ""
    log "=== Game Saves Purged ==="
    log "A final backup was created before deletion (see above)."
    log ""
}

# Uninstall everything — but NEVER game saves!
cmd_uninstall() {
    log "=== ${GAME_NAME} - Uninstall ==="
    log ""
    warn "This will remove:"
    warn "  - Docker container '${CONTAINER_NAME}'"
    warn "  - Docker image ${IMAGE_NAME}"
    warn "  - LaunchAgent schedules (if installed)"
    warn ""
    log "Your game saves will be PRESERVED ($(saves_dir_effective))."
    log ""

    read -r -p "Are you sure? Type 'yes' to continue: " CONFIRM
    if [ "${CONFIRM}" != "yes" ]; then
        log "Uninstall cancelled."
        return 0
    fi

    log ""
    log "Stopping server (if running)..."
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" down 2>/dev/null || true

    log "Removing Docker container..."
    docker rm -f "${CONTAINER_NAME}" 2>/dev/null || true

    log "Removing Docker images for this project..."
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" rm -f 2>/dev/null || true
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" down --rmi all 2>/dev/null || true

    for LABEL in "${AGENT_LABEL}" "${AGENT_LABEL_BACKUP}" "${AGENT_LABEL_RESTART}"; do
        if launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1; then
            log "Removing LaunchAgent: ${LABEL}..."
            launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
            rm -f "${HOME}/Library/LaunchAgents/${LABEL}.plist"
        fi
    done

    log ""
    log "=== Uninstall Complete ==="
    log ""
    log "Preserved (NOT deleted):"
    log "  - Game saves: $(saves_dir_effective)"
    log "  - Backups:    ${SCRIPT_DIR}/backups/"
    log "  - Config:     ${SCRIPT_DIR}/.env"
    log ""
}

# Show help
cmd_help() {
    cat <<EOF
${GAME_NAME} - Dedicated Game Server (Framework)

Usage: ./run.sh <command> [args]

Commands:
    setup             Save-Ordner wählen (iCloud-Sync empfohlen)
    build             Docker image bauen
    up                Server starten
    down              Server stoppen
    restart           Server neu starten
    daily-restart     Täglicher Restart: Backup -> Stop -> Start (nur wenn laufend)
    logs              Server-Logs (follow mode)
    update            Spiel-Update: Check-first - Neustart nur bei echtem
                      Manifest-Wechsel. Erzwingen: ./run.sh update force
    check-update      Prüft auf Spiel-Update OHNE Neustart (Manifest-Abgleich)
    status            Status + Container-Stats + Save-Ordner
    checkpoint        Saves-Backup erstellen (05:30 automatisch)
    backups           Backups auflisten
    restore           Saves aus Backup wiederherstellen
    uninstall         Container/Images/Schedules entfernen (Saves bleiben!)
    purge-saves       ALLE Saves löschen (DANGER, doppelte Bestätigung)

Automatik (LaunchAgents in deiner Benutzersitzung, gui/UID):
    test              Umgebung prüfen (Docker, plutil, Schreibrechte, Save-Zugriff)
    schedule          Alle Agents installieren (Zeiten via .env/game.conf):
                        - Backup-Agent   täglich 05:30 (Saves-Checkpoint)
                        - Update-Agent   stündlich oder täglich (check-first:
                          Neustart nur bei echtem Manifest-Wechsel)
                        - Restart-Agent  täglich 04:30 (frischer Restart, nur wenn laufend)
    unschedule        Alle Agents entfernen
    schedule-status   Agent-Status + letzte Läufe
    schedule-run [w]  Geplanten Lauf JETZT starten (w = update|restart|backup, async)

Ordner-Konzept:
    - Server-Dateien: ${SCRIPT_DIR}  (unter /Users/Shared/Docker - TCC-frei)
    - Spieldaten:     $(saves_dir_effective)  (iCloud-Sync)

Spiel-Profil: game.conf (GAME_ID, Zeiten, Pflicht-Variablen)
Container:    .env (CONTAINER_NAME, IMAGE_NAME, SAVES_DIR, ...)

EOF
}

# Main
# Lock-Disziplin: acquire_lock NUR hier im Top-Level. update/restart/daily-restart/
# checkpoint/restore rufen intern andere cmd_* auf - ein zweiter Lock dort würde
# sich selbst blockieren. schedule-run (kickstart) landet im jeweiligen Top-Level-
# Befehl (update|daily-restart|checkpoint) und bekommt denselben Schutz.
check_prerequisites

case "${1:-help}" in
    setup)
        cmd_setup
        ;;
    build)
        cmd_build
        ;;
    up|start)
        cmd_up
        ;;
    down|stop)
        cmd_down
        ;;
    restart)
        acquire_lock
        cmd_restart
        ;;
    daily-restart)
        acquire_lock
        cmd_daily_restart
        ;;
    logs)
        cmd_logs
        ;;
    update)
        acquire_lock
        cmd_update "${2:-}"
        ;;
    check-update)
        acquire_lock
        cmd_check_update
        ;;
    status)
        cmd_status
        ;;
    settings)
        OVP="${SCRIPT_DIR}/data/server-files/settings-override.ini"
        log "User-Game-Settings: ${OVP}"
        log "Format: [ServerSettings]-Sektion + key=value; Anwendung je Start; Vorlage: settings-override.example"
        if [ -f "${OVP}" ]; then cat "${OVP}"; else log "(Datei existiert nicht - lege sie an, um Overrides zu setzen)"; fi
        ;;
    checkpoint|backup)
        acquire_lock
        cmd_checkpoint
        ;;
    backups|list-backups)
        cmd_backups
        ;;
    restore)
        shift
        acquire_lock
        cmd_restore "$@"
        ;;
    uninstall|remove)
        acquire_lock
        cmd_uninstall
        ;;
    purge-saves|purge)
        acquire_lock
        cmd_purge_saves
        ;;
    schedule|install-schedule)
        cmd_schedule
        ;;
    unschedule|remove-schedule)
        cmd_unschedule
        ;;
    schedule-status)
        cmd_schedule_status
        ;;
    schedule-run)
        cmd_schedule_run "${2:-update}"
        ;;
    test)
        cmd_test
        ;;
    help|--help|-h|*)
        cmd_help
        ;;
esac