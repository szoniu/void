#!/usr/bin/env bash
# tests/test_gum_keys.sh — keys pressed before a gum window is there, and the
# terminal it leaves behind (void#54)
#
# A terminal in its normal mode turns Enter into a line feed. An Enter pressed
# before gum took the terminal over waited there as Ctrl+J, which gum reads as
# "down", and the next Enter confirmed the wrong item. gum here is the real one, on
# a pseudo-terminal; a wrapper holds its start until the early key has been typed,
# so the result does not depend on how busy the machine is.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _VOID_INSTALLER=1 SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=0
: > "${LOG_FILE}"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

if [[ "$(uname -sm)" != "Linux x86_64" ]] || ! command -v script &>/dev/null; then
    echo "  SKIP: the bundled gum needs Linux x86_64, the test needs script(1)"
    exit 0
fi

tar xzf "${DATA_DIR}/gum.tar.gz" -C "${T}"
mkdir -p "${T}/bin"
mv "$(find "${T}" -type f -name gum | head -1)" "${T}/gum-real"
cat > "${T}/bin/gum" <<WRAPPER
#!/usr/bin/env bash
if [[ "\$1" == choose || "\$1" == input ]]; then
    # Gone at once every time, as when the terminal's own answers close the window
    if [[ -n "\${GUM_CLOSES:-}" ]]; then : > "\${CASE}/starting"; exit 1; fi
    if [[ ! -e "\${CASE}/typed" ]]; then
        : > "\${CASE}/starting"
        until [[ -e "\${CASE}/typed" ]]; do sleep 0.05; done
        # From the pipe, through script(1), to the terminal. With GUM_HANGS gum
        # never gets to the key, so only a signal can end this.
        sleep "\${GUM_HANGS:-0.5}"
    fi
    [[ -z "\${GUM_FAILS:-}" ]] || exit "\${GUM_FAILS}"
fi
exec "${T}/gum-real" "\$@"
WRAPPER
chmod +x "${T}/bin/gum"

# The dialog under test, with the state of the terminal before and after it
cat > "${T}/dialog.sh" <<'DIALOG'
#!/usr/bin/env bash
for _m in constants logging utils dialog; do source "${LIB_DIR}/${_m}.sh"; done
export DIALOG_CMD=gum
stty -g < /dev/tty > "${CASE}/before"
rc=0; "$@" > "${CASE}/answer" || rc=$?
stty -g < /dev/tty > "${CASE}/after"
echo "${rc}" > "${CASE}/code"
DIALOG

# The whole installer with its own traps: only its last line, the call of main, is
# replaced by the dialog. init_dialog runs twice when --resume ends in the wizard.
if [[ "$(tail -1 "${SCRIPT_DIR}/install.sh")" != 'main "$@"' ]]; then
    echo "  FAIL: the last line of install.sh is not the call of main"; exit 1
fi
# _under_test <file> <commands>
_under_test() {
    { sed '$d' "${SCRIPT_DIR}/install.sh" | sed "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|"; echo "$2"; } > "${T}/$1"
}
# shellcheck disable=SC2016  # expanded by the script under test
_under_test install-under-test.sh 'init_dialog; init_dialog; answer=$(dialog_menu "Test" a "First" b "Second"); echo "${answer}" > "${CASE}/answer"'
# A message box is not run in $( ): bash itself waits for the key, in the main shell.
# Through cat, because gum style asks a terminal for its colours and waits.
# shellcheck disable=SC2016
_under_test message.sh 'init_dialog; exec > >(cat); echo x > "${CASE}/starting"; dialog_msgbox "Test" "▸ read me"; echo went-on > "${CASE}/answer"'
cat > "${T}/installer.sh" <<'INSTALLER'
#!/usr/bin/env bash
trap : INT
stty -g < /dev/tty > "${CASE}/before"
rc=0; bash "$1" || rc=$?
stty -g < /dev/tty > "${CASE}/after"
echo "${rc}" > "${CASE}/code"
INSTALLER

