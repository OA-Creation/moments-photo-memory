#!/usr/bin/env python3
"""The CloudKit schema the sync layer needs, generated from SyncSchema.swift.

Two files:

- macos/Config/CloudKitSchema.ckdb: the schema the code needs, generated
  from SyncSchema.swift (every library record type, the "mid" and "fmt"
  fields every record carries, "restsOn" where the own zone has it once
  SyncSchema.hasRestsOnField says so, and
  the device list's record type).
- macos/Config/CloudKitSchema.deployed.ckdb: what the container's
  Production environment holds now. It changes only when the owner has
  agreed to a deploy and it is done (--mark-deployed).

A Production schema only grows: a record type or field can be added, never
removed or retyped. So the needed schema must always contain the deployed
one. When SyncSchema.swift adds a type or field: regenerate, import it into
Development in the CloudKit Console (Import Schema; the development
environment also adds what a debug build writes), deploy it to Production
with the owner's go-ahead, run --mark-deployed, and only then ship a build
that writes it. The release check (--release, run by scripts/preflight.py)
fails while anything is still waiting to be deployed.

    python3 scripts/cloudkit_schema.py                 # check both files
    python3 scripts/cloudkit_schema.py --base origin/main  # also: the deployed file only grew
    python3 scripts/cloudkit_schema.py --write         # regenerate the needed schema
    python3 scripts/cloudkit_schema.py --pending       # list what Production lacks
    python3 scripts/cloudkit_schema.py --release       # fail unless Production has it all
    python3 scripts/cloudkit_schema.py --mark-deployed # after the owner's go-ahead and the deploy
"""
from __future__ import annotations

import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SWIFT = ROOT / "macos/MomentsCore/Sources/MomentsCore/Sync/SyncSchema.swift"
OWN_SCOPE = ROOT / "macos/MomentsCore/Sources/MomentsCore/Sync/OwnZoneScope.swift"
WORD_MARK = ROOT / "macos/MomentsCore/Sources/MomentsCore/Sync/WordMark.swift"
OWN_WIRE = ROOT / "macos/MomentsCore/Sources/MomentsCore/Sync/OwnZoneWire.swift"
CKDB = ROOT / "macos/Config/CloudKitSchema.ckdb"
DEPLOYED = ROOT / "macos/Config/CloudKitSchema.deployed.ckdb"

# References are stored as plain ID strings and Bools as integers (see
# CloudKitRecordCoding.swift).
KINDS = {"string": "STRING", "reference": "STRING", "int": "INT64", "double": "DOUBLE",
         "bool": "INT64", "date": "TIMESTAMP", "data": "BYTES", "asset": "ASSET"}
SYSTEM = ['"___createTime" TIMESTAMP', '"___createdBy" REFERENCE', '"___etag" STRING',
          '"___modTime" TIMESTAMP', '"___modifiedBy" REFERENCE', '"___recordID" REFERENCE QUERYABLE']
GRANTS = ['GRANT WRITE TO "_creator"', 'GRANT CREATE TO "_icloud"', 'GRANT READ TO "_world"']
FIELD = re.compile(r'SyncFieldSpec\("(\w+)", \.(\w+)')


class SchemaSourceChanged(Exception):
    """SyncSchema.swift no longer reads the way this script expects."""


def found(pattern: str, swift: str, what: str, flags: int = 0) -> str:
    match = re.search(pattern, swift, flags)
    if not match:
        raise SchemaSourceChanged(f"could not find {what} in {SWIFT.relative_to(ROOT)}; "
                                  "update scripts/cloudkit_schema.py to match it")
    return match.group(1)


def constant(swift: str, name: str) -> str:
    return found(rf'static let {name} = "(\w+)"', swift, f"SyncSchema.{name}")


def record_spaces(scope_swift: str) -> dict[str, set[str]]:
    """Reads `SyncRecordType.spaces` from OwnZoneScope.swift: {case: {'shared', 'own', ...}}."""
    block = found(r'public var spaces: Set<SyncSpace> \{\s*switch self \{(.*?)\n\s*\}\s*\}',
                  scope_swift, "SyncRecordType.spaces", re.S)
    spaces: dict[str, set[str]] = {}
    for cases_text, values_text in re.findall(r'case\s+(.*?):\s*return\s*\[(.*?)\]', block, re.S):
        case_names = re.findall(r'\.(\w+)', cases_text)
        space_names = set(re.findall(r'\.(\w+)', values_text))
        if not case_names or not space_names:
            raise SchemaSourceChanged(f"could not parse SyncRecordType.spaces case in {OWN_SCOPE.relative_to(ROOT)}")
        for case in case_names:
            spaces[case] = space_names
    if not spaces:
        raise SchemaSourceChanged(f"no cases found in SyncRecordType.spaces in {OWN_SCOPE.relative_to(ROOT)}")
    return spaces


