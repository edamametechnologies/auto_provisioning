#!/bin/sh
# shellcheck disable=SC2030,SC2031,SC2034,SC2329  # the test subshells export and override on purpose
# Unit tests for scripts/ninjaone/edamame-ninjaone.sh: field reading, what the
# installer receives, the macOS secrets file, exit codes, and the pinned
# installers of both NinjaOne scripts. Uses a stub ninjarmm-cli and a stub
# installer; needs no root and no network.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/.."
SCRIPT="$ROOT/scripts/ninjaone/edamame-ninjaone.sh"
PS_SCRIPT="$ROOT/scripts/ninjaone/Invoke-EdamameNinjaOne.ps1"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILS=0
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
pass() { echo "ok:   $*"; }
for _v in $(env | sed -n 's/^\(EDAMAME_[A-Z0-9_]*\)=.*/\1/p'); do unset "$_v"; done

# The macOS cases start the stub installer with bash; a system without it
# (Alpine) uses its sh for that, and skips the check of the macOS installer.
HAS_BASH=true
if ! command -v bash >/dev/null 2>&1; then
    HAS_BASH=false
    mkdir -p "$WORK/shell"
    printf '#!/bin/sh\nexec sh "$@"\n' >"$WORK/shell/bash"
    chmod +x "$WORK/shell/bash"
    PATH="$PATH:$WORK/shell"
fi

PIN=246810
KEY=edm_test_key_1234567890

mkdir -p "$WORK/ninja" "$WORK/fields" "$WORK/broken"
echo 0 >"$WORK/missing_rc"
cat >"$WORK/ninja/ninjarmm-cli" <<EOF2
#!/bin/sh
echo "\$*" >>"$WORK/cli.log"
if [ -f "$WORK/broken/\$2" ]; then echo "agent $KEY not reachable"; echo "error $KEY" >&2; exit 1; fi
if [ -f "$WORK/fields/\$2" ]; then cat "$WORK/fields/\$2"; exit 0; fi
if [ -f "$WORK/missing_on_stderr" ]; then echo "Unable to find the specified field." >&2; exit 1; fi
echo "Unable to find the specified field."
exit "\$(cat "$WORK/missing_rc")"
EOF2
chmod +x "$WORK/ninja/ninjarmm-cli"
cat >"$WORK/installer.sh" <<EOF2
env | grep '^EDAMAME_' | grep -v '^EDAMAME_PROVISIONING_LIB=' | sort >"$WORK/installer.env"
exit "\${STUB_RC:-0}"
EOF2