# _case <name> <early key> <later key> <command...> — run the command on a terminal
# of its own. The early key is typed after the installer has thrown away what was
# waiting and before gum has started. Without one, nothing is typed until the window
# is on the screen. The later key follows every 1.5 s until the command is done.
# The last seconds before the disk is erased, with whiptail. Its window switched Ctrl+C off.
# shellcheck disable=SC2016
_under_test countdown.sh 'DIALOG_CMD=whiptail; whiptail() { command sleep 20; }
validate_config() { :; }; dialog_msgbox() { :; }; dialog_yesno() { :; }; dialog_inputbox() { echo YES; }
TARGET_DISK=/dev/x ROOT_PARTITION=/dev/x2 PARTITION_SCHEME=auto FILESYSTEM=ext4 RESUME_FOUND_PARTITION=""; declare -A DETECTED_OSES=()
echo x > "${CASE}/starting"; echo "▸"; screen_summary; echo went-on > "${CASE}/answer"'
_case() {
    local early="$2" later="$3" n
    export CASE="${T}/case-$1"; shift 3
    mkdir -p "${CASE}"
    {
        for n in {1..300}; do [[ -e "${CASE}/starting" ]] && break; sleep 0.1; done
        printf '%b' "${early}"
        : > "${CASE}/typed"
        if [[ -z "${early}" ]]; then
            for n in {1..300}; do
                if [[ -e "${CASE}/code" ]] || grep -q '▸' "${CASE}/screen" 2>/dev/null; then break; fi
                sleep 0.1
            done
        fi
        for n in {1..150}; do
            sleep 0.3
            [[ -e "${CASE}/code" ]] && break
            (( n % 5 )) || printf '%b' "${later}"
        done
    } | PATH="${T}/bin:${PATH}" TERM=xterm-256color COLORFGBG="15;0" \
        timeout 90 script -qfec "$(printf '%q ' bash "$@")" "${CASE}/screen" > /dev/null 2>&1 || true
}
_read() { cat "${T}/case-$1/$2" 2>/dev/null || true; }

D="${T}/dialog.sh"
_case radio '\r' '\r' "${D}" dialog_radiolist "Test" a "First" off b "Second" on &
_case yesno '\r' '\r' "${D}" dialog_yesno "Test" "Turn it on?" defaultno &
_case menu '\r' '\r' "${D}" dialog_menu "Test" a "First" b "Second" &
_case check '\r' '\r' "${D}" dialog_checklist "Test" a "First" on b "Second" off &
_case input '\r' '\r' "${D}" dialog_inputbox "Test" "Name?" "void" &
_case down '' '\e[B\r' "${D}" dialog_menu "Test" a "First" b "Second" &
_case esc '' '\e' "${D}" dialog_menu "Test" a "First" b "Second" &
_case ctrlc '' '\003' "${D}" dialog_menu "Test" a "First" b "Second" &
# gum that closes at once: a plain question in one line (void#56)
GUM_CLOSES=1 _case plainenter 'x' '\r' "${D}" dialog_yesno "Test" "Encrypt?" &
GUM_CLOSES=1 _case plaindefno 'x' '\r' "${D}" dialog_yesno "Test" "TRIM?" defaultno &
GUM_CLOSES=1 _case plainesc 'x' '\e' "${D}" dialog_yesno "Test" "Encrypt?" &
GUM_CLOSES=1 _case plainn 'x' 'n' "${D}" dialog_yesno "Test" "Encrypt?" &
_case countdown '' '\003' "${T}/installer.sh" "${T}/countdown.sh" &
GUM_FAILS=2 _case error '' '' "${D}" dialog_menu "Test" a "First" b "Second" &
_case message '' '\003' "${T}/installer.sh" "${T}/message.sh" &
_case anykey '' 'x' "${T}/installer.sh" "${T}/message.sh" &
GUM_HANGS=60 _case killed '\003' '' "${T}/installer.sh" "${T}/install-under-test.sh" &
wait

echo "=== An Enter pressed before the window is an Enter ==="
assert_eq "radiolist: the default item" "0 b" "$(_read radio code) $(_read radio answer)"
assert_eq "yes/no with No as the default: No" "1" "$(_read yesno code)"
assert_eq "menu: the first item" "0 a" "$(_read menu code) $(_read menu answer)"
assert_eq "checklist: what was ticked" "0 a" "$(_read check code) $(_read check answer)"
assert_eq "input box: the default text" "0 void" "$(_read input code) $(_read input answer)"
assert_eq "keys pressed in the window work as before" "0 b" "$(_read down code) $(_read down answer)"

echo "=== The terminal is left as it was ==="
for c in radio yesno menu check input down esc ctrlc error message anykey killed countdown; do
    assert_eq "${c}: the same state before and after" "$(_read "${c}" before)" "$(_read "${c}" after)"
    assert_eq "${c}: …which was read at all" "yes" "$([[ "$(_read "${c}" after)" == *:*:* ]] && echo yes || echo no)"
