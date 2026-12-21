#!/bin/bash
# =============================================================================
# Dedicated Game Server - Run Script (Framework, spielagnostisch)
# =============================================================================
# Control EVERYTHING through this script: operation, backups, automation.
# Game profile: game.conf  |  container/operation: .env
# Create a new game project: ./new-game.sh  (in the framework folder)
# Author: Waldhüter
# License: MIT (see LICENSE)
# =============================================================================

set -euo pipefail

# Restrictive default umask: generated .env, backups and logs stay private
# (dirs 700, files 600) - nothing world-readable in a multi-user home.
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
ENV_FILE="${SCRIPT_DIR}/.env"
GAME_CONF="${SCRIPT_DIR}/game.conf"

# launchd jobs get no interactive PATH - set it explicitly here
export PATH="/opt/homebrew/bin:/usr/local/bin:/Applications/Docker.app/Contents/Resources/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

LOG_DIR="${SCRIPT_DIR}/logs"
LOCK_DIR="${SCRIPT_DIR}/.run-sh.lock"
LOCK_MAX_AGE=14400
BACKUP_KEEP="${BACKUP_KEEP:-10}"

# Save games/world data: default root (iCloud sync = online backup of the worlds!)
# Project-specific target folder via SAVES_DIR in .env (wizard: ./new-game.sh / ./run.sh setup)
SAVES_DEFAULT_ROOT="${HOME}/Documents/Docker/Dedicated Server"

# Colors - TTY only (log files stay clean)
if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; NC=''
fi

# Log helpers: line with timestamp; warn/error to stderr, error exits
log()   { echo -e "${GREEN}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $1"; }
warn()  { echo -e "${YELLOW}[$(date '+%Y-%m-%d %H:%M:%S')] WARNING:${NC} $1"; }
error() { echo -e "${RED}[$(date '+%Y-%m-%d %H:%M:%S')] ERROR:${NC} $1"; exit 1; }

# --- read game.conf (game profile; written by new-game.sh) ---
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

    # Daily restart: time optional (default 04:30). Missing keys in
    # an older game.conf fall back to the defaults (backward compatible).
    # RESTART_ENABLED=false in game.conf disables the restart agent.
    RESTART_ENABLED="${RESTART_ENABLED:-true}"
    RESTART_HOUR="${RESTART_HOUR:-4}"
    RESTART_MINUTE="${RESTART_MINUTE:-30}"

    # LaunchAgent labels (unique per game)
    AGENT_LABEL="com.waldhueter.${GAME_ID}.update"
    AGENT_LABEL_BACKUP="com.waldhueter.${GAME_ID}.backup"
    AGENT_LABEL_RESTART="com.waldhueter.${GAME_ID}.restart"
    # Legacy patterns for the zombie sweep (optional in game.conf: LEGACY_PATTERNS)
    LEGACY_PATTERNS="${LEGACY_PATTERNS:-${GAME_ID}}"
}

