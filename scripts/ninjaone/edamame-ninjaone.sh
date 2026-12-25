#!/bin/sh
# EDAMAME with NinjaOne -- macOS and Linux (see docs/mdm/ninjaone.md).
#
# For the NinjaOne Automation Library: language ShellScript, Run as System.
# Reads the settings from NinjaOne custom fields, downloads the installer
# script of this repository at the commit pinned below, checks its SHA-256
# and runs it. The Hub PIN and the LLM key come from Secure custom fields,
# which NinjaOne serves only to scripts it runs from the Automation Library;
# they are never written to the output or to a command line.
#
# Preset parameters (positional):
#   $1  posture (default) | app      app on Linux = posture + the desktop GUI
#   $2  install (default) | uninstall
#
# Custom fields:
#   edamameuser         Hub account, user@domain
#   edamamepin          Hub PIN                        [Secure]
#   edamamedeviceid     device id suffix
#   edamamellmprovider  portal | claude | openai | ollama | none
#   edamamellmkey       Portal or provider API key     [Secure]
#   edamamellmmodel     model name
#   edamamellmbaseurl   Ollama URL or API base URL
#   edamameagenticmode  analyze | auto | disabled
#   edamameversion      latest or an exact version, e.g. 2.4.0 (must exist)
#
# Posture (and the app on Linux): every field is passed to the installer.
# App on macOS: the PIN and the key go to the secrets file the app's managed
# configuration reads; the other settings come from the managed settings
# profile (docs/app-configuration.md).
#
# What a field without a value does. A field that cannot be read stops the
# script with exit code 9.
#   Field               Posture, app on Linux               App on macOS
#   edamameuser,        both empty: the enrollment stays;   the PIN stays (the
#   edamamepin          one empty: exit code 2              user is not read)
#   edamamedeviceid     stays                               not read
#   edamamellmprovider  provider, key, model and base URL   nothing (only none
#                       stay, their fields are not used     has an effect)
#   edamamellmkey       stays while the provider is the     the key stays
#                       same; a new provider needs one
#   edamamellmmodel,    with a provider set: macOS: stay    not read
#   edamamellmbaseurl   while the provider is the same;
#                       Linux: removed (ollama URL: stays)
#   edamameagenticmode  with a provider set: analyze, on    not read
#                       every run; without: stays
#   edamameversion      the latest version is installed     the same
# To remove the LLM and its key: provider none (Posture: the mode becomes
# disabled). To remove the PIN and the key: uninstall. Nothing else does.
#
# Exit codes: those of the installer scripts (0 ok, 1 unexpected error,
# 2 invalid parameters, 3 unsupported platform, 4 download failed, 5 integrity
# check failed, 6 install failed, 7 configuration failed, 8 service not started)
# and 9: a custom field could not be read, or edamameversion does not exist;
# nothing was downloaded or changed.

set -eu
umask 077

# The installers this script runs. When they change: publish the new commit,
# then update the commit and the hashes together (tests/ninjaone_test.sh
# checks them).
INSTALLER_COMMIT=3d0a18f14420258d75a63e6ce10478e13a366afb
INSTALLER_BASE="https://raw.githubusercontent.com/edamametechnologies/auto_provisioning/${INSTALLER_COMMIT}"
SHA256_LINUX_POSTURE=ecaa9329886b071d91662daf49ddd2eefd81d18c24bfb83fbe8e66c810880100
SHA256_MACOS_POSTURE=7bcb62c7840d2f1c9e4a5788d540676c1c56dbe4ebf81dbb07a67c7dda95cf1b
SHA256_MACOS_APP=9f3cba504f165fdbbb7df238ca561e8b46126194f53b868c7a7d7d9ac5ac392f

SECRETS_DIR="/Library/Application Support/EDAMAME/Managed"
OS="$(uname -s)"
TMP_DIR=""
SECRETS_TMP=""
NINJA_CLI=""
# What ninjarmm-cli prints for a field it does not find.
NO_SUCH_FIELD="Unable to find the specified field"