done
assert_eq "Esc is not an answer" "yes" "$([[ "$(_read esc code)" -gt 0 && -z "$(_read esc answer)" ]] && echo yes || echo no)"
assert_eq "Ctrl-C in the window is not an answer" "yes" "$([[ "$(_read ctrlc code)" -gt 0 && -z "$(_read ctrlc answer)" ]] && echo yes || echo no)"
assert_eq "plain question: Enter is the default, yes" "0" "$(_read plainenter code)"
assert_eq "…or no" "1" "$(_read plaindefno code)"
assert_eq "…Esc goes back, it is no 'no'" "128" "$(_read plainesc code)"
# One call after the other: the arrow is Esc with more behind it, then n
assert_eq "…an arrow is neither" "1" "$( for _m in constants logging utils dialog; do source "${LIB_DIR}/${_m}.sh"; done; DIALOG_CMD=gum
    gum() { :; }; _gum_ask() { return "${_GUM_NO_ANSWER}"; }; _gum_drain_tty() { :; }; stty() { :; }; echo 0 > "${T}/nth"
    _gum_read_key() { local n; n=$(( $(cat "${T}/nth") + 1 )); echo "${n}" > "${T}/nth"; case ${n} in 1) echo -n $'\e' ;; 2) echo -n '[A'; return 1 ;; *) echo -n n ;; esac; }
    printf() { :; }; rc=0; dialog_yesno "Test" "Encrypt?" >/dev/null 2>&1 || rc=$?; echo "${rc}" )"
assert_eq "…n is no" "1" "$(_read plainn code)"
assert_eq "…no terminal is no consent" "128" "$( for _m in constants logging utils dialog; do source "${LIB_DIR}/${_m}.sh"; done; DIALOG_CMD=gum
    gum() { :; }; _gum_ask() { return "${_GUM_NO_ANSWER}"; }; _gum_drain_tty() { :; }; _gum_read_key() { return 1; }; stty() { :; }; printf() { :; }
    rc=0; dialog_yesno "Reboot" "Now?" >/dev/null 2>&1 || rc=$?; echo "${rc}" )"
# The connection is lost while a numbered list waits for an answer: it was asked for ever.
# setsid takes the terminal away, reading /dev/tty then fails at once.
# shellcheck disable=SC2016
_no_tty() {
    timeout 10 setsid bash -c 'for m in constants logging utils dialog; do source "${LIB_DIR}/${m}.sh"; done; DIALOG_CMD=gum
        gum() { :; }; _gum_ask() { return "${_GUM_NO_ANSWER}"; }; _gum_drain_tty() { :; }; _gum_backtitle() { :; }; stty() { :; }
        eval "$(declare -f dialog_menu dialog_radiolist dialog_checklist dialog_inputbox dialog_passwordbox | sed "s|>/dev/tty|>/dev/null|")"
        rc=0; "$@" >/dev/null 2>&1 || rc=$?; echo "${rc}"' _ "$@" < /dev/null
}
assert_eq "no terminal: a menu gives up" "1" "$(_no_tty dialog_menu T a A b B)"
assert_eq "…a list to choose from too" "1" "$(_no_tty dialog_radiolist T a A on b B off)"
assert_eq "…a checklist does not agree to the defaults" "1" "$(_no_tty dialog_checklist T a A on b B off)"
assert_eq "…a text field does not agree to its default" "1" "$(_no_tty dialog_inputbox T text default)"
assert_eq "…a password is not taken for an empty one" "1" "$(_no_tty dialog_passwordbox T text)"
# The wizard on a terminal of its own that goes away: exec 0<&- is not enough, /dev/tty stays
# shellcheck disable=SC2016
assert_eq "…the wizard ends as well, instead of going round between two screens" "yes" "$(
    timeout 20 python3 - "${LIB_DIR}" <<'PY' && echo yes || echo no
import os, pty, sys, time
code = r"""
for m in constants logging utils dialog; do source "$1/$m.sh"; done
trap "" HUP; n=0
a() { n=$((n+1)); if [ $n -gt 200 ]; then exit 9; fi; sleep 0.02; return 0; }
b() { return 1; }
register_wizard_screens a b; run_wizard; exit 0
"""
pid, fd = pty.fork()
if pid == 0:
    os.environ.update(_VOID_INSTALLER="1", LIB_DIR=sys.argv[1], LOG_FILE="/dev/null", NON_INTERACTIVE="0")
    os.execvp("bash", ["bash", "-c", code, "_", sys.argv[1]])