field() { printf '%s\n' "$2" >"$WORK/fields/$1"; }
reset() {
    rm -f "$WORK"/fields/* "$WORK"/broken/* "$WORK/cli.log" "$WORK/installer.env" "$WORK/url"
    rm -rf "$WORK/managed"
    : >"$WORK/fields/edamameversion"
}
# run <os> <args...>: main with the stubs; output in $WORK/out, exit code in RC.
run() {
    _os="$1"
    shift
    rm -f "$WORK/installer.env" "$WORK/url"
    (
        export EDAMAME_PROVISIONING_LIB=1 NINJA_DATA_PATH="${TEST_NINJA_DIR:-$WORK/ninja}"
        # shellcheck disable=SC1090
        . "$SCRIPT"
        OS="$_os"
        SECRETS_DIR="$WORK/managed"
        _sha="$(sha256_of "$WORK/installer.sh")"
        SHA256_LINUX_POSTURE="$_sha" SHA256_MACOS_POSTURE="$_sha" SHA256_MACOS_APP="${TEST_SHA:-$_sha}"
        fetch() {
            echo "$1" >"$WORK/url"
            [ -z "${TEST_FETCH_FAILS:-}" ] && cp "$WORK/installer.sh" "$2"
        }
        chown() { :; }
        ${TEST_HOOK:-:}
        main "$@"
    ) >"$WORK/out" 2>&1
    RC=$?
}
expect_rc() { if [ "$RC" -eq "$1" ]; then pass "$2 -> exit $1"; else fail "$2: exit $RC, want $1: $(cat "$WORK/out")"; fi; }
got() { sed -n "s/^$1=//p" "$WORK/installer.env" 2>/dev/null; }
expect_env() { if [ "$(got "$1")" = "$2" ]; then pass "$3"; else fail "$3 ($1: got '$(got "$1")', want '$2')"; fi; }
no_secret_in_output() {
    if grep -q -e "$PIN" -e "$KEY" "$WORK/out"; then fail "$1: a secret is in the output"; else pass "$1: no secret in the output"; fi
}
not_run() { if [ -f "$WORK/installer.env" ]; then fail "$1: the installer ran"; else pass "$1: the installer did not run"; fi; }

# 1. Posture: every field reaches the installer, on both systems.
for os in Linux Darwin; do
    reset
    field edamameuser fleet@example.com
    field edamamepin "$PIN"
    field edamamedeviceid web-01
    field edamamellmprovider portal
    field edamamellmkey "$KEY"
    field edamamellmmodel some-model
    field edamamellmbaseurl https://llm.example.com/v1
    field edamameagenticmode auto
    field edamameversion 2.3.6
    run "$os"
    expect_rc 0 "$os posture"
    expect_env EDAMAME_ACTION install "$os posture: action"
    expect_env EDAMAME_USER fleet@example.com "$os posture: user"
    expect_env EDAMAME_PIN "$PIN" "$os posture: pin"
    expect_env EDAMAME_DEVICE_ID web-01 "$os posture: device id"
    expect_env EDAMAME_LLM_PROVIDER portal "$os posture: provider"
    expect_env EDAMAME_LLM_API_KEY "$KEY" "$os posture: key"
    expect_env EDAMAME_LLM_MODEL some-model "$os posture: model"
    expect_env EDAMAME_LLM_BASE_URL https://llm.example.com/v1 "$os posture: base url"
    expect_env EDAMAME_AGENTIC_MODE auto "$os posture: mode"
    expect_env EDAMAME_VERSION 2.3.6 "$os posture: version"
    no_secret_in_output "$os posture"
    if [ -e "$WORK/managed" ]; then fail "$os posture: wrote the app's secrets file"; else pass "$os posture: no app secrets file"; fi
done

# 2. Fields without a value, or that do not exist, are not passed.
reset
field edamameversion 2.3.6
: >"$WORK/fields/edamameuser"
run Linux posture install
expect_rc 0 "missing fields"
if [ "$(cat "$WORK/installer.env")" = "$(printf 'EDAMAME_ACTION=install\nEDAMAME_VERSION=2.3.6')" ]; then pass "missing fields: nothing else is passed"; else fail "missing fields: $(cat "$WORK/installer.env")"; fi
if grep -q 'edamamellmkey: not set' "$WORK/out"; then pass "missing fields: reported"; else fail "missing fields: not reported"; fi
for how in 1 stderr; do
    if [ "$how" = stderr ]; then : >"$WORK/missing_on_stderr"; else echo "$how" >"$WORK/missing_rc"; fi
    run Linux posture install
    expect_rc 0 "missing fields, reported with exit code 1 ($how)"
done
rm -f "$WORK/missing_on_stderr"
echo 0 >"$WORK/missing_rc"

# 2b. The version: no value is the latest one, and is said; a field that is
# not there (renamed, no permission) stops the script.
reset
run Linux posture install
expect_rc 0 "no version"
expect_env EDAMAME_VERSION "" "no version: none is passed"
if grep -q 'edamameversion: not set, installing the latest version' "$WORK/out"; then pass "no version: reported"; else fail "no version: $(cat "$WORK/out")"; fi
for args in "Linux posture" "Darwin posture" "Darwin app"; do
    reset
    rm -f "$WORK/fields/edamameversion"
    # shellcheck disable=SC2086
    run $args install
    expect_rc 9 "$args: the version field is not there"
    not_run "$args: the version field is not there"
done

# 2c. A field that cannot be read stops the script before it downloads or
# writes anything, and the message names the field.
for args in "Linux posture" "Darwin posture" "Linux app" "Darwin app"; do
    case "$args" in
        "Darwin app") fields="edamameversion edamamepin edamamellmkey edamamellmprovider" ;;
        *) fields="edamameversion edamameuser edamamepin edamamedeviceid edamamellmprovider edamamellmkey edamamellmmodel edamamellmbaseurl edamameagenticmode" ;;
    esac
    for f in $fields; do
        reset
        field edamameversion 2.3.5
        field edamamepin "$PIN"
        : >"$WORK/broken/$f"
        # shellcheck disable=SC2086
        run $args install
        if [ "$RC" -eq 9 ] && grep -q "ERROR: custom field $f: could not be read" "$WORK/out" &&
            [ ! -e "$WORK/url" ] && [ ! -e "$WORK/managed" ] && ! grep -q -e "$KEY" -e "$PIN" "$WORK/out"; then
            pass "$args: $f cannot be read -> exit 9, nothing done"
        else
            fail "$args: $f cannot be read: exit $RC, $(cat "$WORK/out")"
        fi
    done
done

# 2d. Provider none turns the mode off whatever the mode field holds.
for os in Linux Darwin; do
    for mode in analyze auto disabled ""; do
        reset
        field edamamellmprovider none
        field edamamellmkey "$KEY"
        field edamamellmmodel some-model
        field edamamellmbaseurl https://llm.example.com/v1
        field edamameagenticmode "$mode"
        run "$os"
        expect_rc 0 "$os: provider none, mode '$mode'"
        if [ "$(cat "$WORK/installer.env")" = "$(printf 'EDAMAME_ACTION=install\nEDAMAME_AGENTIC_MODE=disabled\nEDAMAME_LLM_PROVIDER=none')" ]; then pass "$os: provider none, mode '$mode': disabled, without the key"; else fail "$os: provider none, mode '$mode': $(sed 's/KEY=.*/KEY=/' "$WORK/installer.env")"; fi
        lines="$(grep -c "the mode is disabled, not $mode\$" "$WORK/out")"
        case "$mode" in analyze | auto) want=1 ;; *) want=0 ;; esac
        if [ "$lines" -eq "$want" ]; then pass "$os: provider none, mode '$mode': $want log line"; else fail "$os: provider none, mode '$mode': $lines log lines"; fi
    done