log() { printf '%s [edamame-ninjaone] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
die() {
    _code="$1"
    shift
    log "ERROR: $*"
    exit "$_code"
}
# shellcheck disable=SC2329  # invoked through trap
cleanup() {
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then rm -rf "$TMP_DIR"; fi
    if [ -n "$SECRETS_TMP" ]; then rm -f "$SECRETS_TMP"; fi
}
# Leaves nothing behind, whether the script ends, fails or is stopped.
set_traps() {
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

find_ninja_cli() {
    if [ -n "${NINJA_DATA_PATH:-}" ] && [ -x "$NINJA_DATA_PATH/ninjarmm-cli" ]; then
        NINJA_CLI="$NINJA_DATA_PATH/ninjarmm-cli"
    elif [ "$OS" = Darwin ]; then
        NINJA_CLI=/Applications/NinjaRMMAgent/programdata/ninjarmm-cli
    else
        NINJA_CLI=/opt/NinjaRMMAgent/programdata/ninjarmm-cli
    fi
    [ -x "$NINJA_CLI" ] || die 2 "ninjarmm-cli not found: run this script as a NinjaOne automation"
}

# Sets FIELD to the value of the custom field $1, or to nothing when it has
# none, and logs which. A field that cannot be read stops the script: read as
# "no value", it would install another version than the one the organization
# chose. The value itself never reaches the log.
read_field() {
    _rc=0
    _state="set"
    FIELD="$("$NINJA_CLI" get "$1" 2>"$TMP_DIR/cli.err")" || _rc=$?
    _found=true
    case "$FIELD" in *"$NO_SUCH_FIELD"*) _found=false ;; esac
    if grep -qF "$NO_SUCH_FIELD" "$TMP_DIR/cli.err"; then _found=false; fi
    if [ "$_found" = false ]; then
        # The version has to be readable: renamed, or without the Automations
        # permission, it must not become "the latest version".
        [ "$1" != edamameversion ] || die 9 "custom field $1: NinjaOne finds no such field for this script. Create it with the value latest or an exact version, or restore its name and its Automations permission; nothing was changed"
        FIELD=""
        _state="not set (no such field, or automations may not read it)"
    elif [ "$_rc" -ne 0 ]; then
        FIELD=""
        die 9 "custom field $1: could not be read (ninjarmm-cli exit code $_rc); nothing was changed"
    fi
    case "$FIELD" in
        "") if [ "$_state" = set ]; then _state="not set"; fi ;;
        *[[:space:][:cntrl:]]*) die 2 "custom field $1: the value holds spaces or control characters" ;;
    esac
    if [ "$1$FIELD" = edamameversion ]; then _state="$_state, installing the latest version"; fi
    log "$1: $_state"
}

# Exports the custom field $1 as the installer parameter $2 when it is set.
pass_field() {
    read_field "$1"
    if [ -n "$FIELD" ]; then export "$2=$FIELD"; fi
}

# Removes what a run that was killed left in the secrets directory: only
# files with the name this script gives its temporary file.
remove_leftovers() {
    for _file in "$SECRETS_DIR"/.secrets.??????; do
        if [ -f "$_file" ] && [ ! -L "$_file" ]; then
            rm -f "$_file"
            log "Removed a temporary secrets file of an earlier run"
        fi
    done
}

# Writes the secrets file $1 with the values of standard input (PIN, key, and
# "remove" to take the key out) to $2. An empty value keeps what $1 holds.
# Prints written, empty (nothing is left to write) or unreadable ($1 is not a
# JSON object). The values stay off the command line, and an error text that
# quotes the file stays out of the output.
merge_secrets() {
    /usr/bin/osascript -l JavaScript -e '
function run(argv) {
  ObjC.import("Foundation");
  function text(data) {
    return $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js.replace(/^\uFEFF/, "");
  }
  var input = text($.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile).split("\n");
  var doc = {};
  if ($.NSFileManager.defaultManager.fileExistsAtPath(argv[0])) {
    try { doc = JSON.parse(text($.NSData.dataWithContentsOfFile(argv[0]))); } catch (e) { return "unreadable"; }
    if (doc === null || typeof doc !== "object" || Array.isArray(doc)) { return "unreadable"; }
  }
  if (input[0]) { doc.hub_pin = input[0]; }
  if (input[1]) { doc.llm_api_key = input[1]; }
  if (input[2] === "remove") { delete doc.llm_api_key; }
  if (!Object.keys(doc).some(function (k) { return doc[k] !== null; })) { return "empty"; }
  var out = $.NSString.alloc.initWithUTF8String(JSON.stringify(doc) + "\n");
  return out.writeToFileAtomicallyEncodingError(argv[1], false, $.NSUTF8StringEncoding, null) ? "written" : "failed";
}' "$1" "$2" 2>/dev/null
}

