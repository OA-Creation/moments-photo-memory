#!/usr/bin/env python3
"""Fails when Swift source compares two Dates with `>=` or `<=`.

Some macOS 27.2 seed builds ship without Foundation's `Date.>=` and `Date.<=`.
An app built with the 27.2 SDK calls them directly and jumps to address 0 on
such a seed (see scripts/check_date_symbols.sh). That binary check only sees
the problem when CI builds with the 27.2 SDK or later; older SDKs have no
concrete `Date.>=`, so the same source compiles to Comparable's generic one
and the binary looks clean. This check reads the type-checked AST instead,
which names the operator and its operand types on every SDK.

Usage:
  check_date_operators.py --self-test                  # the dump format is understood
  check_date_operators.py --scan-sources [path ...]    # scan Swift sources statically
  swiftc -dump-ast ... | check_date_operators.py       # check one module's dump

App code compares Dates with `<` only, or with Date.isOnOrAfter /
Date.isOnOrBefore (macos/Sources/Moments/Design/DateOrder.swift).
"""

import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_design import code_only  # noqa: E402

DEFAULT_SOURCE_ROOTS = (ROOT / "macos" / "Sources", ROOT / "macos" / "MomentsCore" / "Sources")

# A reference to an operator named >= or <=, e.g.
#   decl="Swift.(file).Comparable extension.>="
#   decl="Foundation.(file).Date.<=@/path/Date.swift:12:3"
#   decl="Swift.(file).Comparable extension.>= [with (substitution_map ... Self -> Date)]"
OPERATOR = re.compile(r'decl="[^"]*?\.(>=|<=)(?:[@ ][^"]*)?"')
# ...whose operands are Dates, read from the reference's (substituted) type
# or its substitution map.
DATE_OPERANDS = re.compile(
    r'\((?:Foundation\.)?Date, (?:Foundation\.)?Date\) -> (?:Swift\.)?Bool'
    r'|Self -> (?:Foundation\.)?Date\b'
)
LOCATION = re.compile(r'location=(\S+?:\d+:\d+)')

DATE_MEMBERS = frozenset(
    "updatedAt createdAt modifiedAt deletedAt editedAt takenAt capturedAt sharedAt syncedAt "
    "startedAt endedAt recordedAt publishedAt fetchedAt organizedAt sealedAt openedAt unlockedAt "
    "revealedAt writtenAt occurredAt captureDate creationDate modificationDate startDate endDate "
    "effectiveDate occurredDate referenceDate targetDate targetDay date".split()
)
DATE_DECL = re.compile(
    r'\b(?:let|var)\s+(\w+)\s*:\s*(?:Foundation\.)?Date\??(?![\w.])'
    r'|\b(?:let|var)\s+(\w+)\s*=\s*(?:Foundation\.)?Date(?:\s*\(|\.now\b|\.distantPast\b|\.distantFuture\b)'
    rf'|\b(?:let|var)\s+(\w+)\s*=\s*[\w.?]+\.(?:{"|".join(sorted(DATE_MEMBERS))})\b(?!\s*\.)'
    r'|[(,]\s*(?:_\s+|\w+\s+)?(\w+)\s*:\s*(?:Foundation\.)?Date\??(?![\w.])'
)
NON_DATE_DECL = re.compile(r'\b(?:let|var)\s+(\w+)\s*:\s*(?!Foundation\.Date\b|Date\b)([A-Z]\w*)')
DATE_EXPR = re.compile(r'^(?:Foundation\.)?Date(?:\s*\([^)]*\)|\.(?:now|distantPast|distantFuture))$|^\.(?:distantPast|distantFuture)$')
NUMERIC_OR_NON_DATE = re.compile(r'^-?\d[\d_]*(?:\.\d[\d_]*)?$|^-?\.(?:zero|infinity|nan)$|\.timeIntervalSince|(?<!\.)[+\-*/](?!=)')
SOURCE_OP = re.compile(r'(?<![<>!=])(>=|<=)(?!=)')
SORTED_OP = re.compile(r'\.sorted\s*\(\s*by\s*:\s*(>=|<=)\s*\)')
SPLIT_BOUNDARY = re.compile(r'(?:&&|\|\||\?\?|[,;{}?:]|(?<![<>!=])=(?!=)|\b(?:return|guard|if|else|while|where|in|let|var)\b)')


def _trim_operand(text: str, *, from_end: bool) -> str:
    chunk = SPLIT_BOUNDARY.split(text)[-1 if from_end else 0].strip()
    open_ch, close_ch = (")", "(") if from_end else ("(", ")")
    depth = 0
    for idx in (range(len(chunk) - 1, -1, -1) if from_end else range(len(chunk))):
        if chunk[idx] == open_ch:
            depth += 1
        elif chunk[idx] == close_ch:
            if depth == 0:
                chunk = (chunk[idx + 1:] if from_end else chunk[:idx]).strip()
                break
            depth -= 1
    return chunk.strip("! ")


def _is_date_operand(expr: str, date_vars: set[str], non_date_names: set[str]) -> bool:
    if not expr or NUMERIC_OR_NON_DATE.search(expr):
        return False
    if DATE_EXPR.match(expr) or expr in date_vars:
        return True
    member = re.search(r'\.(\w+)$', expr)
    return bool(member and member.group(1) in DATE_MEMBERS and member.group(1) not in non_date_names)