done
# The real installers accept what the script passes, and drop the key.
for real in "sh:scripts/linux/install-edamame-posture.sh" "bash:scripts/macos/install-edamame-posture.sh"; do
    if [ "${real%%:*}$HAS_BASH" = bashfalse ]; then
        echo "skip: bash is not available; ${real#*:} is not checked"
        continue
    fi
    printf 'agentic_provider: "edamame"\nagentic_mode: "analyze"\nllm_api_key: "%s"\n' "$KEY" >"$WORK/real.conf"
    # shellcheck disable=SC2016
    env EDAMAME_PROVISIONING_LIB=1 EDAMAME_TEST_CONF="$WORK/real.conf" EDAMAME_LOG_FILE=/dev/null EDAMAME_LLM_PROVIDER=none EDAMAME_AGENTIC_MODE=disabled \
        "${real%%:*}" -c '. "$1"; validate; render_conf' - "$ROOT/${real#*:}" >"$WORK/real.out" 2>&1
    RC=$?
    expect_rc 0 "provider none with ${real#*:}"
    if grep -q '^agentic_mode: "disabled"' "$WORK/real.out" && ! grep -q "$KEY" "$WORK/real.out"; then pass "provider none with ${real#*:}: disabled, key gone"; else fail "provider none with ${real#*:}: $(sed "s/$KEY/KEY/" "$WORK/real.out")"; fi