update_secrets_file() {
    # $1 = PIN, $2 = key (nothing: keep the one on the device), $3 = keep | remove
    _file="$SECRETS_DIR/secrets.json"
    if [ -z "$1$2" ]; then
        if [ "$3" = keep ] || [ ! -e "$_file" ]; then return 0; fi
    fi
    (umask 022 && mkdir -p "$SECRETS_DIR") || die 7 "cannot create $SECRETS_DIR"
    if ! chown root:wheel "$SECRETS_DIR" || ! chmod 0755 "$SECRETS_DIR"; then die 7 "cannot set the owner of $SECRETS_DIR"; fi
    SECRETS_TMP="$(mktemp "$SECRETS_DIR/.secrets.XXXXXX")" || die 7 "cannot write in $SECRETS_DIR"
    _result="$(printf '%s\n%s\n%s\n' "$1" "$2" "$3" | merge_secrets "$_file" "$SECRETS_TMP")" || _result=failed
    case "$_result" in
        written)
            if ! chown root:wheel "$SECRETS_TMP" || ! chmod 0600 "$SECRETS_TMP" || ! mv -f "$SECRETS_TMP" "$_file"; then die 7 "cannot write $_file"; fi
            log "Wrote $_file"
            ;;
        empty)
            rm -f "$_file" || die 7 "cannot delete $_file"
            rm -f "$SECRETS_TMP"
            log "Removed $_file: it held no other secret"
            ;;
        unreadable) die 7 "$_file is not a JSON object, so its secrets cannot be kept. It was left as it is: correct or delete it, then run the script again" ;;
        *) die 7 "cannot write $_file" ;;
    esac
    SECRETS_TMP=""
}

fetch() {
    # $1 = URL, $2 = destination
    if command -v curl >/dev/null 2>&1; then
        curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 5 -o "$2" "$1"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$2" "$1"
    else
        die 4 "neither curl nor wget is installed: install one of them, then run the script again"
    fi
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

select_installer() {
    # $1 = product; sets INSTALLER_PATH, INSTALLER_SHA256 and INSTALLER_SHELL.
    case "$OS-$1" in
        Linux-posture | Linux-app)
            INSTALLER_PATH=scripts/linux/install-edamame-posture.sh
            INSTALLER_SHA256="$SHA256_LINUX_POSTURE"
            INSTALLER_SHELL="sh"
            ;;
        Darwin-posture)
            INSTALLER_PATH=scripts/macos/install-edamame-posture.sh
            INSTALLER_SHA256="$SHA256_MACOS_POSTURE"
            INSTALLER_SHELL="bash"
            ;;
        Darwin-app)
            INSTALLER_PATH=scripts/macos/install-edamame-app.sh
            INSTALLER_SHA256="$SHA256_MACOS_APP"
            INSTALLER_SHELL="bash"
            ;;
        *) die 3 "this script is for macOS and Linux; on Windows use Invoke-EdamameNinjaOne.ps1" ;;
    esac
}

run_installer() {
    # Returns the installer's exit code.
    fetch "$INSTALLER_BASE/$INSTALLER_PATH" "$TMP_DIR/installer.sh" || die 4 "download failed: $INSTALLER_BASE/$INSTALLER_PATH"
    _got="$(sha256_of "$TMP_DIR/installer.sh")"
    [ "$_got" = "$INSTALLER_SHA256" ] || die 5 "SHA-256 mismatch for $INSTALLER_PATH (got $_got, expected $INSTALLER_SHA256)"
    log "Running $INSTALLER_PATH ($EDAMAME_ACTION)"
    "$INSTALLER_SHELL" "$TMP_DIR/installer.sh"
}