def marked_types(mark_swift: str) -> set[str]:
    """The cases for which `WordMark.isMarked` in WordMark.swift is true."""
    block = found(r'static func isMarked\(_ type: SyncRecordType\) -> Bool \{\s*switch type \{(.*?): return true',
                  mark_swift, "WordMark.isMarked", re.S)
    return set(re.findall(r'\.(\w+)', block))


def own_prefix(wire_swift: str) -> str:
    return found(r'public static let ownPrefix = "(\w+)"', wire_swift, "SyncWireNames.ownPrefix")


def encrypted_kind(ck_type: str) -> str:
    return ck_type if ck_type == "ASSET" else f"ENCRYPTED {ck_type}"


def record_types(swift: str, scope_swift: str | None = None, wire_swift: str | None = None,
                 rests_on: bool | None = None) -> dict:
    if scope_swift is None:
        scope_swift = OWN_SCOPE.read_text()
    if wire_swift is None:
        wire_swift = OWN_WIRE.read_text()
    names = dict(re.findall(r'case (\w+) = "(\w+)"', swift))
    id_field = constant(swift, "idField")
    format_field = constant(swift, "formatField")
    rests_on_field = constant(swift, "restsOnField")
    if rests_on is None:
        rests_on = found(r"static let hasRestsOnField = (true|false)", swift, "SyncSchema.hasRestsOnField") == "true"
    marked = marked_types(WORD_MARK.read_text()) if rests_on else set()
    prefix = own_prefix(wire_swift)
    spaces = record_spaces(scope_swift)

    specs: list[tuple[str, list[tuple[str, str]]]] = []
    for case, body in re.findall(r'\.(\w+): SyncTypeSpec\(\s*fields: \[(.*?)\]', swift, re.S):
        if case not in names:
            raise SchemaSourceChanged(f"SyncSchema.specs lists unknown case .{case}")
        if case not in spaces:
            raise SchemaSourceChanged(f"OwnZoneScope.swift does not list spaces for .{case}")
        fields = [(name, KINDS[kind]) for name, kind in FIELD.findall(body)]
        specs.append((case, fields))
    if len(specs) != library_case_count(swift):
        raise SchemaSourceChanged(
            f"parsed {len(specs)} library record types but SyncRecordType has {library_case_count(swift)} cases"
        )

    types = {}
    for case, fields in specs:
        if "shared" in spaces[case] or "circle" in spaces[case]:
            types[names[case]] = fields + [(id_field, "STRING"), (format_field, "INT64")]
    # The device list: not a library record, so no ID or format stamp.
    device_body = found(r'static let deviceFields: \[SyncFieldSpec\] = \[(.*?)\]', swift,
                        "SyncSchema.deviceFields", re.S)
    types[constant(swift, "deviceRecordType")] = [(name, KINDS[kind]) for name, kind in FIELD.findall(device_body)]
    # Own-zone types (`Own*`): every non-asset field plus `mid` and `fmt` is ENCRYPTED.
    for case, fields in specs:
        if "own" in spaces[case] or "ownPreviews" in spaces[case]:
            encrypted_fields = [(name, encrypted_kind(kind)) for name, kind in fields]
            types[prefix + names[case]] = encrypted_fields + [
                (id_field, encrypted_kind("STRING")),
                (format_field, encrypted_kind("INT64")),
            ]
            # Whom a person's own words rest on, never in a shared zone.
            if "own" in spaces[case] and case in marked:
                types[prefix + names[case]].append((rests_on_field, encrypted_kind("STRING")))
    return types


def library_case_count(swift: str) -> int:
    return len(re.findall(r'^\s+case \w+ = "\w+"$', swift.split("public enum SyncSchema")[0], re.M))


def render(types: dict) -> str:
    def block(name: str, lines: list) -> list:
        return [f"RECORD TYPE {name} ("] + [f"    {line}," for line in lines[:-1]] + [f"    {lines[-1]}", ");", ""]

    out = ["DEFINE SCHEMA", ""]
    out += block("Users", SYSTEM + ['"roles" LIST<INT64>', 'GRANT WRITE TO "_creator"', 'GRANT READ TO "_world"'])
    for name, fields in types.items():
        out += block(name, SYSTEM + [f'"{field}" {kind}' for field, kind in fields] + GRANTS)
    return "\n".join(out)


def parse(text: str) -> dict:
    """{record type: {field: type}} of a .ckdb file. Index markers such as
    QUERYABLE and the grants are left out: only types and fields are
    fixed once deployed."""
    types = {}
    for name, body in re.findall(r'RECORD TYPE (\w+) \((.*?)\n\);', text, re.S):
        fields = {}
        for line in body.splitlines():
            found = re.match(r'\s*"(\w+)" ((?:ENCRYPTED )?[A-Z0-9]+(?:<[A-Z0-9]+>)?)', line)
            if found:
                fields[found.group(1)] = found.group(2)
        types[name] = fields
    return types