done

# 3. A value with spaces (an error text, a pasted line) is refused, not shown.
for f in edamamepin edamamellmkey; do
    reset
    field "$f" "$KEY with a space"
    run Linux
    expect_rc 2 "$f with spaces"
    no_secret_in_output "$f with spaces"
    not_run "$f with spaces"
done

# 4. App on Linux: posture plus the GUI.
reset
field edamamepin "$PIN"
run Linux app
expect_rc 0 "Linux app"
expect_env EDAMAME_INSTALL_APP true "Linux app: GUI requested"
expect_env EDAMAME_PIN "$PIN" "Linux app: pin"

# 5. App on macOS: secrets file, and no secret for the installer. Merging the
# file needs osascript, which only macOS has.
SECRETS="$WORK/managed/secrets.json"
fail_rm() { rm() { case "$*" in *secrets.json*) return 1 ;; esac; command rm "$@"; }; }
only_secrets_file() {
    # shellcheck disable=SC2010
    if [ "$(ls -A "$WORK/managed" | grep -c .)" -eq 1 ] && [ -f "$SECRETS" ]; then pass "$1: no other file in the directory"; else fail "$1: files in the secrets directory: $(ls -A "$WORK/managed")"; fi
}
holds() { if [ "$(cat "$SECRETS" 2>/dev/null)" = "$1" ]; then pass "$2"; else fail "$2: $(cat "$SECRETS" 2>&1)"; fi; }
if [ -x /usr/bin/osascript ]; then
    reset
    field edamamepin "$PIN"
    field edamamellmkey "$KEY"
    field edamameuser alice@example.com
    field edamameversion 2.3.6
    run Darwin app
    expect_rc 0 "macOS app"
    BOTH="{\"hub_pin\":\"$PIN\",\"llm_api_key\":\"$KEY\"}"
    holds "$BOTH" "macOS app: secrets file"
    # shellcheck disable=SC2012
    case "$(ls -l "$SECRETS")" in -rw-------*) pass "macOS app: secrets file is 0600" ;; *) fail "macOS app: secrets file mode" ;; esac
    only_secrets_file "macOS app"
    if [ "$(cat "$WORK/installer.env")" = "$(printf 'EDAMAME_ACTION=install\nEDAMAME_VERSION=2.3.6')" ]; then pass "macOS app: only the version is passed"; else fail "macOS app: $(sed 's/=.*//' "$WORK/installer.env")"; fi
    no_secret_in_output "macOS app"

    # A field without a value keeps the secret that is on the device.
    for f in edamamepin edamamellmkey; do
        rm -f "$WORK/fields/edamamepin" "$WORK/fields/edamamellmkey"
        : >"$WORK/fields/$f"
        if [ "$f" = edamamepin ]; then field edamamellmkey new_key; else field edamamepin 111111; fi
        printf '%s\n' "$BOTH" >"$SECRETS"
        run Darwin app
        expect_rc 0 "macOS app: $f without a value"
        if [ "$f" = edamamepin ]; then holds "{\"hub_pin\":\"$PIN\",\"llm_api_key\":\"new_key\"}" "macOS app: the PIN is kept, the key replaced"; else holds "{\"hub_pin\":\"111111\",\"llm_api_key\":\"$KEY\"}" "macOS app: the key is kept, the PIN replaced"; fi
        only_secrets_file "macOS app: $f without a value"
        no_secret_in_output "macOS app: $f without a value"
    done
    rm -f "$WORK/fields/edamamepin" "$WORK/fields/edamamellmkey"
    printf '%s\n' "$BOTH" >"$SECRETS"
    run Darwin app
    expect_rc 0 "macOS app without secrets"
    holds "$BOTH" "macOS app without secrets: the file is left as it was"

    # A file written by hand, with several lines and the reserved field.
    printf '\357\273\277{\n  "hub_pin": "%s",\n  "hub_enrollment_token": null\n}\n' "$PIN" >"$SECRETS"
    field edamamellmkey "$KEY"
    run Darwin app
    expect_rc 0 "macOS app: a file written by hand"
    holds "{\"hub_pin\":\"$PIN\",\"hub_enrollment_token\":null,\"llm_api_key\":\"$KEY\"}" "macOS app: a file written by hand is completed"

    # Provider none takes the key out, and the file with it when it held
    # nothing else.
    field edamamellmprovider none
    printf '%s\n' "$BOTH" >"$SECRETS"
    run Darwin app
    expect_rc 0 "macOS app: provider none"
    holds "{\"hub_pin\":\"$PIN\"}" "macOS app: provider none removes the key only"
    printf '{"llm_api_key": "%s"}\n' "$KEY" >"$SECRETS"
    run Darwin app
    expect_rc 0 "macOS app: provider none, no PIN"
    if [ -z "$(ls -A "$WORK/managed")" ]; then pass "macOS app: provider none removes a file without another secret"; else fail "macOS app: provider none left $(ls -A "$WORK/managed")"; fi
    printf '{"llm_api_key": "%s"}\n' "$KEY" >"$SECRETS"
    TEST_HOOK=fail_rm
    run Darwin app
    TEST_HOOK=""
    expect_rc 7 "macOS app: provider none, the file cannot be deleted"
    if grep -q 'ERROR: cannot delete .*secrets.json' "$WORK/out" && ! grep -q 'Removed ' "$WORK/out"; then pass "macOS app: it is reported"; else fail "macOS app: a file that cannot be deleted: $(cat "$WORK/out")"; fi
    rm -f "$WORK/fields/edamamellmprovider"

    # A file that cannot be parsed stays as it is, and is not quoted.
    for bad in "{\"hub_pin\": \"$PIN\"" "[\"$PIN\"]" "$PIN" ""; do
        printf '%s' "$bad" >"$SECRETS"
        run Darwin app
        expect_rc 7 "macOS app: a file that is not a JSON object"
        holds "$bad" "macOS app: that file is left as it is"
        only_secrets_file "macOS app: that file"
        no_secret_in_output "macOS app: that file"
        not_run "macOS app: that file"
    done

    # Quotes, backslashes and accents are written as JSON.
    rm -f "$SECRETS"
    field edamamellmkey 'a"b\cé'
    run Darwin app
    holds '{"llm_api_key":"a\"b\\cé"}' "macOS app: special characters are escaped"

    # A write that fails and a run that is stopped leave no second copy.
    fail_chmod() { chmod() { if [ "$1" = 0600 ]; then return 1; else command chmod "$@"; fi; }; }
    fail_merge() { merge_secrets() { cat >"$2"; return 1; }; }
    for h in fail_chmod fail_merge; do
        printf '{"hub_pin": "%s"}' "$PIN" >"$SECRETS"
        TEST_HOOK=$h
        run Darwin app
        TEST_HOOK=""
        expect_rc 7 "macOS app: $h"
        holds "{\"hub_pin\": \"$PIN\"}" "macOS app: $h: the file is left as it was"
        only_secrets_file "macOS app: $h"
        not_run "macOS app: $h"
    done
