#!/usr/bin/env bash
# logging.sh — Logging functions with file + stderr output
source "${LIB_DIR}/protection.sh"

# screen_text <text> — Text for the screen, in letters its font has
#
# The font of the bare console has 256 characters: no long dashes, arrows or Polish
# letters, they come out as squares (void#47). Every other terminal gets the text as it is.
_SCREEN_ASCII=( '—' '-' '–' '-' '→' '->' '←' '<-' '…' '...' $'\xe2\x80\x9e' '"' $'\xe2\x80\x9d' '"' $'\xe2\x80\x9c' '"' $'\xe2\x80\x99' "'" '×' 'x' '≥' '>=' '≤' '<=' '▸' '>' '✓' 'x'
    'ą' 'a' 'ć' 'c' 'ę' 'e' 'ł' 'l' 'ń' 'n' 'ó' 'o' 'ś' 's' 'ź' 'z' 'ż' 'z' 'Ą' 'A' 'Ć' 'C' 'Ę' 'E' 'Ł' 'L' 'Ń' 'N' 'Ó' 'O' 'Ś' 'S' 'Ź' 'Z' 'Ż' 'Z' )
screen_text() {
    local text="$1" i
    if [[ "${TERM:-}" == "linux" && "${text}" == *[![:ascii:]]* ]]; then
        for (( i = 0; i < ${#_SCREEN_ASCII[@]}; i += 2 )); do
            text="${text//"${_SCREEN_ASCII[i]}"/${_SCREEN_ASCII[i+1]}}"
        done
    fi
    printf '%s' "${text}"
}

# Core log function
_log() {
    local level="$1" color="$2"
    shift 2
    local msg="$*"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Log to file (no colors)
    echo "[${timestamp}] [${level}] ${msg}" >> "${LOG_FILE}" 2>/dev/null

    msg=$(screen_text "${msg}")
    # Log to stderr (with colors if terminal). Only the colour is an escape
    # sequence: the message may quote a disk label or a network name.
    if [[ -t 2 ]]; then
        printf '%b[%s]%b %s\n' "${color}" "${level}" "${RESET}" "${msg}" >&2
    else
        echo "[${level}] ${msg}" >&2
    fi
}

# Color codes
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[0;33m'
readonly BLUE='\033[0;34m'
readonly CYAN='\033[0;36m'
readonly BOLD='\033[1m'
readonly RESET='\033[0m'

# dialog_text — Text for a dialog: literal \n becomes a line break, nothing else
#
# `echo -e` also turned \e and \x1b into a real escape character. lsblk writes the
# control characters of a disk label exactly that way, so a label on somebody
# else's disk could clear the screen above the "type ERASE" question (void#47).
dialog_text() {
    printf '%s' "${1//\\n/$'\n'}" | LC_ALL=C tr -d '\001-\010\013-\037\177' | \
        LC_ALL=C sed "s/$(printf '\302[\200-\237]')/?/g"    # taken out, its neighbours could make a new one
}

elog() {
    _log "LOG" "${CYAN}" "$@"
}

einfo() {
    _log "INFO" "${GREEN}" "$@"
}

ewarn() {
    _log "WARN" "${YELLOW}" "$@"
}

eerror() {
    _log "ERROR" "${RED}" "$@"
}

# die — print error and exit
die() {
    # During the phases stderr goes to the log (fd 4 is the terminal). The reason
    # for stopping has to be on the screen, not only "see the log file".
    if { true >&4; } 2>/dev/null; then exec 2>&4; fi
    eerror "$@"
    exit 1
}

# die_trace — print error with call stack and exit
die_trace() {
    local msg="$1"
    eerror "${msg}"
    eerror "--- Call stack ---"
    local i
    for ((i = 1; i < ${#BASH_SOURCE[@]}; i++)); do
        eerror "  ${BASH_SOURCE[$i]}:${BASH_LINENO[$((i - 1))]} in ${FUNCNAME[$i]:-main}"
    done
    eerror "------------------"
    exit 1
}

# Initialize log file
init_logging() {
    mkdir -p "$(dirname "${LOG_FILE}")"
    # Command output ends up here, and the file stays on the installed system.
    # chmod as well: a log from an earlier attempt may already be 0644.
    ( umask 077; : >> "${LOG_FILE}" )
    chmod 600 "${LOG_FILE}" 2>/dev/null || true
    if [[ "${LOG_APPEND:-0}" == "1" && -f "${LOG_FILE}" ]]; then
        # --resume must not truncate the previous attempt's log — that is
        # exactly the log a post-mortem needs. Mark a new session instead.
        printf '\n=== new installer session: %s ===\n' \
            "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '?')" >> "${LOG_FILE}"
    else
        : > "${LOG_FILE}"
    fi
    einfo "Logging to ${LOG_FILE}"
}