# Read a single value from .env (robust against CR, quotes, '=' in the value)
read_env_var() {
    local KEY="$1"
    grep -E "^${KEY}=" "${ENV_FILE}" 2>/dev/null | head -n1 | cut -d= -f2- \
        | sed -e 's/\r$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Write a value into .env (replace an existing line, otherwise append).
# '|' is the sed delimiter (paths contain spaces/NBSP); '&', '\' and '|' in
# VALUE must be escaped, otherwise the sed replacement breaks.
write_env_var() {
    local KEY="$1" VALUE="$2" ESCAPED
    # Injection guard: a line break in the value would smuggle extra entries
    # into .env (docker-compose env_file reads them as separate variables).
    if [[ "${VALUE}" == *$'\n'* ]] || [[ "${VALUE}" == *$'\r'* ]]; then
        error "Value for ${KEY} contains a line break - rejected."
    fi
    # Only plain uppercase key names: anything else could inject lines or
    # break the sed replace pattern below.
    if ! [[ "${KEY}" =~ ^[A-Z0-9_]+$ ]]; then
        error "Invalid variable name: ${KEY} (allowed: A-Z, 0-9, underscore)."
    fi
    ESCAPED="$(printf '%s' "${VALUE}" | sed -e 's/[\\&|]/\\&/g')"
    if grep -qE "^${KEY}=" "${ENV_FILE}" 2>/dev/null; then
        sed -i '' "s|^${KEY}=.*|${KEY}=\"${ESCAPED}\"|" "${ENV_FILE}"
    else
        printf '\n%s="%s"\n' "${KEY}" "${VALUE}" >> "${ENV_FILE}"
    fi
}

# Make the server name safe for folder/file names
sanitize_name() {
    printf '%s' "$1" | tr ' ' '_' | tr -d '/:*?"<>|' | sed -e 's/\r$//' -e 's/[[:space:]]*$//' || true
}

# Effective saves directory (from .env, otherwise project-internal)
saves_dir_effective() {
    local ENV_SAVES
    ENV_SAVES="$(read_env_var SAVES_DIR)"
    if [ -n "${ENV_SAVES}" ]; then
        printf '%s' "${ENV_SAVES}"
    else
        printf '%s' "${SCRIPT_DIR}/data/saves"
    fi
}

# Wait until Docker Desktop is reachable (starts it itself if needed)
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

# Lock against parallel runs (manual + scheduled)
acquire_lock() {
    # Refused: a live, signallable owner (numeric PID) - ALWAYS, regardless
    # of the lock age (an hours-old run is still RUNNING; a takeover would
    # parallelize two runs). Takeover: a provably dead numeric owner, or a
    # missing/unreadable/non-numeric PID file whose lock is older than
    # LOCK_MAX_AGE (a fresh lock without a readable PID could be another
    # starter mid-write; the retry rounds below close the mkdir race).
    local NOW MTIME AGE OWNER TRIES=0 OWNER_NUMERIC=0
    NOW="$(date +%s)"

    while :; do
        if mkdir "${LOCK_DIR}" 2>/dev/null; then
            printf '%s\n' "$$" > "${LOCK_DIR}/pid"
            trap 'rm -rf -- "${LOCK_DIR}" 2>/dev/null || true' EXIT INT TERM
            return 0
        fi

        MTIME="$(stat -f %m "${LOCK_DIR}" 2>/dev/null || printf '0')"
        AGE=$((NOW - MTIME))
        OWNER="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"

        # Active lock: live, signallable owner - always refused (age-agnostic)
        case "${OWNER}" in
            ''|*[!0-9]*) OWNER_NUMERIC=0 ;;
            *)           OWNER_NUMERIC=1 ;;
        esac
        if [ "${OWNER_NUMERIC}" -eq 1 ] && kill -0 "${OWNER}" 2>/dev/null; then
            error "Ein anderer Lauf ist aktiv (PID ${OWNER}, Lock-Alter ${AGE}s)."
        fi

        # Takeover only when SAFE: dead numeric owner, or unknown owner
        # (no/unreadable/non-numeric PID) on a lock OLDER than LOCK_MAX_AGE.
        # Unknown owner on a FRESH lock: wait - it could be another starter
        # mid-write (its PID then appears and the check above refuses).
        if [ "${OWNER_NUMERIC}" -eq 0 ] && (( AGE <= LOCK_MAX_AGE )); then
            TRIES=$((TRIES + 1))
            if (( TRIES >= 3 )); then
                error "Lock ohne lesbar/gültige PID und zu frisch (${AGE}s, Grenze ${LOCK_MAX_AGE}s) - falls nichts läuft: ${LOCK_DIR} manuell löschen."
            fi
            warn "Lock ohne lesbar/gültige PID (Alter ${AGE}s) - Warteversuch ${TRIES}/3..."
            sleep 0.5
            continue
        fi

        # Stale lock: provably dead owner or past LOCK_MAX_AGE.
        TRIES=$((TRIES + 1))
        if (( TRIES >= 3 )); then
            error "Lock konnte nicht übernommen werden (${TRIES} Versuche, PID ${OWNER:-unbekannt})."
        fi
        warn "Stale Lock (PID ${OWNER:-unbekannt}, Alter ${AGE}s) - Übernahme Versuch ${TRIES}/3..."
        rm -rf -- "${LOCK_DIR}" 2>/dev/null || true
        sleep 0.5
    done
}

# Check required variables from .env (list in game.conf: REQUIRED_ENV, comma-separated)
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

# Verify a freshly written backup before trusting it: readable tar.gz and
# larger than an empty placeholder (> 100 bytes). On failure the broken
# archive is removed, so no half-written file is ever kept.
verify_backup_archive() {
    local DEST="$1" SIZE
    tar -tzf "${DEST}" >/dev/null 2>&1 || {
        warn "Backup-Archiv unlesbar - wird entfernt: ${DEST}"
        rm -f "${DEST}"
        return 1
    }
    SIZE="$(stat -f %z "${DEST}" 2>/dev/null || printf '0')"
    [ "${SIZE}" -gt 100 ] || {
        warn "Backup-Archiv verdächtig klein (${SIZE} Bytes) - wird entfernt: ${DEST}"
        rm -f "${DEST}"
        return 1
    }
    # An empty archive (no entries) is useless as a restore source - reject it
    if ! tar -tzf "${DEST}" 2>/dev/null | grep -q .; then
        warn "Backup-Archiv enthält keine Einträge - wird entfernt: ${DEST}"
        rm -f "${DEST}"
        return 1
    fi
    return 0
}