else
    echo "skip: osascript is not available; the macOS secrets file is not checked"
fi
cat >"$WORK/stopped.sh" <<EOF2
export EDAMAME_PROVISIONING_LIB=1 NINJA_DATA_PATH="$WORK/ninja" TMPDIR="$WORK/tmp"
. "$SCRIPT"
OS=Darwin
SECRETS_DIR="$WORK/managed"
chown() { :; }
MAIN_PID=\$\$
merge_secrets() { cat >"\$2"; kill -TERM "\$MAIN_PID"; sleep 1; echo written; }
main app
EOF2
for shell in sh dash bash; do
    command -v "$shell" >/dev/null 2>&1 || continue
    reset
    mkdir -p "$WORK/managed" "$WORK/tmp"
    printf '{"hub_pin": "%s"}' "$PIN" >"$SECRETS"
    field edamamepin 111111
    "$shell" "$WORK/stopped.sh" >"$WORK/out" 2>&1
    RC=$?
    expect_rc 143 "$shell: stopped while it writes the secrets file"
    holds "{\"hub_pin\": \"$PIN\"}" "$shell: stopped: the file is left as it was"
    only_secrets_file "$shell: stopped"
    if [ -z "$(ls -A "$WORK/tmp")" ]; then pass "$shell: stopped: no temporary directory left"; else fail "$shell: stopped: left $(ls -A "$WORK/tmp")"; fi
