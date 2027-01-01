#!/usr/bin/env bash
# tests/test_preset_wizard.sh — kreator po wczytaniu presetu (void#35).
#
# Usterki, które wychodziły dopiero przy klawiaturze: przeskok mijał ekran
# haseł, zapis presetu zapętlał się z podsumowaniem, samo przejście przez
# ekran pakietów kasowało listę z presetu, a btrfs bez subwolumenów padał
# zaraz po mkfs. Ekrany i run_wizard są prawdziwe; zaślepione są tylko okna
# dialogowe i polecenia dyskowe.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _VOID_INSTALLER=1
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib"
export TUI_DIR="${SCRIPT_DIR}/tui"
export DATA_DIR="${SCRIPT_DIR}/data"
export NON_INTERACTIVE=1
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT
export LOG_FILE="${TEST_TMPDIR}/test.log"
export SKIPPED_LOG="${TEST_TMPDIR}/skipped.log"
export CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
export DRY_RUN=1
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/disk.sh"
source "${LIB_DIR}/system.sh"
source "${LIB_DIR}/bootloader.sh"
source "${LIB_DIR}/secureboot.sh"
source "${LIB_DIR}/chroot.sh"
source "${LIB_DIR}/preset.sh"
source "${LIB_DIR}/hardware.sh"
source "${TUI_DIR}/hw_detect.sh"
source "${TUI_DIR}/preset_load.sh"
source "${TUI_DIR}/preset_save.sh"
source "${TUI_DIR}/extra_packages.sh"
source "${TUI_DIR}/user_config.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"; (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"; (( FAIL++ )) || true
    fi
}

_sorted() { tr ' ' '\n' <<< "$1" | sed '/^$/d' | sort | paste -sd' ' -; }

# ---------------------------------------------------------------------------
echo "=== Przeskok presetu: ekran haseł, gdy brakuje konta ==="

# _walk <kolejne kody ekranów "ekran=kod"...> — prawdziwy run_wizard na
# atrapach ekranów z listy z install.sh. Wypisuje odwiedzone ekrany.
_walk() {
    (
        local -a order
        read -ra order <<< "$(sed -n '/register_wizard_screens \\/,/screen_summary/p' \
            "${SCRIPT_DIR}/install.sh" | tr -d '\\' | tr '\n' ' ' | sed 's/register_wizard_screens//')"
        declare -A RC=()
        local pair s
        for pair in "$@"; do RC["${pair%%=*}"]="${pair#*=}"; done
        _visit() {
            VISITED+=("${1#screen_}")
            # Kod jednorazowy: drugi raz ten sam ekran idzie dalej.
            local rc="${RC[$1]:-0}"
            RC["$1"]=0
            return "${rc}"
        }
        VISITED=()
        for s in "${order[@]}"; do eval "${s}() { _visit ${s}; }"; done
        register_wizard_screens "${order[@]}"
        run_wizard >/dev/null 2>&1
        # Do disk_select włącznie droga jest zawsze ta sama — liczy się reszta.
        local out="${VISITED[*]}"
        echo "${out#*disk_select}"
    )
}

export _PRESET_SKIP_TO_USER=1
export USERNAME="maciej" ROOT_PASSWORD_HASH='$6$a$b' USER_PASSWORD_HASH='$6$c$d'
assert_eq "komplet w presecie: prosto na podsumowanie" " summary" "$(_walk)"

for _missing in USERNAME ROOT_PASSWORD_HASH USER_PASSWORD_HASH; do
    assert_eq "brak ${_missing}: hasła, potem podsumowanie" " user_config summary" \
        "$(unset "${_missing}"; _walk)"
done

assert_eq "Wstecz z ekranu haseł: dalej już przegląd, bez przeskoku" \
    " user_config desktop_config user_config extra_packages preset_save summary" \
    "$(unset ROOT_PASSWORD_HASH; _walk screen_user_config=1)"

# Droga wstecz nie może zależeć od Esc na ekranie zapisu presetu: whiptail go
# nie obsługuje, a „No” prowadziło z powrotem na te same błędy.
assert_eq 'Wstecz z podsumowania omija zapis presetu' \
    " summary extra_packages preset_save summary" "$(_walk screen_summary=1)"

assert_eq "bez przeskoku kreator idzie przez wszystkie ekrany" "filesystem_select" \
    "$(unset _PRESET_SKIP_TO_USER; _walk | awk '{print $1}')"

# Zgoda na przeskok, powrót do ekranu presetu i „zacznij od nowa”: stara flaga
# nie może przeskoczyć świeżej konfiguracji.
dialog_menu() { echo "skip"; }
_PRESET_SKIP_TO_USER=1
screen_preset_load >/dev/null 2>&1 || true
assert_eq '„Start fresh” kasuje wcześniejszą zgodę na przeskok' "0" "${_PRESET_SKIP_TO_USER:-0}"
unset -f dialog_menu
unset _PRESET_SKIP_TO_USER

# ---------------------------------------------------------------------------
echo "=== Narzędzia sprzętowe: preset liczy się, gdy powstał na takim sprzęcie (void#47) ==="
# _tool <wykryte tam> <wybór tam> <wykryte tu> <ekran|skok> [WYKRYTE NARZĘDZIE] — co będzie
# zainstalowane. Prawdziwy eksport, import i ekrany; „ekran” to sam Enter, „skok” to
# przeskok do podsumowania, który ekranu pakietów nie pokazuje.
_tool() {
    (
        det="${5:-FINGERPRINT_DETECTED}" tool="${6:-ENABLE_FINGERPRINT}" here="$3"
        dialog_infobox() { :; }; dialog_yesno() { return 0; }; dialog_inputbox() { echo ""; }
        dialog_checklist() { shift; while [[ $# -gt 0 ]]; do [[ "$3" != on ]] || echo "$1"; shift 3; done; }
        get_hardware_summary() { :; }; detect_all_hardware() { printf -v "${det}" '%s' "${here}"; }
        printf -v "${det}" '%s' "$1"; printf -v "${tool}" '%s' "$2"
        preset_export "${TEST_TMPDIR}/sprzet.conf" >/dev/null 2>&1
        if [[ "$1" == "-" ]]; then sed -i "/^${det}=/d" "${TEST_TMPDIR}/sprzet.conf"; fi
        unset "${det}" "${tool}"; if [[ -n "${BEFORE:-}" ]]; then printf -v "${tool}" '%s' "${BEFORE}"; fi
        preset_import "${TEST_TMPDIR}/sprzet.conf" >/dev/null 2>&1
        screen_hw_detect >/dev/null 2>&1
        if [[ "$4" == ekran ]]; then screen_extra_packages >/dev/null 2>&1; fi
        echo "${!tool-unset}"
    )
}
for _droga in ekran skok; do
    assert_eq "${_droga}: tam nie było, tu jest: jak bez presetu" "yes" "$(_tool 0 no 1 "${_droga}")"
    assert_eq "${_droga}: tam było i odmówiono: zostaje nie"      "no"  "$(_tool 1 no 1 "${_droga}")"
    assert_eq "${_droga}: tam było i wybrano: zostaje tak"        "yes" "$(_tool 1 yes 1 "${_droga}")"
    assert_eq "${_droga}: tam wybrano, tu sprzętu nie ma"         "unset" "$(_tool 1 yes 0 "${_droga}")"
    assert_eq "${_droga}: preset pisany ręcznie, bez słowa o sprzęcie: liczy się" "no" "$(_tool - no 1 "${_droga}")"
    assert_eq "${_droga}: odmowa z tej sesji nie ginie przez preset, który nic nie wie" "no" "$(BEFORE=no _tool 0 no 1 "${_droga}")"
done
for _para in ASUS_ROG_DETECTED:ENABLE_ASUSCTL THUNDERBOLT_DETECTED:ENABLE_THUNDERBOLT SENSORS_DETECTED:ENABLE_SENSORS \
             WWAN_DETECTED:ENABLE_WWAN SURFACE_DETECTED:ENABLE_IPTSD; do
    assert_eq "${_para#*:}: to samo" "yes no yes unset" "$(for _w in "0 no 1" "1 no 1" "1 yes 1" "1 yes 0"; do
        # shellcheck disable=SC2086  # trzy wartości
        _tool ${_w} ekran "${_para%%:*}" "${_para#*:}"; done | paste -sd' ' -)"
done
assert_eq "sam import, preset nic nie wie: nie zostaje pusta wartość" "unset" "$(
    FINGERPRINT_DETECTED=0 ENABLE_FINGERPRINT=no; preset_export "${TEST_TMPDIR}/sprzet.conf" >/dev/null 2>&1
    unset FINGERPRINT_DETECTED ENABLE_FINGERPRINT; preset_import "${TEST_TMPDIR}/sprzet.conf" >/dev/null 2>&1; echo "${ENABLE_FINGERPRINT-unset}")"
assert_eq "Wstecz z wyboru kompozytora: sprzęt, którego nie ma, nie dostaje odmowy" "yes unset" "$(
    dialog_checklist() { echo "fingerprint noctalia-shell"; }; dialog_radiolist() { return 1; }
    FINGERPRINT_DETECTED=1 WWAN_DETECTED=0; unset ENABLE_FINGERPRINT ENABLE_WWAN
    screen_extra_packages >/dev/null 2>&1 || true; echo "${ENABLE_FINGERPRINT-unset} ${ENABLE_WWAN-unset}")"