# Back up saves as tar.gz - via a Docker container (launchd-safe):
# scheduled runs (launchd bash) must NOT write directly into protected folders;
# Docker Desktop only needs its ONE-TIME grant for that.
# Falls back to bash if the image is missing (project-internal path only).
# DEST = full tar.gz path; the archive contains saves relative to SRC.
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

    # Conan: the SQLite DB (game_0.db / game.db) lives inside the saves dir.
    # A tar while the server runs may capture an inconsistent snapshot.
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq "${CONTAINER_NAME}"; then
        if [ -f "${SRC}/game_0.db" ] || [ -f "${SRC}/game.db" ]; then
            warn "Conan: game.db wird live gesichert (Server läuft) - Snapshot ggf. inkonsistent."
        fi
    fi

    if docker images -q "${IMAGE}" 2>/dev/null | grep -q .; then
        # --entrypoint tar is MANDATORY: the image has ENTRYPOINT init.sh
        if docker run --rm --entrypoint tar \
            -v "${SRC}:/src:ro" \
            -v "$(cd "$(dirname "${DEST}")" && pwd):/dst" \
            "${IMAGE}" \
            -czf "/dst/$(basename "${DEST}")" -C /src . 2>/dev/null \
            && verify_backup_archive "${DEST}"; then
            return 0
        fi
        warn "Docker-Backup fehlgeschlagen - versuche direktes tar (funktioniert nur interaktiv!)..."
    fi

    if tar -czf "${DEST}" -C "$(dirname "${SRC}")" "$(basename "${SRC}")" 2>/dev/null \
        && verify_backup_archive "${DEST}"; then
        return 0
    fi
    return 1
}