def lost(deployed: dict, needed: dict) -> list:
    """What the needed schema drops or retypes from the deployed one. A
    Production schema cannot lose either, so this must stay empty."""
    problems = []
    for name, fields in deployed.items():
        if name not in needed:
            problems.append(f"record type {name} is deployed but no longer in the schema")
            continue
        for field, kind in fields.items():
            if field not in needed[name]:
                problems.append(f"{name}.{field} is deployed but no longer in the schema")
            elif needed[name][field] != kind:
                problems.append(f"{name}.{field} is deployed as {kind} but the schema now says {needed[name][field]}")
    return problems


def pending(deployed: dict, needed: dict) -> list:
    """What the needed schema adds to the deployed one: waits for a deploy."""
    waiting = []
    for name, fields in needed.items():
        if name not in deployed:
            waiting.append(f"record type {name}")
            continue
        waiting += [f"{name}.{field} {kind}" for field, kind in fields.items() if field not in deployed[name]]
    return waiting


class UnknownRevision(Exception):
    """--base names a revision git does not have."""


def deployed_at(ref: str) -> str | None:
    """The deployed file as it was at a git revision; None where it did not
    exist yet. A revision git does not know raises, so a typo or a shallow
    checkout cannot turn the check off."""
    known = subprocess.run(["git", "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"],
                           cwd=ROOT, capture_output=True, text=True)
    if known.returncode != 0:
        raise UnknownRevision(f"--base {ref}: git does not know that revision (fetch it first)")
    path = DEPLOYED.relative_to(ROOT).as_posix()
    shown = subprocess.run(["git", "show", f"{ref}:{path}"], cwd=ROOT, capture_output=True, text=True)
    return shown.stdout if shown.returncode == 0 else None


def main(argv: list | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    swift = SWIFT.read_text()
    try:
        types = record_types(swift)
    except SchemaSourceChanged as problem:
        print(problem, file=sys.stderr)
        return 1
    text = render(types)
    if "--write" in argv:
        CKDB.write_text(text)
        print(f"wrote {CKDB.relative_to(ROOT)} ({len(types)} record types)")
        return 0
    if not CKDB.exists() or CKDB.read_text() != text:
        print(f"{CKDB.relative_to(ROOT)} does not match SyncSchema.swift. Run "
              "python3 scripts/cloudkit_schema.py --write, then import it into Development "
              "and deploy it to Production (owner's go-ahead) before shipping.", file=sys.stderr)
        return 1
    needed = parse(text)
    deployed = parse(DEPLOYED.read_text())
    if "--base" in argv:
        # What Production held at the base cannot have gone since: the
        # deployed file is only ever replaced by --mark-deployed, which
        # keeps it.
        at = argv.index("--base") + 1
        if at >= len(argv):
            print("--base needs a git revision, such as origin/main", file=sys.stderr)
            return 1
        ref = argv[at]
        try:
            before = deployed_at(ref)
        except UnknownRevision as problem:
            print(problem, file=sys.stderr)
            return 1
        if before is not None:
            shrunk = lost(parse(before), deployed)
            if shrunk:
                print(f"{DEPLOYED.relative_to(ROOT)} no longer lists what it did at {ref}; it only grows "
                      "(python3 scripts/cloudkit_schema.py --mark-deployed after a deploy):", file=sys.stderr)
                for problem in shrunk:
                    print(f"  - {problem}", file=sys.stderr)
                return 1
    problems = lost(deployed, needed)
    if problems:
        print("The Production schema only grows, but SyncSchema.swift no longer has what "
              f"{DEPLOYED.relative_to(ROOT)} says is deployed:", file=sys.stderr)
        for problem in problems:
            print(f"  - {problem}", file=sys.stderr)
        print("Put it back (a field can stop being written, never be removed or retyped).", file=sys.stderr)
        return 1
    waiting = pending(deployed, needed)
    if "--mark-deployed" in argv:
        DEPLOYED.write_text(text)
        print(f"wrote {DEPLOYED.relative_to(ROOT)}: Production now has {len(types)} record types")
        return 0
    if "--pending" in argv:
        print("\n".join(waiting) if waiting else "Production has everything the schema needs")
        return 0
    if "--release" in argv and waiting:
        print("Not deployed to Production yet: " + ", ".join(waiting) + ". A build that writes it "
              "fails to sync for real users. Ask the owner, deploy it (CloudKit Console › "
              "Deploy Schema Changes), then run python3 scripts/cloudkit_schema.py --mark-deployed.",
              file=sys.stderr)
        return 1
    print(f"CloudKit schema matches SyncSchema.swift ({len(types)} record types) and keeps "
          f"everything deployed; {len(waiting)} additions wait for a deploy")
    return 0


if __name__ == "__main__":
    sys.exit(main())