# _scans <ENABLE_FINGERPRINT na początku> <co zaznaczy ekran> <wynik skanu>... — po każdym
# skanie ekran pakietów; na końcu wartość i to, czy pozycja była na liście i zaznaczona
_scans() {
    (
        dialog_infobox() { :; }; dialog_yesno() { return 0; }; dialog_inputbox() { echo ""; }; get_hardware_summary() { :; }
        [[ "$1" == - ]] && unset ENABLE_FINGERPRINT || ENABLE_FINGERPRINT="$1"; pick="$2"; shift 2
        dialog_checklist() { shift; echo "" > "${TEST_TMPDIR}/stan"; while [[ $# -gt 0 ]]; do if [[ "$1" == fingerprint ]]; then echo "$3" > "${TEST_TMPDIR}/stan"; fi
            if [[ "${pick}" == enter && "$3" == on ]]; then echo "$1"; fi; shift 3; done; }
        for _tu in "$@"; do detect_all_hardware() { FINGERPRINT_DETECTED="${_tu}"; }; screen_hw_detect; screen_extra_packages; done >/dev/null 2>&1
        echo "${ENABLE_FINGERPRINT-unset} [$(<"${TEST_TMPDIR}/stan")]"
    )
}
assert_eq "odznaczony na ekranie: nie" "no [on]" "$(_scans - nic 1)"
assert_eq "…i przy powrocie zostaje odznaczony" "no [off]" "$(_scans no enter 1)"
assert_eq "odmowa przeżywa skan, który sprzętu akurat nie widzi" "no [off]" "$(_scans no enter 0 1)"
assert_eq "zgoda bez sprzętu nic nie znaczy" "unset []" "$(_scans yes enter 0)"
assert_eq "czytnik podłączony później: ekran znów go proponuje" "yes" "$(
    dialog_infobox() { :; }; dialog_yesno() { return 0; }; dialog_inputbox() { echo ""; }; get_hardware_summary() { :; }
    dialog_checklist() { shift; while [[ $# -gt 0 ]]; do [[ "$3" != on ]] || echo "$1"; shift 3; done; }
    unset ENABLE_FINGERPRINT
    for _tu in 0 1; do detect_all_hardware() { FINGERPRINT_DETECTED="${_tu}"; }; screen_hw_detect; screen_extra_packages; done >/dev/null 2>&1
    echo "${ENABLE_FINGERPRINT:-no}")"

# ---------------------------------------------------------------------------
echo '=== Zapis presetu: Esc cofa, „No” idzie dalej ==='

dialog_msgbox() { :; }
preset_export() { EXPORTED+=("[$*]"); }

# _save <kod dialog_yesno> <kod inputbox> <ścieżka> [odpowiedź o hasłach] — kod ekranu
# i zapisane pliki. Bez odpowiedzi o hasłach: sam Enter, czyli to, na czym stoi kursor.
_save() {
    local yn="$1" in_rc="$2" path="$3" pw="${4:-}" rc=0
    EXPORTED=()
    dialog_yesno() {
        if [[ "$1" != *Password* ]]; then return "${yn}"; fi
        if [[ -n "${pw}" ]]; then return "${pw}"; fi
        [[ "${3:-}" != "defaultno" ]]
    }
    dialog_inputbox() { [[ "${in_rc}" -eq 0 ]] || return "${in_rc}"; echo "${path}"; }
    screen_preset_save >/dev/null 2>&1 || rc=$?
    echo "${rc}:${EXPORTED[*]:-}"
}
assert_eq "No: dalej, bez zapisu"               "${TUI_NEXT}:"       "$(_save 1 0 /x)"
assert_eq "Esc w gumie (128): wstecz"           "${TUI_BACK}:"       "$(_save 128 0 /x)"
assert_eq "Esc w dialog/whiptail (255): wstecz" "${TUI_BACK}:"       "$(_save 255 0 /x)"
assert_eq "Esc w polu ścieżki: wstecz"          "${TUI_BACK}:"       "$(_save 0 1 /x)"
assert_eq "pusta ścieżka: dalej, bez zapisu"    "${TUI_NEXT}:"       "$(_save 0 0 "")"
assert_eq "Yes i ścieżka: zapis i dalej, po samym Enter bez haseł" "${TUI_NEXT}:[/x.conf]" "$(_save 0 0 /x.conf)"
assert_eq 'hasła w presecie dopiero po „Yes”'   "${TUI_NEXT}:[/x.conf with-passwords]" "$(_save 0 0 /x.conf 0)"
assert_eq "Esc w pytaniu o hasła (128): wstecz, bez zapisu" "${TUI_BACK}:" "$(_save 0 0 /x.conf 128)"
assert_eq "…także w dialog/whiptail (255)"      "${TUI_BACK}:"       "$(_save 0 0 /x.conf 255)"
assert_eq "jedno z dwóch haseł: też pyta" "${TUI_BACK}:" "$(unset ROOT_PASSWORD_HASH; _save 0 0 /x.conf 128)"
assert_eq "okno po zapisie mówi, czy hasła są w pliku" "bez, z" "$(
    dialog_msgbox() { case "$2" in *"Passwords are not in it"*) echo -n bez ;; *) echo -n z ;; esac >&3; }
    { _save 0 0 /x.conf >/dev/null; echo -n ", " >&3; _save 0 0 /x.conf 0 >/dev/null; } 3>&1)"
# Na końcu kreatora config_save zapisuje CONFIG_FILE, z hasłami: preset pod tą nazwą
# byłby po chwili pełną konfiguracją
_save_paths() {
    (
        EXPORTED=(); CONFIG_FILE="${TEST_TMPDIR}/ta.conf"; echo 0 > "${TEST_TMPDIR}/ile"
        dialog_yesno() { [[ "${3:-}" != "defaultno" ]]; }
        dialog_msgbox() { echo "$1" >> "${TEST_TMPDIR}/okna2"; }; : > "${TEST_TMPDIR}/okna2"
        dialog_inputbox() { local n; n=$(<"${TEST_TMPDIR}/ile"); echo $(( n + 1 )) > "${TEST_TMPDIR}/ile"; shift "${n}"; if [[ ${n} -eq 0 ]]; then echo "${P1}"; else echo "${P2}"; fi; }
        P1="$1" P2="$2"; cd "${TEST_TMPDIR}"; screen_preset_save >/dev/null 2>&1; echo "${EXPORTED[*]:-} $(paste -sd'|' "${TEST_TMPDIR}/okna2")"
    )
}
assert_eq "plik tej instalacji to nie miejsce na preset: pyta o inny" "[/x.conf] Another Path, Please|Preset Saved" "$(_save_paths "${TEST_TMPDIR}/ta.conf" /x.conf)"
assert_eq "…także pod inną pisownią tej samej ścieżki" "[/x.conf] Another Path, Please|Preset Saved" "$(_save_paths "./../${TEST_TMPDIR##*/}/ta.conf" /x.conf)"
assert_eq "bez haseł w tej sesji nie ma o co pytać" "${TUI_NEXT}:[/x.conf]" "$(unset ROOT_PASSWORD_HASH USER_PASSWORD_HASH; _save 0 0 /x.conf 0)"

# ---------------------------------------------------------------------------
echo "=== Preset, którego nie da się bezpiecznie wczytać (void#40) ==="
mkdir -p "${TEST_TMPDIR}/must [1] Line"
_bad="${TEST_TMPDIR}/must [1] Line/zly.conf"; printf '%s\n' "KEYMAP='de'" 'HOSTNAME="$(id)"' > "${_bad}"
_import() {
    (
        KEYMAP=pl HOSTNAME=moj TARGET_DISK=/dev/sda _PRESET_SKIP_TO_USER=""
        dialog_menu() { echo file; }; dialog_inputbox() { echo "${_bad}"; }; dialog_yesno() { echo "PYTANIE" >> "${TEST_TMPDIR}/okna"; }
        dialog_msgbox() { echo "$1" >> "${TEST_TMPDIR}/okna"; echo "$2" > "${TEST_TMPDIR}/powod"; }
        : > "${TEST_TMPDIR}/okna"; rc=0; screen_preset_load >/dev/null 2>&1 || rc=$?
        echo "${rc} ${KEYMAP} ${HOSTNAME} ${TARGET_DISK} skok=${_PRESET_SKIP_TO_USER:-} $(paste -sd'|' "${TEST_TMPDIR}/okna")"
    )
}
assert_eq "komunikat i powrót, nic nie wczytane, bez pytania o przeskok" \
    "${TUI_BACK} pl moj /dev/sda skok= Preset Not Loaded" "$(_import)"
assert_eq "…z numerem linii i nazwą zmiennej" "1" "$(grep -c 'Line 2 .*HOSTNAME' "${TEST_TMPDIR}/powod" || true)"
assert_eq "…i nic poza powodem" "0" "$(grep -c 'INFO\|WARN' "${TEST_TMPDIR}/powod" || true)"
assert_eq "porównanie z presetem też niczego nie uruchamia" "" \
    "$(printf '%s\n' "HOSTNAME=\"\$(touch ${TEST_TMPDIR}/uruchomione)\"" > "${_bad}"; preset_compare "${_bad}" >/dev/null 2>&1 || true; command ls "${TEST_TMPDIR}/uruchomione" 2>/dev/null || true)"

# ---------------------------------------------------------------------------
echo "=== System plików i kompozytor: sam Enter zostawia wartości z presetu (void#41) ==="
source "${TUI_DIR}/filesystem_select.sh"
_screen_snapshots_prompt() { :; }; _screen_luks_prompt() { :; }
# _fs <układ z presetu> <kod pytania o układ> [wpisany układ] — ekran przy samych Enterach
_fs() {
    (
        FILESYSTEM="${FS:-btrfs}" PARTITION_SCHEME="${SCHEME:-auto}" ROOT_PARTITION=/dev/x2
        if [[ "$1" == brak ]]; then unset BTRFS_SUBVOLUMES; else BTRFS_SUBVOLUMES="$1"; fi
        local yn="$2" typed="${3-ENTER}"
        blkid() { echo btrfs; }
        # Radiolista: pozycja zaznaczona; pole: podpowiedź
        dialog_radiolist() { shift; while [[ $# -gt 0 ]]; do [[ "$3" != on ]] || echo "${CHOOSE:-$1}"; shift 3; done; }
        dialog_yesno() { echo "$2 ${3:-}" > "${TEST_TMPDIR}/pytanie"; return "${yn}"; }
        dialog_inputbox() { if [[ "${typed}" == ENTER ]]; then echo "$3"; else echo "${typed}"; fi; }
        screen_filesystem_select >/dev/null 2>&1 || true
        echo "${FILESYSTEM} [${BTRFS_SUBVOLUMES}]"
    )
}
_own="@:/:@home:/home:@games:/games"
assert_eq "własny układ zostaje" "btrfs [${_own}]" "$(_fs "${_own}" 0)"
assert_eq "…i to jego widać w pytaniu" "1" "$(grep -c '@games *-> /games' "${TEST_TMPDIR}/pytanie" || true)"
assert_eq "…także jako podpowiedź przy zmianie" "btrfs [${_own}]" "$(_fs "${_own}" 1)"
assert_eq "bez układu w presecie: domyślny" "btrfs [${BTRFS_DEFAULT_SUBVOLUMES}]" "$(_fs brak 0)"
assert_eq "jawnie bez subwolumenów: tak zostaje" "btrfs []" "$(_fs "" 0)"
assert_eq "…i o to pyta" "1" "$(grep -c 'No btrfs subvolumes.*Keep it that way' "${TEST_TMPDIR}/pytanie" || true)"
assert_eq "…a przy zmianie zdania podpowiada domyślny" "btrfs [${BTRFS_DEFAULT_SUBVOLUMES}]" "$(_fs "" 1)"
assert_eq "tryb ręczny, jawnie bez subwolumenów: Enter nic nie dokłada" "1" "$(SCHEME=manual _fs "" 1 >/dev/null; grep -c 'defaultno' "${TEST_TMPDIR}/pytanie" || true)"
# Ekran z ext4 zostawiał pusty układ, a preset z samym FILESYSTEM=btrfs brał go za wybór
assert_eq "ext4, powrót i preset z btrfs bez układu: domyślny" "[${BTRFS_DEFAULT_SUBVOLUMES}]" "$(
    FILESYSTEM=ext4 PARTITION_SCHEME=auto; unset BTRFS_SUBVOLUMES; dialog_radiolist() { echo ext4; }
    screen_filesystem_select >/dev/null 2>&1; printf '%s\n' "FILESYSTEM='btrfs'" > "${_bad}"; config_load "${_bad}" >/dev/null 2>&1; echo "[${BTRFS_SUBVOLUMES}]")"
assert_eq "tryb ręczny na gotowym ext4: układ btrfs z presetu nie zostaje" "ext4 unset" "$(
    FILESYSTEM=btrfs PARTITION_SCHEME=manual ROOT_PARTITION=/dev/x2 BTRFS_SUBVOLUMES="${_own}"; blkid() { echo ext4; }
    screen_filesystem_select >/dev/null 2>&1; echo "${FILESYSTEM} ${BTRFS_SUBVOLUMES-unset}")"
assert_eq "tryb ręczny: Esc cofa i niczego nie zmienia, nie znaczy 'bez subwolumenów'" "btrfs [${_own}]" "$(SCHEME=manual _fs "${_own}" 255)"
assert_eq "na nowym dysku Esc też cofa, zamiast otwierać pole do wpisania" "btrfs [${_own}]" "$(_fs "${_own}" 255 "@:/")"
assert_eq "można wpisać inny" "btrfs [@:/]" "$(_fs "${_own}" 1 "@:/")"
assert_eq "tryb ręczny na gotowym btrfs: tak samo" "btrfs [${_own}]" "$(SCHEME=manual _fs "${_own}" 0)"
assert_eq "tryb ręczny, bez subwolumenów" "btrfs []" "$(SCHEME=manual _fs "${_own}" 1)"
# config_save zapisuje pusty układ przy ext4; zmiana na btrfs ma dać domyślny
assert_eq "zmiana ext4 na btrfs: domyślny układ" "btrfs [${BTRFS_DEFAULT_SUBVOLUMES}]" "$(FS=ext4 CHOOSE=btrfs _fs "" 0)"

# ---------------------------------------------------------------------------
echo "=== Preset ze starszej wersji, z opcją, której już nie ma ==="
# _old_preset <linia...> — wczytany z pliku: kod ekranu, klawiatura i okna
_old_preset() {
    (
        printf '%s\n' "KEYMAP='de'" "$@" > "${TEST_TMPDIR}/stary-preset.conf"; : > "${TEST_TMPDIR}/okna"
        dialog_menu() { echo file; }; dialog_inputbox() { echo "${TEST_TMPDIR}/stary-preset.conf"; }; dialog_yesno() { return 1; }
        dialog_msgbox() { local t="${2##*\\n\\n}"; echo "$1:${t//\\n/,}" >> "${TEST_TMPDIR}/okna"; }
        KEYMAP=us rc=0 NON_INTERACTIVE="${UNATTENDED:-0}"; screen_preset_load >/dev/null 2>&1 || rc=$?; echo "${rc} ${KEYMAP} $(paste -sd'|' "${TEST_TMPDIR}/okna")"
    )
}
assert_eq "wczytuje się, a okno mówi, co pominięto" "0 de Not in This Installer:  ENABLE_NOCTALIA,  NOCTALIA_COMPOSITOR" \
    "$(_old_preset "ENABLE_NOCTALIA='yes'" "NOCTALIA_COMPOSITOR='niri'")"
assert_eq "bez nikogo przy klawiaturze okno nie zatrzymuje" "0 de " "$(UNATTENDED=1 _old_preset "ENABLE_NOCTALIA='yes'")"
assert_eq "okno jest też przy --install i --resume" "2" "$(grep -A4 'config_load "${CONFIG_FILE}"' "${SCRIPT_DIR}/install.sh" | grep -c say_dropped_options)"
assert_eq "wyłączona opcja nie jest warta okna" "0 de " "$(_old_preset "ENABLE_NOCTALIA='no'" "NOCTALIA_COMPOSITOR=''" "export INNA_OPCJA=no" 'STARA_OPCJA=""' "TEZ_STARA='no'   # off")"

# ---------------------------------------------------------------------------
echo "=== Język, klawiatura, serwer, programy: sam Enter zostawia wartości z presetu (void#47) ==="
source "${DATA_DIR}/mirrors.sh"
source "${TUI_DIR}/locale_config.sh"; source "${TUI_DIR}/network_config.sh"
source "${TUI_DIR}/desktop_select.sh"; source "${TUI_DIR}/desktop_config.sh"
# Enter: w menu pierwsza pozycja, na listach to, co zaznaczone, w polu podpowiedź,
# w pytaniu „Yes", chyba że kursor stoi na „No"
_enter() {
    dialog_menu() { echo "$2"; }
    dialog_inputbox() { echo "$3"; }
    dialog_msgbox() { :; }
    dialog_radiolist() { shift; while [[ $# -gt 0 ]]; do [[ "$3" != on ]] || echo "$1"; shift 3; done; }
    dialog_checklist() { shift; local r=""; while [[ $# -gt 0 ]]; do [[ "$3" != on ]] || r+="${r:+ }$1"; shift 3; done; echo "${r}"; }
    dialog_yesno() { [[ "${3:-}" != defaultno ]]; }
    suggest_console_font() { echo ter-v32n; }
}
# _screens <NAZWA=wartość...> — cztery ekrany po samym Enter, potem wartości
_screens() {
    (
        _enter; unset LOCALE KEYMAP MIRROR_URL CONSOLE_FONT TIMEZONE DESKTOP_TYPE DESKTOP_EXTRAS WAYLAND_ONLY
        for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
        for s in network_config locale_config desktop_select desktop_config; do "screen_${s}" >/dev/null 2>&1 || echo "${s}: $?"; done
        echo "${LOCALE} ${KEYMAP} ${CONSOLE_FONT:--} ${MIRROR_URL} ${DESKTOP_TYPE} ${WAYLAND_ONLY} [${DESKTOP_EXTRAS}]"
    )
}
assert_eq "wartości z listy" "pl_PL.UTF-8 pl ter-v20n https://void.sakamoto.pl kde no [firefox kcalc]" \
    "$(_screens LOCALE=pl_PL.UTF-8 KEYMAP=pl CONSOLE_FONT=ter-v20n MIRROR_URL=https://void.sakamoto.pl WAYLAND_ONLY=no DESKTOP_TYPE=kde DESKTOP_EXTRAS="kcalc firefox")"
assert_eq "wartości spoza listy" "nl_NL.UTF-8 dvorak - https://my.mirror/void kde yes [konsole yakuake kup]" \
    "$(_screens LOCALE=nl_NL.UTF-8 KEYMAP=dvorak MIRROR_URL=https://my.mirror/void WAYLAND_ONLY=yes DESKTOP_EXTRAS="yakuake konsole kup")"
assert_eq "bez presetu: jak dotąd" "en_US.UTF-8 us - https://repo-default.voidlinux.org kde yes [konsole dolphin kate firefox gwenview okular ark spectacle]" "$(_screens)"
assert_eq "wszystkie programy odznaczone: tak zostaje" "[]" "$(_screens DESKTOP_EXTRAS= | sed 's/.* \[/[/')"
assert_eq "programy z whiptail, w cudzysłowach" "[konsole kate]" "$(_screens 'DESKTOP_EXTRAS="konsole" "kate"' | sed 's/.* \[/[/')"
assert_eq "GNOME z presetu ze swoimi programami" "gnome no [firefox gimp]" "$(_screens DESKTOP_TYPE=gnome WAYLAND_ONLY=no DESKTOP_EXTRAS="gimp firefox" | sed 's|.*org ||')"
assert_eq "zmiana pulpitu: programy KDE nie przechodzą do GNOME" "gnome [gnome-tweaks firefox]" "$(
    _enter; DESKTOP_TYPE=kde DESKTOP_EXTRAS="konsole kate" WAYLAND_ONLY=no; dialog_radiolist() { echo gnome; }
    screen_desktop_select >/dev/null 2>&1; screen_desktop_config >/dev/null 2>&1; echo "${DESKTOP_TYPE} [${DESKTOP_EXTRAS}]")"
assert_eq "Esc na pytaniu o Wayland cofa, to nie jest odmowa" "${TUI_BACK} yes" "$(
    _enter; DESKTOP_TYPE=kde WAYLAND_ONLY=yes; dialog_yesno() { return 255; }; rc=0; screen_desktop_select >/dev/null 2>&1 || rc=$?; echo "${rc} ${WAYLAND_ONLY}")"
assert_eq "…i niczego nie zmienia, choć wybrano już inny pulpit" "kde [konsole kcalc]" "$(
    _enter; DESKTOP_TYPE=kde DESKTOP_EXTRAS="konsole kcalc"; dialog_radiolist() { echo gnome; }; dialog_yesno() { return 255; }
    screen_desktop_select >/dev/null 2>&1 || true; echo "${DESKTOP_TYPE} [${DESKTOP_EXTRAS}]")"
assert_eq "program podany dwa razy i odznaczony nie wraca" "[]" "$(
    _enter; DESKTOP_TYPE=kde DESKTOP_EXTRAS="konsole konsole"; dialog_checklist() { echo ""; }; screen_desktop_config >/dev/null 2>&1; echo "[${DESKTOP_EXTRAS}]")"

# Pytania tak/nie: kursor na odpowiedzi z presetu
source "${TUI_DIR}/secureboot_config.sh"
eval "$(sed -n '/^_screen_snapshots_prompt()/,/^}/p; /^_screen_luks_prompt()/,/^}/p' "${TUI_DIR}/filesystem_select.sh" | sed 's/^_screen_\([a-z]*\)_prompt()/_real_\1()/')"
# _yn <NAZWA=wartość> <funkcja> [argument] — wartość po samym Enter
_yn() {
    (
        _enter; unset ENABLE_SNAPPER LUKS_ENABLED ENABLE_SECUREBOOT; FILESYSTEM=btrfs BTRFS_SUBVOLUMES="${BTRFS_DEFAULT_SUBVOLUMES}" DRY_RUN=1
        luks_prompt_passphrase() { return 0; }; _screen_luks_discards_prompt() { :; }; is_secureboot_active() { return 1; }
        if [[ "$1" == *=* ]]; then printf -v "${1%%=*}" '%s' "${1#*=}"; fi
        "${@:2}" >/dev/null 2>&1 || true; local n="${1%%=*}"; echo "${!n:-brak}"
    )
}
for _case in "ENABLE_SNAPPER _real_snapshots btrfs" "LUKS_ENABLED _real_luks" "ENABLE_SECUREBOOT screen_secureboot_config"; do
    read -r _n _f _a <<< "${_case}"
    assert_eq "${_n}: no z presetu zostaje, yes też, bez presetu yes" "no yes yes" "$(_yn "${_n}=no" "${_f}" ${_a}) $(_yn "${_n}=yes" "${_f}" ${_a}) $(_yn "${_n}" "${_f}" ${_a})"
done
assert_eq "migawki: no ustawione przy ext4 nie jest odpowiedzią" "yes" "$(_yn ENABLE_SNAPPER=no _real_snapshots ext4)"

# _luks <pierwsze przejście> — drugie to sam Enter: co z szyfrowaniem?
_luks() {
    (
        _enter; unset LUKS_ENABLED; DRY_RUN=1 PARTITION_SCHEME=auto; _screen_luks_discards_prompt() { :; }; luks_prompt_passphrase() { [[ -z "${CANCEL:-}" ]]; }
        case "$1" in
            anulowane) CANCEL=1; _real_luks || true; CANCEL="" ;;
            ręczny)    PARTITION_SCHEME=manual; _real_luks; PARTITION_SCHEME=auto ;;
            nie)       dialog_yesno() { return 1; }; _real_luks; _enter ;;
        esac >/dev/null 2>&1
        _real_luks >/dev/null 2>&1; echo "${LUKS_ENABLED:-brak}"
    )
}
assert_eq "anulowane hasło to nie rezygnacja z szyfrowania" "yes" "$(_luks anulowane)"
assert_eq "…przejście przez tryb ręczny też nie" "yes" "$(_luks ręczny)"
assert_eq "…a odpowiedź No zostaje" "no" "$(_luks nie)"

# Pakiet kbd ma tylko br-abnt i br-abnt2
assert_eq "klawiatura brazylijska: nazwa, która istnieje" "br-abnt2" "$(_enter; KEYMAP=br; screen_locale_config >/dev/null 2>&1; echo "${KEYMAP}")"
assert_eq "…także na liście" "0" "$(grep -cE '^ *"br" ' "${TUI_DIR}/locale_config.sh" || true)"

# ---------------------------------------------------------------------------
echo "=== Pakiety: samo przejście przez ekran niczego nie gubi ==="

# Użytkownik wciska tylko Enter: checklista oddaje to, co było zaznaczone,
# a pole tekstowe swoją podpowiedź.
dialog_checklist() {
    shift
    local -a on=()
    while [[ $# -gt 0 ]]; do [[ "$3" == "on" ]] && on+=("$1"); shift 3; done
    echo "${on[*]:-}"
}
dialog_radiolist() {
    shift
    while [[ $# -gt 0 ]]; do [[ "$3" == "on" ]] && echo "$1"; shift 3; done
    return 0
}
dialog_inputbox() { echo "${3:-}"; }

unset EXTRA_PACKAGES
screen_extra_packages >/dev/null 2>&1
assert_eq "bez presetu: domyślna trójka" "btop fastfetch kitty" "$(_sorted "${EXTRA_PACKAGES}")"

EXTRA_PACKAGES="fastfetch neovim lsof iotop"
screen_extra_packages >/dev/null 2>&1
assert_eq "preset: ta sama lista, bez domyślnych dokładek" \
    "fastfetch iotop lsof neovim" "$(_sorted "${EXTRA_PACKAGES}")"
screen_extra_packages >/dev/null 2>&1
assert_eq "drugie przejście nie dubluje pakietów" \
    "fastfetch iotop lsof neovim" "$(_sorted "${EXTRA_PACKAGES}")"

EXTRA_PACKAGES=""
screen_extra_packages >/dev/null 2>&1
assert_eq "preset z jawnie pustą listą zostaje pusty" "" "${EXTRA_PACKAGES}"

EXTRA_PACKAGES="lsof"
dialog_inputbox() { return 1; }
_rc=0; screen_extra_packages >/dev/null 2>&1 || _rc=$?
assert_eq "Esc w polu pakietów cofa" "${TUI_BACK}" "${_rc}"
assert_eq "Esc w polu pakietów nie rusza listy" "lsof" "${EXTRA_PACKAGES}"

# ---------------------------------------------------------------------------
echo "=== Konto: grupy z presetu i pełne imię ==="

dialog_passwordbox() { echo "tajne"; }
generate_password_hash() { echo '$6$x$y'; }
dialog_inputbox() { echo "${3:-}"; }

USERNAME="maciej" USER_GROUPS="wheel,plugdev" USER_FULLNAME="Maciej Szostak"
screen_user_config >/dev/null 2>&1
assert_eq "grupy z presetu przechodzą przez ekran" "wheel,plugdev" "${USER_GROUPS}"
assert_eq "pełne imię z presetu przechodzi przez ekran" "Maciej Szostak" "${USER_FULLNAME:-}"

unset USER_GROUPS USER_FULLNAME
screen_user_config >/dev/null 2>&1
assert_eq "bez presetu: domyślne grupy" "wheel,audio,video,input,storage,network" "${USER_GROUPS}"
assert_eq "pełne imię jest opcjonalne" "" "${USER_FULLNAME:-}"

# Dwukropek rozdziela pola /etc/passwd; useradd go odrzuca, więc ekran pyta
# ponownie, a walidacja łapie ręcznie pisany preset.
echo 0 > "${TEST_TMPDIR}/asked"
dialog_inputbox() {
    [[ "$1" == "Full Name" ]] || { echo "${3:-}"; return 0; }
    local n; n=$(<"${TEST_TMPDIR}/asked"); echo $(( n + 1 )) > "${TEST_TMPDIR}/asked"
    [[ "${n}" -eq 0 ]] && echo "Jan:root" || echo "Jan Kowalski"
}
screen_user_config >/dev/null 2>&1
assert_eq "dwukropek w pełnym imieniu: pytanie wraca" "Jan Kowalski" "${USER_FULLNAME:-}"
assert_eq "USER_FULLNAME zapisuje się w konfiguracji" "1" \
    "$(printf '%s\n' "${CONFIG_VARS[@]}" | grep -cx USER_FULLNAME)"
assert_eq "walidacja odrzuca dwukropek" "1" \
    "$(USER_FULLNAME='a:b' validate_config | grep -c USER_FULLNAME || true)"
assert_eq "walidacja przyjmuje polskie znaki" "0" \
    "$(USER_FULLNAME='Żaneta Łoś' validate_config | grep -c USER_FULLNAME || true)"

# _account <czy konto istnieje 0/1> — polecenia, którymi powstaje konto
_account() {
    (
        CALLS="${TEST_TMPDIR}/acct"; : > "${CALLS}"
        # Never the accounts and home directories of the machine this runs on
        SYS_ROOT="${TEST_TMPDIR}/acct-root" PASSWD_FILE="${TEST_TMPDIR}/acct-passwd" GROUP_FILE="${TEST_TMPDIR}/acct-group"
        : > "${PASSWD_FILE}"; : > "${GROUP_FILE}"
        local exists="$1"
        id() { [[ "${exists}" -eq 1 ]]; }
        getent() { :; }
        useradd() { printf '[%s]' useradd "$@" >> "${CALLS}"; }
        usermod() { printf '[%s]' usermod "$@" >> "${CALLS}"; }
        bash() { :; }
        try() { shift; "$@"; }
        xbps-install() { :; }
        _configure_sudo_wheel() { :; }
        USER_GROUPS="wheel"
        # Not the accounts of the computer the test runs on
        SYS_ROOT="${CALLS}.root"
        system_create_users >/dev/null 2>&1
        cat "${CALLS}"
    )
}
USERNAME="maciej" USER_FULLNAME="Maciej Szostak"
assert_eq "useradd dostaje pełne imię jako jeden argument" \
    "[useradd][-m][-G][wheel][-s][/bin/bash][-c][Maciej Szostak][maciej]" "$(_account 0)"
assert_eq "konto z przerwanej instalacji dostaje grupy, powłokę i imię przez usermod" \
    "[usermod][-G][wheel][-s][/bin/bash][-c][Maciej Szostak][maciej]" "$(_account 1)"
USER_FULLNAME=""
assert_eq "bez pełnego imienia: useradd bez -c" \
    "[useradd][-m][-G][wheel][-s][/bin/bash][maciej]" "$(_account 0)"

# ---------------------------------------------------------------------------
echo "=== btrfs: z układem i bez subwolumenów ==="

# _btrfs_mounts <czy @ jest już na dysku 0/1> — prawdziwy mount_filesystems
# z zaślepkami zamiast mount/umount/btrfs. Wypisuje montowania i układ.
_btrfs_mounts() {
    (
        local has_at="$1"
        CALLS="${TEST_TMPDIR}/mnt"; : > "${CALLS}"
        MOUNTPOINT="${TEST_TMPDIR}/target"; rm -rf "${MOUNTPOINT}"
        DRY_RUN=0 FILESYSTEM=btrfs ROOT_PARTITION=/dev/fake2 ESP_PARTITION=/dev/fake1 SWAP_TYPE=zram
        mountpoint() { return 1; }
        # mount_filesystems ma lokalne IFS=":", które widać też tutaj.
        mount() { local IFS=" "; echo "mount ${*//${MOUNTPOINT}/T}" >> "${CALLS}"; }
        umount() { echo "umount" >> "${CALLS}"; }
        btrfs() {
            case "$1 $2" in
                "subvolume list")   [[ "${has_at}" -eq 1 ]] && echo "ID 256 gen 9 top level 5 path @"; return 0 ;;
                "subvolume create") echo "create ${3##*/}" >> "${CALLS}" ;;
            esac
        }
        try() { shift; "$@"; }
        mount_filesystems >/dev/null 2>&1
        grep -v '/dev/fake1' "${CALLS}" | paste -sd'|' -
        echo "układ=[${BTRFS_SUBVOLUMES-unset}]"
    )
}

BTRFS_SUBVOLUMES="@:/:@home:/home"
assert_eq "układ @/@home: utworzony i zamontowany" \
    "mount /dev/fake2 T|create @|create @home|umount|mount -o subvol=@,compress=zstd,noatime /dev/fake2 T|mount --make-private T|mount -o subvol=@home,compress=zstd,noatime /dev/fake2 T/home
układ=[@:/:@home:/home]" "$(_btrfs_mounts 0)"

# Wpisany w tej kolejności /home przykrywał /home/docs, tu i przy każdym starcie z fstab
BTRFS_SUBVOLUMES="@docs:/home/docs:@home:/home:@:/"
assert_eq "układ w złej kolejności: montowany od góry drzewa, tak samo zapisany" "@ @home @docs układ=[@:/:@home:/home:@docs:/home/docs]" \
    "$(_btrfs_mounts 0 | grep -oE 'subvol=[^,]*|układ=.*' | sed 's/subvol=//' | paste -sd' ' -)"

# Zmienna nieustawiona znaczy to samo co w config_load i fstab: układ domyślny.
_unset_mount() {
    unset BTRFS_SUBVOLUMES
    _btrfs_mounts 0 | tail -1
    grep -o 'subvol=@,' "${TEST_TMPDIR}/mnt" || echo "root bez @"
}
assert_eq "nieustawiony układ: domyślny, z rootem na @" "układ=[${BTRFS_DEFAULT_SUBVOLUMES}]
subvol=@," "$(_unset_mount)"

BTRFS_SUBVOLUMES=""
assert_eq "pusty układ: root bez subvol=, nic nie powstaje" \
    "mount /dev/fake2 T|umount|mount -o compress=zstd,noatime /dev/fake2 T|mount --make-private T
układ=[]" "$(_btrfs_mounts 0)"
assert_eq "pusty układ, ale @ przygotował użytkownik: montowane @ i zapisane w układzie" \
    "mount /dev/fake2 T|umount|mount -o subvol=@,compress=zstd,noatime /dev/fake2 T|mount --make-private T
układ=[@:/]" "$(_btrfs_mounts 1)"

# Drugi przebieg w tej samej sesji: root jest już zamontowany, a plik
# konfiguracji kreatora nadal mówi o pustym układzie.
_remounted() {
    (
        MOUNTPOINT="${TEST_TMPDIR}/target"; mkdir -p "${MOUNTPOINT}"
        DRY_RUN=0 FILESYSTEM=btrfs ROOT_PARTITION=/dev/fake2 ESP_PARTITION=/dev/fake1 SWAP_TYPE=zram
        BTRFS_SUBVOLUMES=""
        mountpoint() { return 0; }
        eval "findmnt() { if [[ \"\$*\" == *SOURCE* ]]; then echo '/dev/fake2[$1]'; else echo 'rw,noatime,subvolid=256,subvol=$1'; fi; }"
        mount() { :; }
        mount_filesystems >/dev/null 2>&1
        echo "[${BTRFS_SUBVOLUMES}]"
    )
}
assert_eq "root już zamontowany z @: układ to mówi"       "[@:/]" "$(_remounted /@)"
assert_eq "root już zamontowany bez subwolumenu: pusty"   "[]"    "$(_remounted /)"

# Reszta instalatora pyta o to jedną funkcją. Brak zmiennej = nikt nie
# wybierał = domyślny układ; tylko jawnie pusta oznacza brak subwolumenów.
_on_at() { btrfs_root_on_subvolume && echo tak || echo nie; }
FILESYSTEM=btrfs BTRFS_SUBVOLUMES="@:/:@home:/home"
assert_eq "root na @: układ z @"        "tak" "$(_on_at)"
assert_eq "root na @: brak zmiennej"    "tak" "$(unset BTRFS_SUBVOLUMES; _on_at)"
assert_eq "root na @: pusty układ"      "nie" "$(BTRFS_SUBVOLUMES="" _on_at)"
assert_eq "root na @: ext4"             "nie" "$(FILESYSTEM=ext4 _on_at)"

# Kreator zapisuje konfigurację PRZED partycjonowaniem. Chroot musi dostać stan
# po montowaniu, inaczej config_load cofnie rozpoznane @ do pustego układu.
_chroot_layout() {
    (
        CONFIG_FILE="${TEST_TMPDIR}/wizard.conf"
        BTRFS_SUBVOLUMES=""; config_save "${CONFIG_FILE}" >/dev/null 2>&1
        BTRFS_SUBVOLUMES="@:/"
        SCRIPT_DIR="${TEST_TMPDIR}/src"; mkdir -p "${SCRIPT_DIR}"
        touch "${SCRIPT_DIR}/install.sh" "${SCRIPT_DIR}/configure.sh"
        MOUNTPOINT="${TEST_TMPDIR}/chroot"; mkdir -p "${MOUNTPOINT}"
        DRY_RUN=0
        copy_installer_to_chroot >/dev/null 2>&1
        unset BTRFS_SUBVOLUMES
        config_load "${MOUNTPOINT}${CHROOT_INSTALLER_DIR}/wizard.conf" >/dev/null 2>&1
        echo "${BTRFS_SUBVOLUMES}"
    )
}
assert_eq "układ rozpoznany przy montowaniu dociera do chroota" "@:/" "$(_chroot_layout)"

get_uuid() { echo "aaaa-bbbb"; }
LUKS_ENABLED=no ROOT_PARTITION=/dev/fake2 BTRFS_SUBVOLUMES=""
_write_grub_redirect_stub "${TEST_TMPDIR}/stub.cfg"
assert_eq "stub GRUB-a bez subwolumenów szuka /boot/grub" "configfile (\$root)/boot/grub/grub.cfg" \
    "$(grep '^configfile' "${TEST_TMPDIR}/stub.cfg")"

# fstab: tylko linie btrfs, "punkt montowania opcje"
_fstab() {
    (
        export FSTAB_ROOT="${TEST_TMPDIR}/root"; mkdir -p "${FSTAB_ROOT}/etc"
        SWAP_TYPE=zram ESP_PARTITION=""
        generate_fstab >/dev/null 2>&1
        awk '$3 == "btrfs" { print $2, $4 }' "${FSTAB_ROOT}/etc/fstab" | paste -sd'|' -
    )
}
assert_eq "fstab bez subwolumenów: root bez subvol=" \
    "/ compress=zstd,noatime,defaults" "$(_fstab)"
assert_eq "fstab z układem: każdy subwolumin" \
    "/ subvol=@,compress=zstd,noatime,defaults|/home subvol=@home,compress=zstd,noatime,defaults" \
    "$(BTRFS_SUBVOLUMES="@:/:@home:/home"; _fstab)"
assert_eq "fstab: spacja w nazwie subwoluminu nie rozcina wiersza" \
    "/ subvol=@,compress=zstd,noatime,defaults|/srv subvol=my\\040data,compress=zstd,noatime,defaults" \
    "$(BTRFS_SUBVOLUMES="@:/:my data:/srv"; _fstab)"

_snap() { ENABLE_SNAPPER=yes validate_config | grep -c '@snapshots' || true; }
assert_eq "snapper bez @snapshots: błąd walidacji"  "1" "$(BTRFS_SUBVOLUMES="" _snap)"
assert_eq "snapper z domyślnym układem: bez błędu"  "0" \
    "$(BTRFS_SUBVOLUMES="${BTRFS_DEFAULT_SUBVOLUMES}" _snap)"

# ---------------------------------------------------------------------------
echo "=== Wymiana: ekran (void#47) ==="
source "${TUI_DIR}/swap_config.sh"; source "${LIB_DIR}/resume.sh"
# _swap <NAZWA=wartość...> — wybór po samym Enter i pozycje na liście
_swap() {
    (
        unset SWAP_TYPE SWAP_SIZE_MIB SWAP_PARTITION LUKS_ENABLED RESUME_FOUND_PARTITION ROOT_PARTITION
        for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
        dialog_radiolist() { shift; while [[ $# -gt 0 ]]; do printf '%s ' "$1" >> "${TEST_TMPDIR}/pozycje"; [[ "$3" != on ]] || echo "$1"; shift 3; done; }
        dialog_inputbox() { echo "$3"; }
        : > "${TEST_TMPDIR}/pozycje"; screen_swap_config >/dev/null 2>&1 || echo "kod $?"
        echo "${SWAP_TYPE}:${SWAP_SIZE_MIB:-} z: $(cat "${TEST_TMPDIR}/pozycje")"
    )
}
assert_eq "bez szyfrowania: cztery pozycje" "zram: z: zram partition file none " "$(_swap)"
assert_eq "zaszyfrowany root: bez jawnej partycji wymiany" "zram: z: zram file none " "$(_swap LUKS_ENABLED=yes)"
assert_eq "…także gdy chciał jej preset" "zram: z: zram file none " "$(_swap LUKS_ENABLED=yes SWAP_TYPE=partition SWAP_SIZE_MIB=2048)"
assert_eq "…wznowiona instalacja, która już ją ma: zostaje" "partition: z: zram partition file none " \
    "$(_swap LUKS_ENABLED=yes SWAP_TYPE=partition SWAP_PARTITION=/dev/x2 RESUME_FOUND_PARTITION=/dev/mapper/c ROOT_PARTITION=/dev/mapper/c)"
assert_eq "…wznowiona bez takiej partycji, preset jej chce: nie" "zram: z: zram file none " \
    "$(_swap LUKS_ENABLED=yes SWAP_TYPE=partition RESUME_FOUND_PARTITION=/dev/mapper/c ROOT_PARTITION=/dev/mapper/c)"
assert_eq "rozmiar pliku z presetu zostaje" "file:2048" "$(_swap SWAP_TYPE=file SWAP_SIZE_MIB=2048 | cut -d' ' -f1)"
assert_eq "rozmiar partycji z presetu zostaje" "partition:8192" "$(_swap SWAP_TYPE=partition SWAP_SIZE_MIB=8192 | cut -d' ' -f1)"

# ---------------------------------------------------------------------------
echo "=== Dysk: czekanie na węzły przy dwóch zapisach tablicy ==="

# Dual-boot ze zmniejszaniem partycji pisze tablicę DWA razy: najpierw
# zmniejsza cudzą partycję, potem dopisuje nową. Czekanie po pierwszym zapisie
# szukało partycji, której jeszcze nie ma, i przerywało instalację w połowie.
_shrink_run() {
    (
        TARGET_DISK=/dev/nieistnieje PARTITION_SCHEME=dual-boot DUALBOOT_CREATE_ROOT=0 _DUALBOOT_RESOLVE_ROOT=0
        ESP_PARTITION=/dev/nieistnieje1 BOOT_PARTITION="" SWAP_PARTITION="" ROOT_PARTITION=/dev/mapper/cryptroot LUKS_PARTITION=/dev/nieistnieje4
        DISK_ACTIONS=() DISK_STDIN=()
        STEPS="${TEST_TMPDIR}/steps"; : > "${STEPS}"
        try() { case "$*" in *sfdisk*) echo sfdisk ;; *) echo inne ;; esac >> "${STEPS}"; }
        cleanup_target_disk() { :; }
        _reread_partition_table() { :; }
        wait_for_block_device() { echo "czekaj:$1" >> "${STEPS}"; }
        sleep() { :; }
        sfdisk() { :; }
        disk_plan_add_stdin "Resize partition" ",100M" sfdisk -N 3 /dev/nieistnieje
        disk_plan_add "Re-read partition table" true
        disk_plan_add_stdin "Create root" "type=L" sfdisk --append /dev/nieistnieje
        disk_plan_add "Format root" true
        DRY_RUN=0
        disk_execute_plan >/dev/null 2>&1
        paste -sd' ' "${STEPS}" | cut -d' ' -f1-6
    )
}
assert_eq "dual-boot ze zmniejszaniem: czekanie dopiero po ostatnim sfdisk" \
    "sfdisk inne sfdisk czekaj:/dev/nieistnieje1 czekaj:/dev/nieistnieje4 inne" "$(_shrink_run)"

# Partycja wymiany podana wcześniej w trybie manual nie należy do planu auto:
# czekanie na nią przerywało instalację już po zapisaniu nowej tablicy.
_stale_plan() {
    (
        TARGET_DISK=/dev/nieistnieje FILESYSTEM=ext4 SWAP_TYPE=zram PARTITION_SCHEME=auto
        LUKS_ENABLED=no ENCRYPTION=none
        SWAP_PARTITION=/dev/stary5 LUKS_PARTITION=/dev/stary6
        disk_plan_auto >/dev/null 2>&1
        echo "swap=[${SWAP_PARTITION}] luks=[${LUKS_PARTITION}]"
    )
}
assert_eq "plan auto nie dziedziczy starych partycji" "swap=[] luks=[]" "$(_stale_plan)"

# ---------------------------------------------------------------------------
echo "=== GRUB: rootflags dopisane, parametry LUKS zostają ==="

# grub-mkconfig wczytuje ten plik jak skrypt powłoki, więc test robi to samo.
_cmdline() { ( unset GRUB_CMDLINE_LINUX; source "$1"; echo "${GRUB_CMDLINE_LINUX:-}" ); }
_gd="${TEST_TMPDIR}/grub-default"

printf '%s\n' 'GRUB_TIMEOUT=5' \
    'GRUB_CMDLINE_LINUX="rd.luks.uuid=aaaa rd.luks.key=/boot/k.key:UUID=bbbb rd.luks.allow-discards"' \
    'GRUB_ENABLE_CRYPTODISK=y' > "${_gd}"
_grub_add_btrfs_rootflags "${_gd}"
assert_eq "parametry LUKS przeżywają siatkę bezpieczeństwa" \
    "rd.luks.uuid=aaaa rd.luks.key=/boot/k.key:UUID=bbbb rd.luks.allow-discards rootflags=subvol=@" \
    "$(_cmdline "${_gd}")"
assert_eq "reszta pliku bez zmian" "y" "$(source "${_gd}"; echo "${GRUB_ENABLE_CRYPTODISK:-}")"
_grub_add_btrfs_rootflags "${_gd}"
assert_eq "drugie wywołanie nie dubluje rootflags" "1" \
    "$(_cmdline "${_gd}" | grep -o 'rootflags=' | wc -l | tr -d ' ')"

printf 'GRUB_TIMEOUT=5\n' > "${_gd}"
_grub_add_btrfs_rootflags "${_gd}"
assert_eq "plik bez GRUB_CMDLINE_LINUX" "rootflags=subvol=@" "$(_cmdline "${_gd}")"

echo "=== GRUB: sesja uśpiona przez inny system zostaje na swoim dysku, a własna nie ginie ==="
# Samo noresume to za mało: elogind 252 go nie czyta i z plikiem wymiany proponował hibernację,
# po której komputer startował od zera (zmierzone 01.01.2027). Przy nohibernate odmawia jądro.
# _grub_params — GRUB_CMDLINE_LINUX zapisany prawdziwą funkcją
_grub_params() {
    (
        eval "$(declare -f _configure_grub | sed "s|/etc/default/grub|${TEST_TMPDIR}/grub-start|g")"
        ROOT_PARTITION=/dev/x2; get_uuid() { echo aaaa; }; get_partuuid() { if [[ "$1" != /dev/x3 ]]; then return 2; fi; echo cccc-03; }
        luks_grub_cmdline() { echo "rd.luks.uuid=bbbb"; }
        _configure_grub >/dev/null 2>&1; _cmdline "${TEST_TMPDIR}/grub-start"
    )
}
for _s in zram file none ""; do
    assert_eq "wymiana '${_s}': start nie szuka żadnej uśpionej sesji, a jądro żadnej nie zapisze" "noresume nohibernate" "$(SWAP_TYPE="${_s}" SWAP_PARTITION="" LUKS_ENABLED=no _grub_params)"
done
assert_eq "własna partycja wymiany: szuka tylko na niej" "resume=PARTUUID=cccc-03" "$(SWAP_TYPE=partition SWAP_PARTITION=/dev/x3 LUKS_ENABLED=no _grub_params)"
assert_eq "partycja bez PARTUUID: lepiej nie szukać wcale" "noresume nohibernate" "$(SWAP_TYPE=partition SWAP_PARTITION=/dev/x9 LUKS_ENABLED=no _grub_params)"
assert_eq "partycja z wcześniejszego wyboru, wymiana już inna" "noresume nohibernate" "$(SWAP_TYPE=zram SWAP_PARTITION=/dev/x3 LUKS_ENABLED=no _grub_params)"
assert_eq "partycja nieznana" "noresume nohibernate" "$(SWAP_TYPE=partition SWAP_PARTITION="" LUKS_ENABLED=no _grub_params)"
assert_eq "własna partycja obok LUKS (instalacja sprzed zakazu)" "resume=PARTUUID=cccc-03 rd.luks.uuid=bbbb" "$(SWAP_TYPE=partition SWAP_PARTITION=/dev/x3 LUKS_ENABLED=yes _grub_params)"
assert_eq "obok parametrów LUKS" "noresume nohibernate rd.luks.uuid=bbbb" "$(SWAP_TYPE=zram LUKS_ENABLED=yes _grub_params)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