time.sleep(0.6); os.close(fd)
sys.exit(0 if os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]) == 1 else 1)
PY
)"
assert_eq "whiptail: the countdown is seen" "yes" "$([[ "$(_read countdown screen)" == *"will begin in"*"Ctrl+C to abort"* ]] && echo yes || echo no)"
assert_eq "…and Ctrl+C stops it" "130 " "$(_read countdown code) $(_read countdown answer)"
assert_eq "a failure of gum is passed on" "2" "$(_read error code)"
assert_eq "Ctrl-C in a message box ends the installer" "130 " "$(_read message code) $(_read message answer)"
assert_eq "any other key goes on" "0 went-on" "$(_read anykey code) $(_read anykey answer)"
assert_eq "Ctrl-C before the window ends the installer" "130 " "$(_read killed code) $(_read killed answer)"

# Nothing was saved (no init_dialog): the least a shell needs is still put back
export CASE="${T}/case-bare"; mkdir "${CASE}"
cat > "${T}/bare.sh" <<'BARE'
for _m in constants logging utils dialog; do source "${LIB_DIR}/${_m}.sh"; done
stty -echo -icrnl < /dev/tty; restore_terminal
stty -a < /dev/tty | tr ' ;' '\n\n' | grep -xE -- '-?(echo|icrnl)' | sort | paste -sd' ' > "${CASE}/after"
BARE
timeout 60 script -qec "bash ${T}/bare.sh" /dev/null < /dev/null > /dev/null 2>&1 || true
assert_eq "without a saved state: echo and Enter work" "echo icrnl" "$(_read bare after)"

echo "=== An answer nobody had the time to read the question for ==="
# gum is a stub here and so is the clock: every line of the plan is
# "<milliseconds it took> <answer>"
cat > "${T}/asked.sh" <<'ASKED'
#!/usr/bin/env bash
for _m in constants logging utils dialog; do source "${LIB_DIR}/${_m}.sh"; done
DIALOG_CMD=gum
_gum_drain_tty() { :; }
_gum_time_ms() { cat "${CASE}/clock"; }
gum() {
    if [[ "$1" == --version ]]; then echo $(( $(cat "${CASE}/clock") + START )) > "${CASE}/clock"; fi
    [[ "$1" == choose ]] || return 0
    cat > /dev/null
    local n took answer
    echo x >> "${CASE}/asked"; n=$(grep -c x "${CASE}/asked")
    read -r took answer <<< "$(sed -n "${n}p" "${CASE}/plan")"
    echo $(( $(cat "${CASE}/clock") + took )) > "${CASE}/clock"
    echo "${answer}"
}
printf '%s\n' "$@" > "${CASE}/plan"; echo 1000 > "${CASE}/clock"; : > "${CASE}/asked"
answer=$(dialog_menu "Test" a "First" b "Second")
echo "${answer} $(grep -c x "${CASE}/asked")" > "${CASE}/answer"
ASKED
# _asked <plan line...> — the answer and how many times the window was shown
_asked() {
    export START="${START:-0}" CASE="${T}/case-asked"; rm -rf "${CASE}"; mkdir "${CASE}"
    timeout 60 script -qec "$(printf '%q ' bash "${T}/asked.sh" "$@")" /dev/null < /dev/null > /dev/null 2>&1 || true
    _read asked answer
}
assert_eq "after 80 ms: the window is shown again" "b 2" "$(_asked "80 a — First" "2000 b — Second")"
assert_eq "after 2 s: taken" "a 1" "$(_asked "2000 a — First" "2000 b — Second")"
assert_eq "gum needs 400 ms to start, the answer came 100 ms later: shown again" "b 2" \
    "$(START=400 _asked "500 a — First" "2400 b — Second")"
# A live medium sets its clock from the network, also while a window is open
assert_eq "the clock went back an hour: taken" "a 1" "$(_asked "-3600000 a — First" "2000 b — Second")"
assert_eq "three times in a row: taken, no endless loop" "a 3" "$(_asked "80 b — Second" "80 b — Second" "80 a — First" "80 b — Second")"