# Restore saves from a tar.gz (INTERACTIVE - the terminal has the grants;
# never use from scheduled runs!). Understands both tar formats:
# Docker backup (./file…) and older checkpoints (saves/…)
restore_saves_targz() {
    local TAR_FILE="$1" TARGET="$2" TMP TMP_ENTRIES ENTRIES INNER PRE MV_STATUS

    # Screen the archive BEFORE touching anything: readability, a reject list
    # for absolute and relative traversal member names (extraction is already
    # traversal-safe on bsdtar/GNU tar, but a corrupt or hostile archive is
    # rejected here openly instead of silently stripped), plus a reject for
    # symlink/hardlink members (a saves backup is a plain directory tree -
    # link members have no business in it and could point outside the
    # extraction target).
    tar -tzf "${TAR_FILE}" >/dev/null 2>&1 \
        || error "Archiv beschädigt/ungültig: ${TAR_FILE}"
    if tar -tzf "${TAR_FILE}" 2>/dev/null | grep -qE '(^|/)\.\.(/|$)|^/'; then
        error "Archiv enthält Pfad-Traversal-Einträge - abgelehnt: ${TAR_FILE}"
    fi
    if tar -tvzf "${TAR_FILE}" 2>/dev/null | grep -qE '^[lh]'; then
        error "Archiv enthält Symlink-/Hardlink-Einträge - abgelehnt: ${TAR_FILE}"
    fi

    # Temp folder NEXT TO TARGET (not inside it): otherwise the mv loop would
    # trip over its own temp folder
    TMP="${TARGET}.restore-tmp-$$"
    rm -rf "${TMP}"
    mkdir -p "${TARGET}" "${TMP}"
    tar -xzf "${TAR_FILE}" -C "${TMP}" 2>/dev/null \
        || { rm -rf "${TMP}"; error "Tar konnte nicht entpackt werden: ${TAR_FILE}"; }

    # If the archive contains exactly ONE subfolder (old "saves/…" format),
    # move its contents one level up
    ENTRIES="$(ls -A "${TMP}" 2>/dev/null | wc -l | tr -d ' ')"
    if [ "${ENTRIES}" = "1" ]; then
        for INNER in "${TMP}"/* "${TMP}"/.[!.]*; do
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

    # All checks passed and extraction succeeded: only NOW replace the
    # target - rollback-safe swap. mv failure = HALF-restored world, so on
    # failure NOTHING is cleaned up: the temp copy and the pre-restore copy
    # stay on disk for manual recovery (paths are printed in the error).
    PRE="${TARGET}.pre-restore-$$"
    if [ -e "${TARGET}" ]; then
        # rename within the same folder = atomic; on failure nothing changed
        mv "${TARGET}" "${PRE}" \
            || { rm -rf "${TMP}"; error "Ziel konnte nicht zur Seite gelegt werden (Rollback-Kopie gescheitert) - Ziel UNVERÄNDERT gelassen: ${TARGET}"; }
    fi
    mkdir -p "${TARGET}"
    MV_STATUS=0
    TMP_ENTRIES="$(ls -A "${TMP}" 2>/dev/null | head -n1)"
    if [ -n "${TMP_ENTRIES}" ]; then
        ( shopt -s dotglob; mv "${TMP}"/* "${TARGET}/" ) || MV_STATUS=1
    fi
    if [ "${MV_STATUS}" -ne 0 ]; then
        error "Restore: fehlgeschlagen beim mv - ZIEL NICHT aufgeräumt (bitte manuell prüfen):
Alte Inhalte (Rollback-Kopie): ${PRE}
Neue Inhalte (temp, unvollständig): ${TMP}"
    fi
    rm -rf "${PRE}" "${TMP}"
}

# Protection against a misconfigured SAVES_DIR (purge/restore delete that path!).
# $2 (optional) selects the mode:
#   "yes" (default): the path MUST exist and is canonicalized via pwd -P
#       (symlinks resolved) BEFORE the blacklist/depth check; the canonical
#       path is returned on stdout so the caller rm's/mv's the real target.
#   "no": lax mode for a path that may not exist yet (setup wizard) - only
#       the raw-input rules below, no canonicalization.
validate_saves_dir_safety() {
    local S="$1" MUST_EXIST="${2:-yes}" RAW REAL
    RAW="${1%/}"

    # Reject obvious garbage BEFORE anything else: empty input, line breaks,
    # relative paths, '.'/'..' path segments anywhere.
    if [ -z "${RAW}" ]; then
        error "Leerer Save-Pfad (Schutz verweigert) - bitte SAVES_DIR in .env setzen."
    fi
    case "${RAW}" in
        *$'\n'*|*$'\r'*|".."|"."|*"/.."*|"../*")
            error "Unsicherer Save-Pfad (Schutz verweigert): ${S}
Bitte einen dedizierten Unterordner wählen (z. B. ~/Documents/Docker/Dedicated Server/…)."
            ;;
    esac
    case "${RAW}" in
        /*) : ;;
        *)
            error "Save-Pfad muss absolut sein (Schutz verweigert): ${S}"
            ;;
    esac

    if [ "${MUST_EXIST}" = "yes" ]; then
        REAL="$(cd "${RAW}" 2>/dev/null && pwd -P)" \
            || error "SAVES_DIR existiert nicht (oder nicht erreichbar): ${S}"
    else
        REAL="${RAW}"
    fi

    # Blacklist against the RAW path too (macOS symlink edge case: /tmp ->
    # /private/tmp would canonicalize a blacklisted raw path into a form the
    # canonical blacklist alone would miss).
    case "${RAW}" in
        "/"|"/Users"|"/Volumes"|"/System"|"/private"|"/etc"|"/var"|"/usr"|"/bin"|"/sbin"|"/Applications"|"/tmp"|"/opt"|"/home" \
        |"${HOME}"|"${HOME}/Documents"|"${HOME}/Desktop"|"${HOME}/Downloads"|"${HOME}/Library" \
        |"${HOME}/Music"|"${HOME}/Pictures"|"${HOME}/Movies"|"${HOME}/Public"|"${HOME}/Applications")
            error "Unsicherer Save-Pfad (Schutz verweigert): ${REAL}
Bitte einen dedizierten Unterordner wählen (z. B. ~/Documents/Docker/Dedicated Server/…)."
            ;;
    esac
    case "${REAL}" in
        "/"|"/Users"|"/Volumes"|"/System"|"/private"|"/etc"|"/var"|"/usr"|"/bin"|"/sbin"|"/Applications"|"/tmp"|"/opt"|"/home" \
        |"${HOME}"|"${HOME}/Documents"|"${HOME}/Desktop"|"${HOME}/Downloads"|"${HOME}/Library" \
        |"${HOME}/Music"|"${HOME}/Pictures"|"${HOME}/Movies"|"${HOME}/Public"|"${HOME}/Applications")
            error "Unsicherer Save-Pfad (Schutz verweigert): ${REAL}
Bitte einen dedizierten Unterordner wählen (z. B. ~/Documents/Docker/Dedicated Server/…)."
            ;;
    esac
    local SLASHES
    SLASHES="$(printf '%s' "${REAL}" | tr -cd '/' | wc -c | tr -d ' ')"
    if [ "${SLASHES}" -lt 4 ]; then
        error "Save-Pfad zu flach (Schutz): ${REAL} - bitte einen dedizierten Unterordner wählen."
    fi

    # Return the canonical path (strict mode) for the caller to use
    printf '%s' "${REAL}"
}

# Prerequisites: game.conf + .env + docker compose; sets CONTAINER_NAME/IMAGE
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

# Compose interpolation guard (Conan): only on the START path (cmd_up). An
# empty SAVES_DIR is now fine for compose (docker-compose.yml carries the
# ${SAVES_DIR:-./data/saves} fallback), but a first start still deserves a
# clear hint instead of running with an uninitialized saves location.
require_saves_dir_compose() {
    if [ -z "$(read_env_var SAVES_DIR)" ] && [ ! -f "${ENV_FILE}.saves-internal" ]; then
        error "SAVES_DIR ist leer - bitte in ${ENV_FILE} setzen (dedizierter Unterordner, z. B. '~/Documents/Docker/Dedicated Server/ConanExiles_…') oder einmalig interaktiv './run.sh setup' ausführen."
    fi
}

# Build the Docker image
# Cache-friendly: only rebuild changed layers (otherwise start.sh iterations
# take minutes). --no-cache is only needed for a deliberate fresh build.
cmd_build() {
    log "Building Docker image (${IMAGE_NAME})..."
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" build
    log "Build complete!"
}

# Start the server
cmd_up() {
    require_saves_dir_compose
    log "Starting ${GAME_NAME} server..."

    # First-time setup: pick the save folder (interactive only)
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

# Stop the server (no guard: down must also work on a broken SAVES_DIR —
# recovery path; same for logs)
cmd_down() {
    log "Stopping server..."
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" down
    log "Server stopped."
}

# View logs
cmd_logs() {
    # no guard: logs must also work on a broken SAVES_DIR (recovery path)
    ${DOCKER_COMPOSE} -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" logs -f
}

# Setup wizard: pick the save folder + store it in .env
cmd_setup() {
    log "=== Setup: Save-Games/Weltdaten-Ordner (${GAME_NAME}) ==="
    echo ""

    local SERVER_SLUG DEFAULT_DIR SAVES_DIR SAVE_CHOICE LAX_OUT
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
        # Same protection as restore/purge: no system/home folder as the save
        # path (lax mode: the folder may not exist yet, it is created on
        # request below). The lax call's canonical path is not needed here -
        # only the VERDICT, so the stdout output is discarded. On failure the
        # error text is re-emitted to stderr (error() writes to stdout).
        LAX_OUT="$(validate_saves_dir_safety "${SAVES_DIR}" "no")" || {
            printf '%s\n' "${LAX_OUT}" >&2
            error "Ungültiger Save-Pfad (Setup abgebrochen): ${SAVES_DIR}"
        }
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

        # Trigger the Docker grant (TCC) NOW, interactively, so scheduled
        # backups do not fail on it later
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
        # Compose bind (create_host_path: false) needs this folder to exist
        mkdir -p "${SCRIPT_DIR}/data/saves"
        log "Save-Ordner: projekt-intern (${SCRIPT_DIR}/data/saves)"
    fi

    log "Setup abgeschlossen ✓"
}

# Clean up old backups (keeps the BACKUP_KEEP newest of each kind):
#   1. tar.gz files: checkpoints (cmd_checkpoint) + pre-update backups (cmd_update)
#   2. pre-restore-* folders: only created by old versions (now: tar.gz) -
#      the cleanup stays in place as legacy handling
cmd_prune_backups() {
    local BACKUP_DIR="${SCRIPT_DIR}/backups"
    local KEEP="${BACKUP_KEEP}"
    local COUNT

    [ -d "${BACKUP_DIR}" ] || return 0
    [[ "${KEEP}" =~ ^[0-9]+$ ]] || error "BACKUP_KEEP muss eine Zahl sein."

    # Keep the newest KEEP per backup kind - otherwise the number of daily
    # restart backups would push update/checkpoint backups out of the
    # keep window. Legacy naming convention <game-id>-backup-* handled the same way.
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

# Start the server and verify it (with retries).
# Shared path of update + daily-restart: scheduled runs need a
# PROVEN running container at the end - no OK without an artifact.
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
# Update check (check-first, ported from RS-Live on 2026-10-13): DepotDownloader
# ALWAYS fetches the current manifest first. We compare that ID with the
# last known state (.last-known-manifest):
#   same  -> no update -> server stays up (no unnecessary restart!)
#   other -> update due -> normal update flow (backup -> stop -> start)
# Technique: short-lived throwaway container from the project image; aborts
# AS SOON AS the manifest ID appears in the log (kill after the match, max 60s) -
# only the manifest is read, NO game files.
# ============================================================================
KNOWN_MANIFEST_FILE="${SCRIPT_DIR}/.last-known-manifest"

# Asks Steam for the CURRENT manifest state (without stopping the server!)
# and prints the manifest ID to stdout; empty = check failed.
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
    # Fix 2026-10-03 (proof 2026-09-25): 'docker kill' pollutes the output —
    # >/dev/null 2>&1 is MANDATORY.
    docker kill "manifest-probe-$$" >/dev/null 2>&1 || true
    wait "${DPID}" 2>/dev/null || true

    if [ -z "${PROBE_ID}" ]; then
        return 1
    fi
    printf '%s\n' "${PROBE_ID}"
    return 0
}

# Anti-false-positive guard: a valid manifest ID is 16-19 digits. Letters/
# dashes are garbage (e.g. a container name) — reset to the proven state
# from last-run.log instead of hourly false alarms.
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

    # Hard-validate LATEST BEFORE anything is written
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

# Checks for a game update WITHOUT stopping the server (manifest comparison only)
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

# Main update: backup -> stop -> start (only if the server is running;
# a deliberately stopped server stays stopped - the follow-up run should
# not wake anyone unexpectedly).
# CHECK-FIRST (2026-10-13): restart ONLY on a real manifest change (or force).
# The game update itself runs at CONTAINER START (UPDATE_ON_START=true
# -> scripts/start.sh -> DepotDownloader). A 'docker compose build' would
# only rebuild runtime layers (pure waiting time, no game update).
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

    # Check required variables BEFORE stopping (otherwise the server will not come back up)
    validate_required_env

    # Back up saves before the update (tar.gz via Docker - launchd-safe)
    BACKUP_TAR="${SCRIPT_DIR}/backups/pre-update-$(date +%Y%m%d-%H%M%S)-$$.tar.gz"
    if ! backup_saves_targz "${BACKUP_TAR}"; then
        # No restart without a rescuing backup — better that
        # the update waits one cycle than to blindly risk saves.
        error "Backup fehlgeschlagen/zu klein — Abbruch OHNE Neustart (Server bleibt AN). Erst Saves prüfen!"
    fi
    log "Saves backed up to ${BACKUP_TAR}"

    # Stop (clean, incl. network)
    cmd_down || warn "compose down meldete Fehler - fahre fort."

    # Restart - the game update runs at start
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

# Restart the server (proves the running container at the end)
cmd_restart() {
    log "Restarting server..."
    cmd_down || true
    sleep 2
    start_server_verified
    log "Server läuft wieder."
}

# Daily restart (LaunchAgent): backup -> stop -> start. Freshens the server up
# (memory/session leaks) and runs INDEPENDENTLY of the game update.
# Only if the server is running - a deliberately stopped server stays stopped
# (gleiche Regel wie cmd_update).
cmd_daily_restart() {
    wait_for_docker

    if ! docker ps --format '{{.Names}}' | grep -Fxq "${CONTAINER_NAME}"; then
        log "Server läuft nicht - kein Restart nötig (gestoppte Server bleiben gestoppt)."
        return 0
    fi

    # Check required variables BEFORE stopping (otherwise the server will not come back up)
    validate_required_env

    # Save the saves before stopping (tar.gz via Docker - launchd-safe)
    local BACKUP_TAR
    BACKUP_TAR="${SCRIPT_DIR}/backups/pre-restart-$(date +%Y%m%d-%H%M%S)-$$.tar.gz"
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

# Create backup of saves (also called by the backup LaunchAgent)
cmd_checkpoint() {
    local BACKUP_DIR="${SCRIPT_DIR}/backups"
    local TIMESTAMP
    TIMESTAMP=$(date +%Y%m%d-%H%M%S)
    local BACKUP_PATH="${BACKUP_DIR}/${GAME_ID}-backup-${TIMESTAMP}.tar.gz"

    # Start Docker itself if needed (otherwise the backup runs via bash, TCC-risky)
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

# Restore saves from a backup - INTERACTIVE (the terminal has the grants for
# protected save folders; never use from scheduled runs!).
# Flow: filename + archive check -> confirm -> stop the server -> back up
# current saves -> target path safety check on the CANONICAL path ->
# extract into a temp folder FIRST, empty the target only after extraction.
cmd_restore() {
    local BACKUP_DIR="${SCRIPT_DIR}/backups"

    if [ -z "${1:-}" ]; then
        echo -e "${BLUE}=== Available Backups ===${NC}"
        ls -lht "${BACKUP_DIR}"/*.tar.gz 2>/dev/null || error "No backups found."
        echo ""
        echo "Usage: ./run.sh restore <backup-filename>"
        return 1
    fi

    # Filename safety: only a plain file name inside the backups folder is
    # accepted (no path separators, no traversal segments, tar.gz suffix,
    # no shell metacharacters).
    local BACKUP_NAME="$1"
    case "${BACKUP_NAME}" in
        ""|*"/"*|*".."*)
            error "Ungültiger Backup-Dateiname: '${BACKUP_NAME}' (nur einfacher Dateiname)."
            ;;
    esac
    case "${BACKUP_NAME}" in
        *.tar.gz) : ;;
        *)
            error "Backup-Datei muss auf .tar.gz enden: '${BACKUP_NAME}'"
            ;;
    esac
    if ! [[ "${BACKUP_NAME}" =~ ^[A-Za-z0-9._-]+$ ]]; then
        error "Ungültiger Backup-Dateiname: '${BACKUP_NAME}'"
    fi
    local BACKUP_FILE="${BACKUP_DIR}/${BACKUP_NAME}"

    if [ ! -f "${BACKUP_FILE}" ]; then
        error "Backup not found: ${BACKUP_FILE}"
    fi

    # Archive check BEFORE stopping the server: a broken archive must not
    # cost a full stop/start cycle.
    tar -tzf "${BACKUP_FILE}" >/dev/null 2>&1 \
        || error "Archiv beschädigt/ungültig: ${BACKUP_FILE}"

    log "Restoring from backup: ${BACKUP_NAME}"

    read -r -p "This will OVERWRITE current saves. Continue? (yes/no): " CONFIRM
    if [ "${CONFIRM}" != "yes" ]; then
        log "Restore cancelled."
        return 0
    fi

    if docker ps --format "{{.Names}}" | grep -Fxq "${CONTAINER_NAME}"; then
        warn "Server is running. Stopping first..."
        cmd_down
    fi

    # Back up the current saves (tar.gz, launchd-safe via Docker)
    local CURRENT_BACKUP
    CURRENT_BACKUP="${BACKUP_DIR}/pre-restore-$(date +%Y%m%d-%H%M%S)-$$"
    if backup_saves_targz "${CURRENT_BACKUP}.tar.gz"; then
        log "Current saves backed up to ${CURRENT_BACKUP}.tar.gz"
    else
        warn "Konnte aktuelle Saves nicht sichern - Restore bricht ab."
        return 1
    fi

    # Safety check against the CANONICAL target (the path that will be rm'ed)
    local SAVES_TARGET
    SAVES_TARGET="$(validate_saves_dir_safety "$(saves_dir_effective)")"
    # Extract into a temp folder FIRST; restore_saves_targz empties the target
    # only AFTER the new content was extracted and verified.
    restore_saves_targz "${BACKUP_FILE}" "${SAVES_TARGET}"

    log "Restore complete! Start server with './run.sh up'"
}

# Write a LaunchAgent plist + load it into the gui domain (no sudo)
# XML-escape a string for embedding into a plist (paths can contain & < >)
xml_escape() {
    printf '%s' "$1" | sed -e 's/&/\\&amp;/g' -e 's/</\\&lt;/g' -e 's/>/\\&gt;/g'
}

install_agent_plist() {
    # INTERVAL (optional, 5th parameter): set = StartInterval mode (every N
    # seconds, e.g. hourly update check); empty = StartCalendarInterval
    # (daily at HOUR:MINUTE). Both are launchd-native.
    local LABEL="$1" SUBCOMMAND="$2" HOUR="$3" MINUTE="$4" INTERVAL="${5:-}"
    local PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
    local SCHEDULE_BLOCK
    # Paths with XML-special characters (& < >) would corrupt the plist.
    local SCRIPT_DIR_ESC HOME_ESC LOG_DIR_ESC LABEL_BASE
    SCRIPT_DIR_ESC="$(xml_escape "${SCRIPT_DIR}")"
    HOME_ESC="$(xml_escape "${HOME}")"
    LOG_DIR_ESC="$(xml_escape "${LOG_DIR}")"
    LABEL_BASE="$(basename "${LABEL}")"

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
        <string>${SCRIPT_DIR_ESC}/run.sh</string>
        <string>$(xml_escape "${SUBCOMMAND}")</string>
    </array>

    <key>WorkingDirectory</key>
    <string>${SCRIPT_DIR_ESC}</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/Applications/Docker.app/Contents/Resources/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>HOME</key>
        <string>${HOME_ESC}</string>
    </dict>

${SCHEDULE_BLOCK}

    <key>StandardOutPath</key>
    <string>${LOG_DIR_ESC}/${LABEL_BASE}.out.log</string>
    <key>StandardErrorPath</key>
    <string>${LOG_DIR_ESC}/${LABEL_BASE}.err.log</string>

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

# Installs both automation agents (backup + update) and cleans up old dead
# jobs (generic sweep over LEGACY_PATTERNS from game.conf).
cmd_schedule() {
    log "Installing automatic schedules (LaunchAgents, gui/UID) - ${GAME_NAME}..."

    command -v plutil >/dev/null 2>&1 || error "plutil fehlt (macOS Command Line Tools installieren)."
    command -v launchctl >/dev/null 2>&1 || error "launchctl fehlt (unmoeglich auf macOS)."
    mkdir -p "${HOME}/Library/LaunchAgents" "${LOG_DIR}"

    # --- Remove old, dead jobs (zombie sweep) ---
    # Only touch our own jobs. Match only against the
    # com.waldhueter.* label prefix IN THE FILE NAME + LEGACY_PATTERNS in
    # the content. Foreign plists that merely happen to contain "conan" stay
    # untouched - no bootout/no rm against /Library/LaunchDaemons outside our own.
    local LEGACY_E
    LEGACY_E="$(printf '%s' "${LEGACY_PATTERNS}" | tr ',' '|')"
    if [ -z "${LEGACY_E}" ]; then LEGACY_E="~~~never-match~~~"; fi
    log "Raeume alte toten Jobs auf (Muster: ${LEGACY_E})..."

    for SYSTEM_PLIST in /Library/LaunchDaemons/*.plist; do
        SYSTEM_LABEL="$(basename "${SYSTEM_PLIST}" .plist)"
        case "${SYSTEM_LABEL}" in
            com.waldhueter.*|com.black-waldhueter.*) : ;;
            *) continue ;;
        esac
        if [ -f "${SYSTEM_PLIST}" ] && grep -qiE "${LEGACY_E}" "${SYSTEM_PLIST}" 2>/dev/null; then
            log "  System-Job gefunden: ${SYSTEM_LABEL} - entferne (sudo-Passwort kann kommen)..."
            sudo launchctl bootout "system/${SYSTEM_LABEL}" 2>/dev/null || true
            sudo launchctl unload "${SYSTEM_PLIST}" 2>/dev/null || true
            sudo rm -f "${SYSTEM_PLIST}"
            log "  Entfernt ✓"
        fi
    done

    for USER_PLIST in "${HOME}/Library/LaunchAgents/"*.plist; do
        USER_LABEL="$(basename "${USER_PLIST}" .plist)"
        case "${USER_LABEL}" in
            com.waldhueter.*|com.black-waldhueter.*) : ;;
            *) continue ;;
        esac
        if [ -f "${USER_PLIST}" ] \
            && [ "$(basename "${USER_PLIST}" .plist)" != "${AGENT_LABEL}" ] \
            && [ "$(basename "${USER_PLIST}" .plist)" != "${AGENT_LABEL_BACKUP}" ] \
            && [ "$(basename "${USER_PLIST}" .plist)" != "${AGENT_LABEL_RESTART}" ] \
            && grep -qiE "${LEGACY_E}" "${USER_PLIST}" 2>/dev/null; then
            launchctl bootout "gui/$(id -u)/${USER_LABEL}" 2>/dev/null || true
            rm -f "${USER_PLIST}"
            log "  User-Agent (Zombie) entfernt: ${USER_LABEL} ✓"
        fi
    done

    # --- TCC hard check: in protected folders the scheduled run will die.
    # Special note when this is the framework TEMPLATE (confusion case).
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

    # --- Validate times (otherwise launchd silently rejects junk) ---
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

    # Strip leading zeros ("05" -> "5"): avoid launchd XML-integer pitfalls;
    # 10#-prefix so "08"/"09" are not treated as (invalid) octal.
    # Validation proved digits-only above - arithmetic is safe here.
    BACKUP_HOUR=$((10#${BACKUP_HOUR:-0})); BACKUP_MINUTE=$((10#${BACKUP_MINUTE:-0}))
    UPDATE_HOUR=$((10#${UPDATE_HOUR:-0})); UPDATE_MINUTE=$((10#${UPDATE_MINUTE:-0}))
    if [ "${RESTART_ENABLED:-true}" = "true" ]; then
        RESTART_HOUR=$((10#${RESTART_HOUR:-4})); RESTART_MINUTE=$((10#${RESTART_MINUTE:-30}))
    fi

    # --- Remove disabled agents if they were already installed
    # (RESTART_ENABLED=false on re-schedule must not leave the restart agent
    #  alive - otherwise a ghost keeps firing daily) ---
    if [ "${RESTART_ENABLED:-true}" != "true" ]; then
        if launchctl print "gui/$(id -u)/${AGENT_LABEL_RESTART}" >/dev/null 2>&1 || [ -f "${HOME}/Library/LaunchAgents/${AGENT_LABEL_RESTART}.plist" ]; then
            launchctl bootout "gui/$(id -u)/${AGENT_LABEL_RESTART}" 2>/dev/null || true
            rm -f "${HOME}/Library/LaunchAgents/${AGENT_LABEL_RESTART}.plist"
            log "Restart-Agent entfernt (in game.conf deaktiviert) ✓"
        fi
    fi

    # --- Install agents (times from game.conf) ---
    # UPDATE_CHECK_HOURS (from .env): set + a number > 0 = update check every N
    # hours (StartInterval mode; runs './run.sh update' = check-first:
    # server stays up except for a real update). Empty = daily time of day.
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
    log "Schedules (gui domain, LaunchAgents):"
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

# Uninstall the LaunchAgents
cmd_unschedule() {
    log "Removing automatic schedules..."

    for LABEL in "${AGENT_LABEL}" "${AGENT_LABEL_BACKUP}" "${AGENT_LABEL_RESTART}"; do
        launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
        rm -f "${HOME}/Library/LaunchAgents/${LABEL}.plist"
        log "LaunchAgent entfernt: ${LABEL} ✓"
    done
}

# Show the LaunchAgent status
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

    # Show restart tails only if the agent is enabled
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

# Starts the scheduled path IMMEDIATELY (a real test of the auto-update path).
# 'kickstart -p' does NOT wait for the end - the update runs async.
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

# Test the environment (useful before ./run.sh schedule)
cmd_test() {
    log "Testing environment (${GAME_NAME})..."

    command -v bash >/dev/null 2>&1 || error "bash fehlt."
    command -v docker >/dev/null 2>&1 || error "docker fehlt im PATH: ${PATH}"
    command -v plutil >/dev/null 2>&1 || error "plutil fehlt (macOS Command Line Tools installieren)."

    [ -f "${COMPOSE_FILE}" ] || error "docker-compose.yml fehlt: ${COMPOSE_FILE}"

    # Check required variables early (clear message instead of a later standstill)
    validate_required_env

    # TCC prognosis: in protected folders the scheduled run will die.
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

    # Prove Docker access to the save folder (scheduled backups need it)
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

    local SAVES_TARGET
    SAVES_TARGET="$(validate_saves_dir_safety "$(saves_dir_effective)")"

    if [ ! -d "${SAVES_TARGET}" ]; then
        warn "No saves directory found at ${SAVES_TARGET}"
        warn "Nothing to delete."
        return 0
    fi

    log "The following will be PERMANENTLY DELETED:"
    log "  Directory: ${SAVES_TARGET}"
    log "  Contents:"
    ls -lah "${SAVES_TARGET}/" 2>/dev/null | tail -n +2 | while read -r line; do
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
    rm -rf "${SAVES_TARGET}"

    log ""
    log "=== Game Saves Purged ==="
    log "A final backup was created before deletion (see above)."
    log ""
}

# Uninstall everything — but NEVER the game saves!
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
# Lock discipline: acquire_lock ONLY here at top level. update/restart/daily-restart/
# checkpoint/restore call other cmd_* internally - a second lock there would
# block itself. schedule-run (kickstart) lands in the respective top-level
# command (update|daily-restart|checkpoint) and gets the same protection.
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