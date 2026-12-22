#!/bin/sh
# Tests for tools/check_policy_keys.py: it accepts this repository, and names
# the file and the key when one of the four files lacks a key or has another.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILS=0
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
pass() { echo "ok:   $*"; }

DOC=docs/app-configuration.md
PROFILE=profiles/macos/edamame-managed-settings.mobileconfig
REG=profiles/windows/edamame-managed-settings.reg
ADMX=profiles/windows/admx/EDAMAME.admx

fresh() {
    for f in "$DOC" "$PROFILE" "$REG" "$ADMX"; do
        mkdir -p "$WORK/$(dirname "$f")"
        cp "$ROOT/$f" "$WORK/$f"
    done
}
# edit <file> <awk program>
edit() {
    fresh
    awk "$2" "$WORK/$1" >"$WORK/new"
    if cmp -s "$WORK/new" "$WORK/$1"; then fail "the edit of $1 changed nothing"; fi
    mv "$WORK/new" "$WORK/$1"
}
# reports <text> <label>: the check fails and one of its lines holds the text.
reports() {
    python3 "$ROOT/tools/check_policy_keys.py" "$WORK" >"$WORK/out" 2>&1
    _rc=$?
    if [ "$_rc" -eq 1 ] && grep -qF "$1" "$WORK/out"; then pass "$2"; else fail "$2: exit $_rc, $(cat "$WORK/out")"; fi
}

if python3 "$ROOT/tools/check_policy_keys.py" "$ROOT" >"$WORK/out" 2>&1; then pass "this repository"; else fail "this repository: $(cat "$WORK/out")"; fi

# shellcheck disable=SC2016
edit "$DOC" '!/^\| `UpdateChannel`/'
for f in "$PROFILE" "$REG" "$ADMX"; do reports "$f: UpdateChannel is not expected here" "missing from the table: named for $f"; done
edit "$PROFILE" '/<key>UpdateChannel</ { skip = 2 } skip-- > 0 { next } { print }'
reports "$PROFILE: UpdateChannel is missing" "missing from the macOS profile"
edit "$REG" '!/^"UpdateChannel"=/'
reports "$REG: UpdateChannel is missing" "missing from the registry file"
edit "$REG" '!/^"HubEmailSource"=/'
reports "$REG: HubEmailSource is missing" "missing from the registry file, named in a comment only"
edit "$REG" '!/^;.*HubEmail,/'
reports "$REG: HubEmail is missing" "missing from the comments of the registry file"
edit "$ADMX" '{ gsub(/valueName="UpdateChannel"/, "valueName=\"UpdateChanel\""); print }'
reports "$ADMX: UpdateChannel is missing" "misspelled in the ADMX: the right one is missing"
reports "$ADMX: UpdateChanel is not expected here" "misspelled in the ADMX: the wrong one is named"
edit "$PROFILE" '{ gsub(/<key>HubEmail</, "<key>HubEmailSource<"); print }'
reports "$PROFILE: HubEmailSource is not expected here" "a Windows key in the macOS profile"
edit "$DOC" '!/^\| `/'
reports "$DOC: no key found" "no table"

echo
if [ $FAILS -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILURE(S)"; fi
[ $FAILS -eq 0 ]