echo "=== The bare console: no characters its font does not have (void#47) ==="
_modules() { local m; for m in constants logging utils dialog; do source "${LIB_DIR}/${m}.sh"; done; }
# _drawn <TERM> <function and arguments...> — everything gum is told to draw, one argument
# a line. The answer is the line of the item "b", as gum would give it back.
_drawn() {
    ( export TERM="$1"; shift; : > "${T}/gum-args"
      _modules; DIALOG_CMD=gum
      gum() { printf '%s\n' "$@" >> "${T}/gum-args"; if [[ "$1" == style ]]; then echo "${@: -1}"; fi; }
      _gum_drain_tty() { :; }; _gum_read_key() { :; }; has_terminal() { :; }
      _gum_ask() { printf '%s\n' "$1" >> "${T}/gum-args"; local in="$1"; shift; printf '%s\n' "$@" >> "${T}/gum-args"; grep '^b ' <<< "${in}" || true; }
      "$@" 2>/dev/null </dev/null ) > "${T}/gum-out" || true
}
_tekst='Zażółć gęślą — jaźń → „tak”…'
# Left after taking away ASCII and what every console font of the kernel has
_strange() { cat "${T}/gum-args" "${T}/gum-out" | sed 's/[═║│─█░•]//g' | LC_ALL=C grep -c '[^ -~	]' || true; }
for _okno in "dialog_msgbox Tytuł—x TEKST" "dialog_infobox Tytuł—x TEKST" "dialog_menu Tytuł—x a TEKST b TEKST" "dialog_radiolist Tytuł—x a TEKST off b TEKST on" "dialog_checklist Tytuł—x a TEKST on b TEKST off"; do
    read -ra _args <<< "${_okno}"; _args=("${_args[@]//TEKST/${_tekst}}")
    _drawn linux "${_args[@]}";  assert_eq "${_args[0]}: nothing strange on the console" "0" "$(_strange)"
    _drawn xterm "${_args[@]}";  assert_eq "${_args[0]}: another terminal gets the text as it is" "yes" "$(grep -qF "${_tekst}" "${T}/gum-args" && echo yes || echo no)"
done
# What gum draws by itself: corners, the cursor, ticks (its own are round, a triangle, "✓")
_look() { _drawn "$1" dialog_checklist T a x on b y off; grep -xE -- '--cursor|--selected-prefix|\[x\] |> |▸ ' "${T}/gum-args" | paste -sd'|' -; }
assert_eq "cursor and ticks on the console" "--selected-prefix|[x] |--cursor|> " "$(_look linux)"
assert_eq "…and elsewhere as before" "--cursor|▸ " "$(_look xterm)"
assert_eq "corners: plain on the console, round elsewhere" "normal rounded" "$(_drawn linux dialog_infobox T x; a=$(grep -xE 'rounded|normal' "${T}/gum-args"); _drawn xterm dialog_infobox T x; echo "${a} $(grep -xE 'rounded|normal' "${T}/gum-args")")"
# tr works on bytes: the bar was made of the first byte of its character
# (it is drawn on /dev/tty, so this one needs a terminal)
cat > "${T}/bar.sh" <<'BAR'
for m in constants logging utils dialog; do source "${LIB_DIR}/${m}.sh"; done; DIALOG_CMD=gum
gum() { printf '%s\n' "$@" >> "${T}/bar-args"; }
dialog_gauge T x <<< 50
BAR
export T; TERM=xterm script -qec "bash '${T}/bar.sh'" /dev/null >/dev/null 2>&1 </dev/null || true
assert_eq "the bar of the countdown is drawn in whole characters" "1" "$(grep -c '█░.* 50%' "${T}/bar-args" || true)"
_drawn linux dialog_radiolist T a "${_tekst}" on b "${_tekst}, x" off
assert_eq "the chosen line is still found by its tag" "b" "$(cat "${T}/gum-out")"
_drawn linux dialog_checklist T a "one, ${_tekst}" on b two off
assert_eq "…and the ticked one is told to gum as it stands on the list, its comma escaped (void#35)" "1 1" \
    "$(grep -cF 'a - one, Zazolc' "${T}/gum-args") $(grep -cF 'a - one\, Zazolc' "${T}/gum-args")"