def scan_swift_source(path: str, source: str) -> list[tuple[str, str]]:
    """Find `Date >= Date` / `Date <= Date` in Swift source without swiftc."""
    code = code_only(source)
    non_date_names = {m.group(1) for m in NON_DATE_DECL.finditer(code)}
    date_vars = {next(g for g in m.groups() if g) for m in DATE_DECL.finditer(code)} - non_date_names
    code_lines, raw_lines, found = code.splitlines(), source.splitlines(), []
    for index, line in enumerate(code_lines):
        if index < len(raw_lines) and "date-op-allow:" in raw_lines[index]:
            continue
        for match in SORTED_OP.finditer(line):
            found.append((f"{path}:{index + 1}", match.group(1)))
        for match in SOURCE_OP.finditer(line):
            lhs = _trim_operand(line[:match.start()], from_end=True) or (_trim_operand(code_lines[index - 1], from_end=True) if index else "")
            rhs = _trim_operand(line[match.end():], from_end=False) or (_trim_operand(code_lines[index + 1], from_end=False) if index + 1 < len(code_lines) else "")
            if NUMERIC_OR_NON_DATE.search(lhs) or NUMERIC_OR_NON_DATE.search(rhs):
                continue
            if _is_date_operand(lhs, date_vars, non_date_names) or _is_date_operand(rhs, date_vars, non_date_names):
                found.append((f"{path}:{index + 1}", match.group(1)))
    return found


def scan_sources(paths: list[Path]) -> tuple[list[tuple[str, str]], int]:
    found, count = [], 0
    for target in paths:
        for file in ([target] if target.is_file() else sorted(target.rglob("*.swift"))):
            count += 1
            rel = str(file.relative_to(ROOT)) if file.is_relative_to(ROOT) else str(file)
            found.extend(scan_swift_source(rel, file.read_text(encoding="utf-8")))
    return found, count


def findings(dump):
    found = []
    lines = dump.splitlines()
    for index, line in enumerate(lines):
        if "declref_expr" not in line:
            continue
        operator = OPERATOR.search(line)
        if not operator:
            continue
        # Newer compilers print the substitution map on the lines after it.
        context = [line]
        for following in lines[index + 1:index + 6]:
            if "substitution" not in following or "_expr" in following:
                break
            context.append(following)
        context = "\n".join(context)
        if not DATE_OPERANDS.search(context):
            continue
        location = LOCATION.search(line)
        found.append((location.group(1) if location else "?", operator.group(1)))
    return found


def self_test():
    """Proves this toolchain's dump format is understood: flags a known
    `Date >= Date`, and leaves `<`, generic code and Int `>=` alone."""
    source = (
        "import Foundation\n"
        "let a = Date()\n"
        "let b = Date()\n"
        "let bad = a >= b\n"
        "let alsoBad = a <= b\n"
        "let fine = a < b\n"
        "let fineInt = 3 >= 2\n"
        "let fineSorted = [a, b].sorted()\n"
        "let fineRange = (a...b).contains(a)\n"
    )
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "DateOperatorsSelfTest.swift"
        path.write_text(source)
        result = subprocess.run(
            ["swiftc", "-dump-ast", str(path)],
            capture_output=True, text=True,
        )
    if result.returncode != 0:
        print(result.stderr, file=sys.stderr)
        print("date operator check: swiftc -dump-ast failed in the self-test", file=sys.stderr)
        return 1
    lines = sorted({int(loc.rsplit(":", 2)[1]) for loc, _ in findings(result.stdout + result.stderr)})
    if lines != [4, 5]:
        print(f"date operator check: self-test flagged lines {lines}, expected [4, 5]", file=sys.stderr)
        print("date operator check: the -dump-ast format changed; update the patterns", file=sys.stderr)
        for line in (result.stdout + result.stderr).splitlines():
            if ">=" in line or "<=" in line:
                print("  " + line.strip()[:400], file=sys.stderr)
        return 1
    print("date operator check: self-test OK")
    return 0


def main(argv):
    if argv[1:] == ["--self-test"]:
        return self_test()
    if argv[1:2] == ["--scan-sources"]:
        roots = [Path(p) for p in argv[2:]] if argv[2:] else list(DEFAULT_SOURCE_ROOTS)
        found, count = scan_sources(roots)
        if found:
            print("date operator source check: FAILED", file=sys.stderr)
            for location, operator in found:
                print(f"  {location}: Date {operator} Date", file=sys.stderr)
            print("date operator source check: compare with `<`, or use Date.isOnOrAfter / isOnOrBefore.", file=sys.stderr)
            return 1
        print(f"date operator source check: OK ({count} files)")
        return 0
    if len(argv) > 2:
        print(__doc__, file=sys.stderr)
        return 2
    dump = Path(argv[1]).read_text() if len(argv) == 2 else sys.stdin.read()
    if "source_file" not in dump:
        print("date operator check: input is not a swiftc -dump-ast dump", file=sys.stderr)
        return 2
    found = findings(dump)
    if found:
        print("date operator check: FAILED", file=sys.stderr)
        for location, operator in found:
            print(f"  {location}: Date {operator} Date", file=sys.stderr)
        print("date operator check: compare with `<`, or use Date.isOnOrAfter / isOnOrBefore.", file=sys.stderr)
        return 1
    print(f"date operator check: OK ({dump.count('(source_file')} files)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
