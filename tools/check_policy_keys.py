#!/usr/bin/env python3
"""Compare the policy keys of the app in the files that list them.

The table in docs/app-configuration.md, the macOS profile, the registry file
and the ADMX template name the same keys, except where a key is for one system
only (below). Prints each difference; exit code 1 when there is one.

Usage: check_policy_keys.py [repository]
"""
import plistlib
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

DOC = "docs/app-configuration.md"
PROFILE = "profiles/macos/edamame-managed-settings.mobileconfig"
REG = "profiles/windows/edamame-managed-settings.reg"
ADMX = "profiles/windows/admx/EDAMAME.admx"

# Windows only: the signed-in user's principal name.
NOT_IN_PROFILE = {"HubEmailSource"}
# Named in a comment of the registry file, which sets HubEmailSource instead.
COMMENT_IN_REG = {"HubEmail"}


def doc_keys(text):
    section = re.search(r"^## Keys\n(.*?)^##", text, re.M | re.S)
    return re.findall(r"^\| `(\w+)` \|", section.group(1), re.M) if section else []


def profile_keys(data):
    return [k for payload in plistlib.loads(data)["PayloadContent"] for k in payload if not k.startswith("Payload")]


def reg_keys(text):
    comments = " ".join(line for line in text.splitlines() if line.startswith(";"))
    named = [k for k in COMMENT_IN_REG if re.search(rf"\b{k}\b", comments)]
    return re.findall(r'^"(\w+)"=', text, re.M) + named


def admx_keys(text):
    return [e.get("valueName") for e in ET.fromstring(text).iter() if e.get("valueName")]


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    doc = set(doc_keys((root / DOC).read_text(encoding="utf-8")))
    found = {
        PROFILE: (set(profile_keys((root / PROFILE).read_bytes())), doc - NOT_IN_PROFILE),
        REG: (set(reg_keys((root / REG).read_text(encoding="utf-8"))), doc),
        ADMX: (set(admx_keys((root / ADMX).read_bytes())), doc),
    }
    problems = [] if doc else [f"{DOC}: no key found in the table of section Keys"]
    for name, (keys, expected) in found.items():
        problems += [f"{name}: {k} is missing (it is in {DOC})" for k in sorted(expected - keys)]
        problems += [f"{name}: {k} is not expected here (see {DOC})" for k in sorted(keys - expected)]
    for problem in problems:
        print(problem)
    if not problems:
        print(f"{len(doc)} policy keys, consistent in the four files")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