assert_eq "what is typed in is not touched" "${_tekst}" "$(_drawn linux dialog_inputbox T x "${_tekst}"; grep -xF "${_tekst}" "${T}/gum-args")"
assert_eq "messages on the console" "[INFO] a - b -> c" "$( ( TERM=linux; _modules; einfo "a — b → c" ) 2>&1)"
assert_eq "…and as they are in the log" "1" "$(LOG_FILE="${T}/konsola.log"; ( TERM=linux; _modules; einfo "a — b → c" ) 2>/dev/null; grep -c 'a — b → c' "${LOG_FILE}")"
assert_eq "whiptail and dialog as well" "0" "$(TERM=linux; _modules; has_terminal() { :; }; DIALOG_CMD=whiptail; whiptail() { printf '%s\n' "$@" > "${T}/gum-args"; }; : > "${T}/gum-out"
    dialog_msgbox "Tytuł" "${_tekst}"; _strange)"

assert_eq "what goes to the screen past all that (echo -e) has nothing strange in it" "" "$(cd "${SCRIPT_DIR}" &&
    sed 's/[═║│─█░•]//g' install.sh lib/*.sh tui/*.sh | grep 'echo -e ' | LC_ALL=C grep '[^ -~	]' || true)"

echo "=== The terminal of the trials answers like a real one ==="
# Unanswered, gum waits 5 s for every box and never gets to the next one while Enter comes
_asked=$(timeout 20 python3 "${SCRIPT_DIR}/tests/e2e/keys.py" -t 10 -- python3 -c '
import os, select, sys, termios, tty
old = termios.tcgetattr(0); tty.setraw(0)
for q in ("]11;?\x07", "[6n", "[c"):
    os.write(1, ("\x1b" + q).encode())
    got = os.read(0, 99) if select.select([0], [], [], 3)[0] else b"nothing"
    os.write(1, got.replace(b"\x1b", b"ESC") + b"\n")
termios.tcsetattr(0, termios.TCSANOW, old)' 2>/dev/null | tr -d '\r' | paste -sd' ' -) || true
assert_eq "colour of the background, place of the cursor, kind of terminal" 'ESC]11;rgb:0000/0000/0000ESC\ ESC[1;1R ESC[?62c' "${_asked}"
# _burst <pieces, written 0.2 s apart>... — what comes back for all of them
_burst() {
    timeout 20 python3 "${SCRIPT_DIR}/tests/e2e/keys.py" -t 10 -- python3 -c '
import os, select, sys, termios, time, tty
old = termios.tcgetattr(0); tty.setraw(0)
for piece in sys.argv[1:]:
    os.write(1, piece.encode().decode("unicode_escape").encode("latin-1")); time.sleep(0.2)
got = b""
while select.select([0], [], [], 1)[0]: got += os.read(0, 99)
os.write(1, b"GOT " + got.replace(b"\x1b", b"ESC") + b"\n")
termios.tcsetattr(0, termios.TCSANOW, old)' "$@" 2>/dev/null | tr -d '\r' | grep -o 'GOT.*' || true
}
assert_eq "a question cut in two on the way (ssh)" 'GOT ESC]11;rgb:0000/0000/0000ESC\ESC[1;1R' "$(_burst '\x1b]11' ';?\x07\x1b[' '6n')"
assert_eq "answered in the order they were asked" 'GOT ESC[?62cESC[1;1RESC]10;rgb:ffff/ffff/ffffESC\' "$(_burst '\x1b[0c\x1b[6n\x1b]10;?\x1b\\')"

echo "=== An answer of the terminal that comes late is not a key ==="
# 24 characters after the ESC. The box read 20 of them, and the rest closed it unread.
_late=$(cd "${SCRIPT_DIR}" && timeout 30 python3 - <<'PY'
import os, pty, select, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", """export _VOID_INSTALLER=1 LIB_DIR=$PWD/lib DATA_DIR=$PWD/data LOG_FILE=/dev/null
for m in constants logging utils dialog; do source lib/$m.sh; done; DIALOG_CMD=gum; gum() { :; }; _gum_style_box() { :; }; _gum_backtitle() { :; }
stty -echo; _gum_drain_tty() { echo READY; }; dialog_msgbox T text; echo CLOSED"""])
out, sent, end = b"", 0, time.time() + 15
while time.time() < end and b"CLOSED" not in out:
    if select.select([fd], [], [], 0.5)[0]:
        try: out += os.read(fd, 4096)
        except OSError: break
    elif b"READY" in out:
        sent += 1
        os.write(fd, b"\x1b]11;rgb:ffff/ffff/ffff\x1b\\" if sent == 1 else b"x")
print(sent)
PY
) || true
assert_eq "the message is still there, a real key closes it" "2" "${_late}"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