main() {
    _product="${1:-posture}"
    export EDAMAME_ACTION="${2:-install}"
    case "$_product" in posture | app) ;; *) die 2 "the first parameter must be posture or app" ;; esac
    case "$EDAMAME_ACTION" in install | uninstall) ;; *) die 2 "the second parameter must be install or uninstall" ;; esac
    select_installer "$_product"
    # The custom fields decide: a setting left in the environment of the machine
    # would reach the installer although the output says "not set".
    unset EDAMAME_USER EDAMAME_DOMAIN EDAMAME_PIN EDAMAME_PIN_FILE EDAMAME_DEVICE_ID EDAMAME_VERSION EDAMAME_INSTALL_APP \
        EDAMAME_LLM_PROVIDER EDAMAME_LLM_API_KEY EDAMAME_LLM_API_KEY_FILE EDAMAME_LLM_MODEL EDAMAME_LLM_BASE_URL EDAMAME_AGENTIC_MODE
    set_traps
    TMP_DIR="$(mktemp -d)" || die 1 "cannot create a temporary directory"
    if [ "$OS-$_product" = Darwin-app ]; then remove_leftovers; fi

    if [ "$EDAMAME_ACTION" = install ]; then
        find_ninja_cli
        pass_field edamameversion EDAMAME_VERSION
        if [ "$OS-$_product" = Darwin-app ]; then
            read_field edamamepin
            _pin="$FIELD"
            read_field edamamellmkey
            _key="$FIELD"
            read_field edamamellmprovider
            _keep_key=keep
            if [ "$FIELD" = none ]; then
                log "edamamellmprovider is none: the LLM key is removed from the device"
                _key=""
                _keep_key=remove
            fi
            update_secrets_file "$_pin" "$_key" "$_keep_key"
        else
            pass_field edamameuser EDAMAME_USER
            pass_field edamamepin EDAMAME_PIN
            pass_field edamamedeviceid EDAMAME_DEVICE_ID
            pass_field edamamellmprovider EDAMAME_LLM_PROVIDER
            pass_field edamamellmkey EDAMAME_LLM_API_KEY
            pass_field edamamellmmodel EDAMAME_LLM_MODEL
            pass_field edamamellmbaseurl EDAMAME_LLM_BASE_URL
            pass_field edamameagenticmode EDAMAME_AGENTIC_MODE
            if [ "${EDAMAME_LLM_PROVIDER:-}" = none ]; then
                # The installers refuse a mode other than disabled without a
                # provider; none has to work whatever the mode field inherits.
                case "$FIELD" in analyze | auto) log "edamamellmprovider is none: the mode is disabled, not $FIELD" ;; esac
                export EDAMAME_AGENTIC_MODE=disabled
                unset EDAMAME_LLM_API_KEY EDAMAME_LLM_MODEL EDAMAME_LLM_BASE_URL
            fi
            if [ "$_product" = app ]; then export EDAMAME_INSTALL_APP=true; fi
        fi
    fi

    _rc=0
    run_installer || _rc=$?
    log "Installer exit code $_rc"
    if [ "$_rc" -eq 0 ] && [ "$OS-$_product-$EDAMAME_ACTION" = Darwin-app-uninstall ] && [ -e "$SECRETS_DIR/secrets.json" ]; then
        rm -f "$SECRETS_DIR/secrets.json" || die 7 "cannot delete $SECRETS_DIR/secrets.json"
        log "Removed $SECRETS_DIR/secrets.json: the app is removed"
    fi
    return "$_rc"
}

# Test hook: `EDAMAME_PROVISIONING_LIB=1 . ./edamame-ninjaone.sh` loads the
# functions without running anything (tests/ninjaone_test.sh).
if [ "${EDAMAME_PROVISIONING_LIB:-}" = 1 ]; then
    # shellcheck disable=SC2317
    return 0 2>/dev/null || exit 0
fi

# NinjaOne shows the script's output: one stream keeps the lines in order.
exec 2>&1
[ "$(id -u)" -eq 0 ] || die 2 "run as root (Run as: System)"
main "$@"