done

# 5b. What a killed run left goes at the next start, and nothing else does.
for action in install uninstall; do
    reset
    mkdir -p "$WORK/managed/.secrets.folder" "$WORK/other"
    echo x >"$WORK/managed/.secrets.Ab12Cd"
    echo x >"$WORK/managed/.secrets.long-name"
    echo x >"$WORK/managed/other"
    echo x >"$WORK/other/.secrets.Ab12Cd"
    run Darwin app "$action"
    expect_rc 0 "leftover, $action"
    if [ ! -e "$WORK/managed/.secrets.Ab12Cd" ]; then pass "leftover, $action: removed"; else fail "leftover, $action: still there"; fi
    if [ -d "$WORK/managed/.secrets.folder" ] && [ -f "$WORK/managed/.secrets.long-name" ] && [ -f "$WORK/managed/other" ] && [ -f "$WORK/other/.secrets.Ab12Cd" ]; then pass "leftover, $action: nothing else is removed"; else fail "leftover, $action: another file was removed"; fi
done

# 6. Uninstall reads no field; the app's secrets file goes with the app.
reset
mkdir -p "$WORK/managed"
echo '{"hub_pin": "1"}' >"$SECRETS"
STUB_RC=6 && export STUB_RC
run Darwin app uninstall
unset STUB_RC
expect_rc 6 "macOS app uninstall that fails"
if [ -f "$SECRETS" ]; then pass "failed uninstall keeps the secrets file"; else fail "failed uninstall removed the secrets file"; fi
TEST_HOOK=fail_rm
run Darwin app uninstall
TEST_HOOK=""
expect_rc 7 "macOS app uninstall, the secrets file cannot be deleted"
if grep -q 'ERROR: cannot delete .*secrets.json' "$WORK/out" && ! grep -q 'Removed ' "$WORK/out"; then pass "uninstall: it is reported"; else fail "uninstall: a file that cannot be deleted: $(cat "$WORK/out")"; fi
run Darwin app uninstall
expect_rc 0 "macOS app uninstall"
expect_env EDAMAME_ACTION uninstall "macOS app uninstall: action"
if [ -e "$SECRETS" ]; then fail "uninstall left the secrets file"; else pass "uninstall removes the secrets file"; fi
run Darwin app uninstall
expect_rc 0 "macOS app uninstall without a secrets file"
if grep -q 'Removed ' "$WORK/out"; then fail "uninstall reports a file that was not there"; else pass "uninstall without a secrets file reports none"; fi
if [ -f "$WORK/cli.log" ]; then fail "uninstall read a custom field"; else pass "uninstall reads no custom field"; fi

# 6b. A setting in the environment of the machine does not replace a field.
reset
(
    export EDAMAME_USER=other EDAMAME_DOMAIN=example.net EDAMAME_PIN=1 EDAMAME_PIN_FILE=/x EDAMAME_DEVICE_ID=x EDAMAME_VERSION=1.0.0 EDAMAME_INSTALL_APP=true \
        EDAMAME_LLM_PROVIDER=openai EDAMAME_LLM_API_KEY=x EDAMAME_LLM_API_KEY_FILE=/x EDAMAME_LLM_MODEL=x EDAMAME_LLM_BASE_URL=x EDAMAME_AGENTIC_MODE=auto
    run Linux
    exit "$RC"
)
RC=$?
expect_rc 0 "settings in the environment"
if [ "$(cat "$WORK/installer.env")" = "EDAMAME_ACTION=install" ]; then pass "settings in the environment: not passed"; else fail "settings in the environment: $(cat "$WORK/installer.env")"; fi

# 7. Failures.
mkdir -p "$WORK/bin"
ln -sf "$(command -v date)" "$WORK/bin/date"
(
    export EDAMAME_PROVISIONING_LIB=1
    # shellcheck disable=SC1090
    . "$SCRIPT"
    PATH="$WORK/bin"
    fetch https://example.com/x "$WORK/x"
) >"$WORK/out" 2>&1
RC=$?
expect_rc 4 "neither curl nor wget"
if grep -q 'ERROR: neither curl nor wget is installed' "$WORK/out"; then pass "neither curl nor wget: named"; else fail "neither curl nor wget: $(cat "$WORK/out")"; fi
reset
STUB_RC=8 && export STUB_RC
run Linux
unset STUB_RC
expect_rc 8 "the installer's exit code is returned"
reset
TEST_FETCH_FAILS=1
run Linux
TEST_FETCH_FAILS=""
expect_rc 4 "download failure"
not_run "download failure"
TEST_SHA=0000000000000000000000000000000000000000000000000000000000000000
run Darwin app
TEST_SHA=""
expect_rc 5 "hash mismatch"
not_run "hash mismatch"
run Linux agent
expect_rc 2 "unknown product"
run Linux posture remove
expect_rc 2 "unknown action"
run FreeBSD posture
expect_rc 3 "unsupported system"
TEST_NINJA_DIR="$WORK/none"
if [ ! -x /opt/NinjaRMMAgent/programdata/ninjarmm-cli ]; then
    run Linux
    expect_rc 2 "ninjarmm-cli missing"
fi
TEST_NINJA_DIR=""

# 8. The pinned installers: one commit for both scripts, and the hashes are
# those of the files at that commit.
sha_stdin() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | awk '{print $1}'; }
COMMIT="$(sed -n 's/^INSTALLER_COMMIT=//p' "$SCRIPT")"
PS_COMMIT="$(sed -n "s/^\$InstallerCommit = '\(.*\)'.*/\1/p" "$PS_SCRIPT")"
if [ -n "$COMMIT" ] && [ "$COMMIT" = "$PS_COMMIT" ]; then pass "both scripts pin the same commit"; else fail "the pinned commits differ: '$COMMIT' '$PS_COMMIT'"; fi
if git -C "$ROOT" cat-file -e "$COMMIT^{commit}" 2>/dev/null; then
    check_pin() {
        # $1 = script, $2 = installer path
        _want="$(git -C "$ROOT" show "$COMMIT:$2" | sha_stdin)"
        if grep -q "$_want" "$1"; then pass "pin: $2"; else fail "pin: $2 at $COMMIT has SHA-256 $_want"; fi
        if [ "$(sha_stdin <"$ROOT/$2")" != "$_want" ]; then echo "note: $2 has changed since the pinned commit; update the pin once the change is published"; fi
    }
    check_pin "$SCRIPT" scripts/linux/install-edamame-posture.sh
    check_pin "$SCRIPT" scripts/macos/install-edamame-posture.sh
    check_pin "$SCRIPT" scripts/macos/install-edamame-app.sh
    check_pin "$PS_SCRIPT" scripts/windows/Install-EdamamePosture.ps1
    check_pin "$PS_SCRIPT" scripts/windows/Install-EdamameApp.ps1
else
    echo "skip: commit $COMMIT is not in this clone; pinned hashes not checked"
fi

echo
if [ $FAILS -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILURE(S)"; fi
[ $FAILS -eq 0 ]
