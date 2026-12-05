#!/usr/bin/env python3
"""sensor_lane.py — the pre-merge SENSOR LANE (GH #360 item 1, Rick 2026-10-21).

"Green means green": ~30 % of the nightly's failures over 30 nights were
source-scan sensors — tests that read the repo's own Swift source and pin its
shape (`SourceTree.appSource(named:)`, a `#filePath` walk of the app tree, the
"sensor"/"ratchet" suites). They run in seconds, yet one stayed red eleven
nights in a row because nobody ran it before merging. This lane runs ALL of
them, and only them, so every agent and every merge can afford to.

What counts as a sensor (found from the test SOURCE every run, so a new sensor
joins the lane the day it is written — there is no list to forget to update):

  * a test whose body reads source text — it uses `SourceTree.` or walks the
    tree from `#filePath` towards `.swift` files — or calls a helper (a func,
    var or let declared in the test target) that does;
  * every test in a suite whose type name contains "Sensor" or "Ratchet"
    (both targets) when that suite's file reads source (an architecture
    sensor; a behaviour sensor that drives the model stays in the nightly);
  * minus tests that measure time/scale or snapshot real global state
    (NOT_A_LANE_TEST_RE) and the SLOW_EXCLUDED list.

Usage (Debug, from any checkout or worktree; paths are absolute):

  python3 scripts/sensor_lane.py list               # what the lane runs
  python3 scripts/sensor_lane.py run                # build + run; exit 1 on a red sensor
  python3 scripts/sensor_lane.py run --app-only     # skip the VideoScanCore half: PARTIAL, never GREEN
  scripts/run_sensors.sh                            # the same `run`, as a shell entry

`run` uses `xcodebuild test -only-testing:…` for the app target (Debug, its own
DerivedData under ~/Library/Caches/videoscan-sensor-dd/<checkout>, so a second
run is incremental) and `swift test --filter …` for VideoScanCore. It prints
every failing test name and exits non-zero; a run where the lane executed ZERO
tests is a failure too (an empty filter must never read as green).

Sealed (DECISIONS 2026-11-22, tests never open the real catalog): every test process this lane starts
runs through `scripts/sealed_home.py run --empty`, which allocates an empty home in the temp dir, points
the test process's HOME / CFFIXED_USER_HOME / TMPDIR / VIDEOSCAN_TEST_TMP at it and frees it afterwards
— the app half through xcodebuild's TEST_RUNNER_ variables (xcodebuild keeps the real home for its own
caches), the Core half with `swift build --build-tests` under the real home, then
`swift test --skip-build` as the sealed process. Source scans need no App Support data: nothing copied.

DerivedData under /Volumes is refused (GH #510: unattended, the app test host hung before connecting
3 runs of 4; on the internal disk it went GREEN first try). Use the default, or a path on the internal disk.

`run` also validates the gauntlet manifest against the source inventory
(`manifest_check`, GH #400): a stale scripts/gauntlet/manifest.json is RED here,
at the desk, instead of BLOCKING every stage of the M4 gauntlet.

A run that skips a half (`--app-only`, `--core-only`) is PARTIAL (GH #553): it prints
"sensor lane PARTIAL (N tests; …)", never the GREEN line, and run_sensors.sh records no
stamp for it — half the sensors did not run, so it is not the gate.

Every Swift file the branch changed is judged by the warning ratchet (GH #553): the files
changed against `git merge-base HEAD origin/main`, plus uncommitted and untracked ones, are
touched before the build so THIS build recompiles them (a file the touched-suite run compiled
a minute ago printed its warning there, not here), and afterwards each must appear in the
build log's compile evidence — "changed but not compiled: <file>" is RED. Still incremental:
only the branch's own files are forced. `--base <rev>` names another base than origin/main (for
a host where nobody fetches it: scripts/m4_run.sh passes the merge-base its sender computed); a
base git cannot find is RED, never "nothing changed".

Memory: one test file's text at a time; the discovered list is a few thousand
short strings; the two build logs are read whole (a few MB after a full build).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Set, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))      # scripts/ — also when loaded by importlib (tests)
import warning_ratchet                                         # noqa: E402
from warning_ratchet import check as ratchet_check            # noqa: E402

REPO = Path(__file__).resolve().parent.parent
APP_TESTS = REPO / "VideoScan" / "VideoScanTests"
CORE_PKG = REPO / "VideoScan" / "VideoScanCore"
CORE_TESTS = CORE_PKG / "Tests" / "VideoScanCoreTests"
PROJECT = REPO / "VideoScan" / "VideoScan.xcodeproj"

# NOT in the lane, though they live in a sensor suite or read source: tests
# that measure time or scale (100k records, budgets, baselines — they belong to
# the performance graph, GH #360 item 2, and are load-sensitive) and tests that
# snapshot REAL global state (App Support, UserDefaults: another app or agent
# writing there makes them fail for reasons that are not the code). They stay
# in the nightly. Matched against the test's suite names, its @Test display
# name, its function name and its body.
NOT_A_LANE_TEST_RE = re.compile(
    r"\bscale\b|SCALE|At100k|100k\b|100_000|[Bb]udget|\bperf|[Pp]erformance|[Bb]aseline|[Tt]iming"
    r"|[Ss]tress|ContinuousClock|\.measure\b|timeLimit|clock\.measure"
    r"|ISOLATION|[Pp]oison|appSupportSnapshot|UserDefaults\.standard")
# Individual exclusions by identifier (Target/Type/func()), each with its why.
SLOW_EXCLUDED: Dict[str, str] = {}

SUITE_NAME_RE = re.compile(r"(Sensor|Ratchet)", re.IGNORECASE)
# What reading the repo's own source looks like inside a test or helper.
SOURCE_TREE_RE = re.compile(r"\bSourceTree\s*\.")
FILEPATH_RE = re.compile(r"#filePath\b|#file\b")
SOURCEISH_RE = re.compile(r"\.swift\"|enumerator\s*\(|\"VideoScan\"|\"VideoScanCore|\"Sources\"|Sources/VideoScanCore|appendingPathComponent\(\"VideoScan")


# ---------------------------------------------------------------- lexing

_STRING_OPEN = re.compile(r'(#*)("""|")')
_WORD = re.compile(r"\b([A-Za-z_]\w{3,})\b")


def mask(text: str) -> str:
    """`text` with every comment and string-literal body blanked to spaces
    (newlines kept), so braces can be counted and declarations found without
    being fooled by a `{` in a string. Handles // and nested /* */, "…" with
    escapes and \\( interpolation, \"\"\" blocks, and raw strings #"…"# /
    #\"\"\"…\"\"\"#. Not a Swift lexer; good enough for test files."""
    out = list(text)
    n = len(text)
    i = 0
    # stack entries: ("str", hashes, multiline) or ("interp", depth)
    stack: List[tuple] = []

    def blank(a: int, b: int) -> None:
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        top = stack[-1] if stack else None
        c = text[i]
        if top is not None and top[0] == "str":
            _, hashes, multi = top
            close = ('"""' if multi else '"') + "#" * hashes
            if c == "\\" and text.startswith("#" * hashes + "(", i + 1):
                j = i + 1 + hashes + 1
                blank(i, j - 1)
                stack.append(("interp", 0))
                i = j
                continue
            if c == "\\" and hashes == 0 and i + 1 < n:
                blank(i, i + 2)
                i += 2
                continue
            if text.startswith(close, i):
                stack.pop()
                i += len(close)
                continue
            if c == "\n" and not multi:
                stack.pop()          # unterminated single-line string: recover
                i += 1
                continue
            blank(i, i + 1)
            i += 1
            continue
        # code (file level or inside an interpolation)
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
            continue
        if text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth += 1; j += 2
                elif text.startswith("*/", j):
                    depth -= 1; j += 2
                else:
                    j += 1
            blank(i, j)
            i = j
            continue
        m = _STRING_OPEN.match(text, i) if c in '"#' else None
        if m and (m.group(1) or c == '"'):
            hashes = len(m.group(1))
            multi = m.group(2) == '"""'
            i += len(m.group(0))
            stack.append(("str", hashes, multi))
            continue
        if top is not None and top[0] == "interp":
            if c == "(":
                stack[-1] = ("interp", top[1] + 1)
            elif c == ")":
                if top[1] == 0:
                    stack.pop()
                    blank(i, i + 1)
                    i += 1
                    continue
                stack[-1] = ("interp", top[1] - 1)
            blank(i, i + 1)      # interpolation code is inside a string: blank it
            i += 1
            continue
        i += 1
    return "".join(out)


def match_brace(masked: str, open_idx: int) -> int:
    """Index just past the `}` that closes the `{` at open_idx."""
    depth = 0
    for k in range(open_idx, len(masked)):
        ch = masked[k]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return k + 1
    return len(masked)


# ---------------------------------------------------------------- model

@dataclass
class Decl:
    kind: str            # "type" | "func" | "var"
    name: str
    start: int
    end: int
    body_start: int
    type_path: List[str] = field(default_factory=list)
    is_test: bool = False
    params: str = ""
    local: bool = False      # declared inside a function body
    attr_start: int = -1     # where its attribute run (@Test("…")) begins


TYPE_RE = re.compile(r"\b(struct|class|extension|enum|actor)\s+([A-Za-z_][\w.]*)")
FUNC_RE = re.compile(r"\bfunc\s+([A-Za-z_]\w*)\s*(<[^>{]*>)?\s*\(")
VAR_RE = re.compile(r"\b(?:var|let)\s+([A-Za-z_]\w*)\b")


def _params_label(masked: str, paren: int) -> Tuple[str, int]:
    """`(x: Int, _ y: String)` -> "x:_:" and the index after `)`."""
    depth, k = 0, paren
    while k < len(masked):
        if masked[k] == "(":
            depth += 1
        elif masked[k] == ")":
            depth -= 1
            if depth == 0:
                break
        k += 1
    inner = masked[paren + 1:k]
    labels = []
    depth = 0
    part = ""
    for ch in inner + ",":
        if ch in "([<":
            depth += 1
        elif ch in ")]>":
            depth -= 1
        if ch == "," and depth == 0:
            p = part.strip()
            if p:
                head = p.split(":", 1)[0].split()
                labels.append((head[0] if head else "_") + ":")
            part = ""
        else:
            part += ch
    return "".join(labels), k + 1


def parse(text: str, masked: Optional[str] = None) -> List[Decl]:
    """Types, funcs and vars/lets with their spans, each with its enclosing
    type path. Attributes are looked back from the declaration for @Test."""
    masked = mask(text) if masked is None else masked
    decls: List[Decl] = []
    # types first (spans), then everything nests by position
    for m in TYPE_RE.finditer(masked):
        brace = masked.find("{", m.end())
        semi = masked.find("\n", m.end())
        if brace < 0:
            continue
        # a type header can span lines (conformances / where clauses), but
        # never contains another declaration keyword before its brace.
        header = masked[m.end():brace]
        if re.search(r"\b(func|var|let|struct|class|enum|actor|extension)\b", header):
            continue
        if m.group(2) in ("func", "var", "let", "init", "subscript", "case"):
            continue                       # `class func` / `class var`
        name = m.group(2).split(".")[-1]
        decls.append(Decl("type", name, m.start(), match_brace(masked, brace), brace))
    for m in FUNC_RE.finditer(masked):
        labels, after = _params_label(masked, m.end() - 1)
        brace = masked.find("{", after)
        nl_ok = brace >= 0 and not re.search(r"\b(func|var|let|struct|class|enum)\b", masked[after:brace])
        if not nl_ok:
            continue
        end = match_brace(masked, brace)
        attrs = masked[max(0, m.start() - 600):m.start()]
        # the attribute run directly above: @Test(...) possibly multi-line
        last_decl_end = max(attrs.rfind("}"), attrs.rfind(";"))
        attr_text = attrs[last_decl_end + 1:] if last_decl_end >= 0 else attrs
        is_test = bool(re.search(r"@Test\b", attr_text))
        decls.append(Decl("func", m.group(1), m.start(), end, brace, is_test=is_test, params=labels,
                          attr_start=m.start() - len(attr_text)))
    for m in VAR_RE.finditer(masked):
        # a stored/computed var or let: span to the end of its initializer
        # line, or its brace block when it is a closure / computed property.
        line_end = masked.find("\n", m.end())
        line_end = len(masked) if line_end < 0 else line_end
        brace = masked.find("{", m.end(), line_end)
        end = match_brace(masked, brace) if brace >= 0 else line_end
        decls.append(Decl("var", m.group(1), m.start(), end, brace))
    types = [d for d in decls if d.kind == "type"]
    for d in decls:
        enclosing = sorted((t for t in types if t.body_start < d.start < t.end and t is not d),
                           key=lambda t: t.start)
        d.type_path = [t.name for t in enclosing]
    funcs = [d for d in decls if d.kind == "func"]
    for d in decls:
        if d.kind != "type":
            d.local = any(f.body_start < d.start < f.end for f in funcs if f is not d)
            if d.local:
                d.is_test = False      # a func nested in a test is not a test
    # XCTest: `func testX()` inside a class that inherits from XCTestCase
    for t in types:
        header = masked[t.start:t.body_start]
        if "XCTestCase" in header:
            for d in decls:
                if d.kind == "func" and t.body_start < d.start < t.end and d.name.startswith("test") \
                        and d.params == "" and d.type_path and d.type_path[-1] == t.name:
                    d.is_test = True
                    d.params = "xctest"
    return decls


def reads_source(snippet: str) -> bool:
    if SOURCE_TREE_RE.search(snippet):
        return True
    return bool(FILEPATH_RE.search(snippet) and SOURCEISH_RE.search(snippet))


@dataclass(frozen=True)
class Sensor:
    target: str          # VideoScanTests | VideoScanCoreTests
    type_path: Tuple[str, ...]
    func: str
    params: str
    file: str

    @property
    def xcode_id(self) -> str:
        if self.params == "xctest":
            return f"{self.target}/{'/'.join(self.type_path)}/{self.func}"
        return f"{self.target}/{'/'.join(self.type_path)}/{self.func}({self.params})"

    @property
    def core_filter(self) -> str:
        # swift test --filter matches "<Module>.<Type>/<func>" (XCTest) and
        # "<Module>.<Type>/<func>(<labels>)" (Swift Testing); a regex.
        base = f"{self.target}.{'.'.join(self.type_path)}/{self.func}"
        return re.escape(base) + (r"$" if self.params == "xctest" else re.escape("(" + self.params + ")"))


def swift_files(root: Path) -> Iterable[Path]:
    for p in sorted(root.rglob("*.swift")):
        if "Fixtures" in p.parts:
            continue
        yield p


def discover(root: Path, target: str) -> List[Sensor]:
    """Every sensor test under `root`. A helper (a func / var / let declared at
    file or type level — never a local inside a function) reads source when
    its own text does, or when it calls another such helper. A test may use a
    helper declared in its own file, in a type of the same name (an extension
    in another file), or in a shared `*Support*` / `*Helpers*` file — never a
    same-named helper of an unrelated file (`source`, `model` are everywhere)."""
    # (path, text, masked, decls): `text` for the source-reading markers (they
    # live in string literals: ".swift\"", "VideoScan"), `masked` for names.
    parsed: List[Tuple[Path, str, str, List[Decl]]] = []
    for path in swift_files(root):
        text = path.read_text(encoding="utf-8", errors="replace")
        masked = mask(text)
        parsed.append((path, text, masked, parse(text, masked)))

    def shared(path: Path) -> bool:
        return bool(re.search(r"(Support|Helpers?|SourceTree)\.swift$", path.name))

    def is_helper(d: Decl) -> bool:
        return d.kind in ("func", "var") and not d.is_test and not d.local and len(d.name) >= 3

    def homes(path: Path, d: Decl) -> List[Tuple[str, str]]:
        return [("file", str(path))] + ([("type", d.type_path[-1])] if d.type_path else []) \
            + ([("shared", "")] if shared(path) else [])

    def visible(path: Path, type_path: List[str]) -> List[Tuple[str, str]]:
        return [("file", str(path)), ("shared", "")] + [("type", t) for t in type_path]

    # helper scope ("file", path) | ("type", name) | ("shared", "") -> reader names
    readers: Dict[Tuple[str, str], Set[str]] = {}
    pending: List[Tuple[Path, Decl, str]] = []          # helpers not (yet) known to read
    for path, text, masked, decls in parsed:
        for d in decls:
            if not is_helper(d):
                continue
            if reads_source(text[d.start:d.end]):
                for k in homes(path, d):
                    readers.setdefault(k, set()).add(d.name)
            else:
                pending.append((path, d, masked[d.start:d.end]))
    # transitive closure: a helper that calls a visible reader reads.
    changed = True
    while changed:
        changed = False
        still: List[Tuple[Path, Decl, str]] = []
        for path, d, body in pending:
            names: Set[str] = set().union(*(readers.get(k, set()) for k in visible(path, d.type_path)))
            if _calls_any(body, names, exclude=d.name):
                for k in homes(path, d):
                    readers.setdefault(k, set()).add(d.name)
                changed = True
            else:
                still.append((path, d, body))
        pending = still

    sensors: List[Sensor] = []
    for path, text, masked, decls in parsed:
        # A *Sensor*/*Ratchet* suite is an ARCHITECTURE sensor only when its
        # file reads source; one that drives the model (log destinations, a
        # job's outcome lines) is a behaviour sensor and stays in the nightly
        # — it shares real state and cannot run beside the scans in parallel.
        file_reads_source = reads_source(text)
        for d in decls:
            if d.kind != "func" or not d.is_test or not d.type_path:
                continue
            whole = text[d.attr_start if d.attr_start >= 0 else d.start:d.end]
            if NOT_A_LANE_TEST_RE.search(whole) or any(NOT_A_LANE_TEST_RE.search(t) for t in d.type_path):
                continue
            in_named_suite = file_reads_source and any(SUITE_NAME_RE.search(t) for t in d.type_path)
            names = set().union(*(readers.get(k, set()) for k in visible(path, d.type_path)))
            if in_named_suite or reads_source(text[d.start:d.end]) \
                    or _calls_any(masked[d.start:d.end], names, exclude=d.name):
                s = Sensor(target, tuple(d.type_path), d.name, d.params, str(path.relative_to(REPO)))
                if s.xcode_id not in SLOW_EXCLUDED:
                    sensors.append(s)
    # one per id (a func declared in two extensions of one type is one test)
    uniq: Dict[str, Sensor] = {}
    for s in sensors:
        uniq.setdefault(s.xcode_id, s)
    return sorted(uniq.values(), key=lambda s: s.xcode_id)


def _calls_any(body: str, names: Set[str], exclude: str) -> bool:
    if not names:
        return False
    for m in _WORD.finditer(body):        # body is already masked
        n = m.group(1)
        if n != exclude and n in names:
            return True
    return False


# ---------------------------------------------------------------- running

FAIL_LINE_RE = re.compile(r"✘ Test (.+?) (?:failed after|recorded an issue)")
XC_FAIL_RE = re.compile(r"^Test Case '-\[(\S+) (\S+)\]' failed", re.M)
FAILING_BLOCK_RE = re.compile(r"^Failing tests:\n((?:[ \t]+.+\n)+)", re.M)
PASS_RE = re.compile(r"(✔ Test .* passed after |━ Test .* passed after |^Test Case .* passed)", re.M)
FAILCOUNT_RE = re.compile(r"(✘ Test .* failed after |^Test Case .* failed)", re.M)
# "(?:Test )?": parallel test hosts write to one log and now and then a line is torn
# after "Test " (2026-11-09: "case 'HallieShellCLITests/…' passed on …" alone on its
# line). The test ran; the anchored pattern missed it, so the same tree counted 716
# on one run and 717 on the next — and a torn FAILED line would not have been named.
PAR_FAIL_RE = re.compile(r"^(?:Test )?case '(.+?)' failed on ", re.M)


PAR_PASS_RE = re.compile(r"^(?:Test )?case '.+?' passed on ", re.M)


# GH #454 (2026-11-07): a parallel result line torn MID-NAME ("eShellCLITests/
# eileens…()' passed on …", its front glued to another host's line) matched no
# pattern: 690 sensors ran and passed, the lane counted 689. Such a fragment is
# recovered only where that is safe: its name is the tail of exactly ONE
# expected sensor that has no verdict line of its own. Anything else is not
# guessed, and every expected sensor must end with a verdict (passed, failed,
# skipped, or named in "Failing tests:"): one without is RED by name. A
# parameterized sensor prints one line per argument, so the check is per
# sensor, never "lines == sensors".
# "recorded an expected failure" is a test inside withKnownIssue: a verdict, not
# counted as passed (it never was), but never "no verdict" either.
TORN_VERDICT_RE = re.compile(r"^(?!(?:Test )?case ')(.*?)' (passed|failed|skipped|recorded an expected failure) "
                             r"on '[^']*\(\d+\)'", re.M)
PAR_VERDICT_RE = re.compile(r"^(?:Test )?case '(.+?)' (?:passed|failed|skipped|recorded an expected failure) on ", re.M)


def _sensor_key(name: str) -> str:
    """'VideoScanTests/Suite/f(_:)' or 'Suite/f()' or 'Suite.f()' -> 'Suite/f': how a verdict names its sensor."""
    name = re.sub(r"\(.*$", "", name.strip())
    name = name[len("VideoScanTests/"):] if name.startswith("VideoScanTests/") else name
    return name.replace(".", "/") if "/" not in name else name


# GH #526 (2026-11-26/27): xcodebuild sometimes tears the run's LAST result line mid-name
# ("Test case 'HallieShellCLITests/playItAfterADe" and then "** TEST SUCCEEDED **"; 4 runs of 4
# on one tree, and under load) — no "passed on" survives, so no fragment can be recovered and the
# lane went RED with "no verdict line" though the result bundle said 0 failures. A sensor with no
# console verdict is now looked up in the run's result bundle (-resultBundlePath, in the lane's
# log dir): Passed counts as passed, Failed is RED by name, Skipped / Expected Failure are verdicts
# (not counted as passed, as on the console). Absent from the bundle, "unknown", or a bundle that
# cannot be read: still RED, by name. The console verdict, where there is one, always wins — the
# bundle only fills a gap, it never overrules a line that said failed.
XCRESULTTOOL: Tuple[str, ...] = ("xcrun", "xcresulttool")
APP_BUNDLE_NAME = "sensor-lane-app.xcresult"
_BUNDLE_VERDICTS = ("Passed", "Failed", "Skipped", "Expected Failure")


def xcresult_outcomes(bundle: Optional[Path], tool: Sequence[str] = ()) -> Optional[Dict[str, str]]:
    """{sensor key ('Suite/f'): result} from `xcresulttool get test-results tests` on `bundle`, or None
    when there is no bundle or it cannot be read. A test that appears more than once, or has Arguments /
    Repetition children, is "Failed" if ANY of its nodes failed, else its node's own result; a
    non-verdict ("unknown", empty) is dropped, so that sensor stays without a verdict.
    Memory: the tool's JSON for one lane run (~900 test nodes, a few hundred KB) and this dict."""
    if bundle is None or not Path(bundle).is_dir():
        return None
    try:
        p = subprocess.run(list(tool or XCRESULTTOOL) + ["get", "test-results", "tests", "--path", str(bundle), "--compact"],
                           capture_output=True, text=True, timeout=300, stdin=subprocess.DEVNULL)
        if p.returncode != 0:
            return None
        tree = json.loads(p.stdout)
    except (OSError, ValueError, TypeError, subprocess.TimeoutExpired):
        return None
    if not isinstance(tree, dict):
        return None
    out: Dict[str, str] = {}
    todo = list(tree.get("testNodes") or [])
    while todo:
        n = todo.pop()
        if not isinstance(n, dict):
            continue
        if n.get("nodeType") == "Test Case":
            ident = str(n.get("nodeIdentifier") or "")
            if not ident:
                continue
            results = [str(n.get("result") or "")]
            sub = list(n.get("children") or [])
            while sub:                                # Arguments, Repetition, … : any failure is a failure
                c = sub.pop()
                if isinstance(c, dict):
                    if c.get("result"):
                        results.append(str(c.get("result")))
                    sub.extend(c.get("children") or [])
            key = _sensor_key(ident)
            if "Failed" in results or out.get(key) == "Failed":
                out[key] = "Failed"
            elif results[0] in _BUNDLE_VERDICTS and key not in out:
                out[key] = results[0]
            continue
        todo.extend(n.get("children") or [])
    return out


NO_VERDICT = "no verdict line in the log"


def _verdicts(log: str, expected: Sequence[str],
              bundle: Optional[Dict[str, str]] = None) -> Tuple[int, List[str], List[str]]:
    """(torn passes recovered, torn failures recovered (sensor names), sensors with no verdict) — see TORN_VERDICT_RE.
    `bundle` (xcresult_outcomes): where a sensor still has no console verdict, its result there (GH #526)."""
    want = {_sensor_key(e): e[len("VideoScanTests/"):] if e.startswith("VideoScanTests/") else e for e in expected}
    seen = {_sensor_key(n) for n in PAR_VERDICT_RE.findall(log)}
    seen |= {_sensor_key(e) for m in FAILING_BLOCK_RE.finditer(log) for e in m.group(1).splitlines() if e.strip()}
    passes, fails = 0, []
    for m in TORN_VERDICT_RE.finditer(log):
        tail = re.search(r"[\w/]+(?:\([^()]*\))?$", m.group(1))
        base = _sensor_key(tail.group(0)) if tail else ""
        fits = [k for k in want if k not in seen and base and (k == base or k.endswith(base))]
        if len(fits) != 1:
            continue                                  # no sensor, or more than one: never guessed
        seen.add(fits[0])
        if m.group(2) == "passed":
            passes += 1
        elif m.group(2) == "failed":
            fails.append(want[fits[0]])
    missing: List[str] = []
    for k in sorted(want, key=lambda k: want[k]):
        if k in seen:
            continue
        result = (bundle or {}).get(k)
        if result == "Passed":
            passes += 1
        elif result == "Failed":
            fails.append(f"{want[k]}: failed (from the result bundle; {NO_VERDICT})")
        elif result in ("Skipped", "Expected Failure"):
            pass                                      # a verdict, not a pass — as on the console
        elif bundle is not None:
            missing.append(f"{want[k]}: {NO_VERDICT}, nor in the result bundle")
        else:
            missing.append(f"{want[k]}: {NO_VERDICT}")
    return passes, fails, missing


def count(log: str, expected: Optional[Sequence[str]] = None,
          bundle: Optional[Dict[str, str]] = None) -> Tuple[int, int, List[str]]:
    """(passed, failed, failing names) from an xcodebuild / swift test log.
    `expected` (the app half's sensor ids): recover a torn verdict line where
    exactly one sensor fits, and count a sensor with no verdict as failed,
    named "<id>: no verdict line in the log" (GH #454) — unless `bundle`
    (xcresult_outcomes of the same run) has its verdict (GH #526).
    With parallel testing xcodebuild reports EVERY test (XCTest and Swift
    Testing) as "Test case '<Suite>/<f>()' passed|failed on '<Mac> (pid)'";
    without it, Swift Testing prints "✔/✘ Test …" and XCTest "Test Case '-[…]'".
    The parallel lines win when present, so nothing is counted twice. Every
    name in xcodebuild's "Failing tests:" block is a failure too (a host that
    died prints no line of its own)."""
    names: Set[str] = set()
    par_pass = len(PAR_PASS_RE.findall(log))
    par_fail = PAR_FAIL_RE.findall(log)
    if par_pass or par_fail:
        names.update(par_fail)
        # A "✘ Test x() failed after" line counts here too: recognising a torn parallel
        # PASS line must never hide a failure printed in the other form (Codex #276 F8).
        # The same failure printed both ways ("Suite/x()" and "x()") is one failure.
        for line in log.splitlines():
            m = re.search(r"✘ Test (.+?) failed after", line)
            if m and not re.search(r"Test run with \d+ test", line) \
                    and not any(n == m.group(1) or n.endswith("/" + m.group(1)) for n in par_fail):
                names.add(m.group(1))
        for m in XC_FAIL_RE.finditer(log):                    # the XCTest form, likewise (#277)
            suite = m.group(1).rsplit(".", 1)[-1]
            if f"{suite}/{m.group(2)}()" not in par_fail:      # not the same failure twice (#279)
                names.add(f"{m.group(1)}.{m.group(2)}")
        passed, failed = par_pass, len(names)
    else:
        passed = len(PASS_RE.findall(log)) - len(re.findall(r"Test run with \d+ tests?.* passed after", log))
        failed_lines = [l for l in log.splitlines() if FAILCOUNT_RE.search(l) and " recorded an issue " not in l
                        and not re.search(r"Test run with \d+ test", l)]
        failed = len(failed_lines)
        for l in failed_lines:
            m = re.search(r"✘ Test (.+?) failed after", l)
            if m:
                names.add(m.group(1))
        for m in XC_FAIL_RE.finditer(log):
            names.add(f"{m.group(1)}.{m.group(2)}")
    for m in FAILING_BLOCK_RE.finditer(log):
        for entry in m.group(1).splitlines():
            if entry.strip():
                names.add(entry.strip())
    if expected:
        torn_passes, torn_fails, missing = _verdicts(log, expected, bundle)
        passed += torn_passes
        names.update(torn_fails)
        names.update(missing)
        failed += len(torn_fails) + len(missing)
    return max(passed, 0), failed, sorted(names)


def checkout_key() -> str:
    return hashlib.sha1(str(REPO).encode()).hexdigest()[:10]


SEALED_HOME = Path(__file__).resolve().parent / "sealed_home.py"


def sealed(cmd: List[str], plain: bool = False) -> List[str]:
    """`cmd` run in a fresh, empty sealed home that is freed when it ends (scripts/sealed_home.py run)."""
    return [sys.executable, str(SEALED_HOME), "run", "--empty"] + (["--plain"] if plain else []) + ["--"] + cmd


def run_app(sensors: List[Sensor], log_dir: Path, dd: Path) -> Tuple[int, int, List[str], int, float]:
    args = ["xcodebuild", "test", "-project", str(PROJECT), "-scheme", "VideoScan",
            "-configuration", "Debug", "-destination", "platform=macOS,arch=arm64",
            "-derivedDataPath", str(dd), "-skip-testing:VideoScanUITests",
            # The test plan says parallelizable=false for the whole suite (shared
            # state in behaviour tests). Source scans only READ files: run them
            # in parallel, which is what keeps the lane inside its budget.
            "-parallel-testing-enabled", "YES",
            "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_ENTITLEMENTS=",
            "ONLY_ACTIVE_ARCH=YES"]
    # GH #526: the run's result bundle, read only for a sensor whose console verdict line was torn.
    # One bundle per log dir (a few MB for ~900 source scans), replaced every run — xcodebuild refuses
    # an existing path, and a stale bundle must never vouch for this run — and freed when the half is clean.
    bundle = log_dir / APP_BUNDLE_NAME
    _remove_bundle(bundle)
    args += ["-resultBundlePath", str(bundle)]
    args += [f"-only-testing:{s.xcode_id}" for s in sensors]
    return _run([sealed(args)], log_dir / "sensor-lane-app.log", [s.xcode_id for s in sensors], bundle)


def _remove_bundle(bundle: Path) -> None:
    """Free this lane's own regenerable result bundle (a link is unlinked, never followed)."""
    if bundle.is_symlink() or bundle.is_file():
        bundle.unlink()
    elif bundle.is_dir():
        shutil.rmtree(bundle)


def run_core(sensors: List[Sensor], log_dir: Path) -> Tuple[int, int, List[str], int, float]:
    # Two steps: the build under the real home (SwiftPM's caches, GRDB's checkout), then the tests alone
    # in the sealed home — `swift test --skip-build` compiles nothing, so its home is only the tests'.
    # -v (GH #553): without it `swift build` names no file it compiles ("[3 / 7] VideoScanCore"), and the
    # lane could not prove a changed Core file was recompiled. With it: one "Compile X.swift" line per file.
    pattern = "|".join(s.core_filter for s in sensors)
    build = ["swift", "build", "--build-tests", "-v", "--package-path", str(CORE_PKG)]
    test = ["swift", "test", "--skip-build", "--package-path", str(CORE_PKG), "--filter", pattern]
    return _run([build, sealed(test, plain=True)], log_dir / "sensor-lane-core.log")


def _run(cmds: List[List[str]], log_path: Path, expected: Optional[Sequence[str]] = None,
         bundle: Optional[Path] = None) -> Tuple[int, int, List[str], int, float]:
    """Each command in turn into one log, stopping at the first that fails.
    `expected`: the sensor ids every one of which must end with a verdict (count).
    `bundle`: the run's result bundle, consulted only when a sensor has no console verdict (GH #526)."""
    t0 = time.monotonic()
    rc = 0
    with open(log_path, "w") as fh:
        for args in cmds:
            fh.flush()
            rc = subprocess.run(args, stdout=fh, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
            if rc != 0:
                break
    elapsed = time.monotonic() - t0
    log = log_path.read_text(errors="replace")
    passed, failed, names = count(log, expected)
    if expected and bundle is not None and any(n.endswith(NO_VERDICT) for n in names):
        outcomes = xcresult_outcomes(bundle)
        if outcomes is None:
            print(f"  (result bundle {bundle} missing or unreadable: a sensor with no console verdict stays RED)",
                  flush=True)
        else:
            passed, failed, names = count(log, expected, outcomes)
    if bundle is not None and failed == 0 and rc == 0:
        _remove_bundle(bundle)
    return passed, failed, names, rc, elapsed


def external_volume(dd: Path) -> bool:
    """GH #510: DerivedData on a volume under /Volumes (the internal data volume's /Volumes alias resolves to /)."""
    return dd.resolve().parts[1:2] == ("Volumes",)


# ---------------------------------------------------------------- the branch's own files are judged (GH #553)
#
# 2026-12-04: two `weak var … was never mutated` warnings in PreviewStreamStartTests.swift reached
# main (39f5cd671) under a GREEN lane and a push stamp. Reproduced the same night: add the warning,
# build the touched suite into the lane's DerivedData (what a worker does before the lane), run the
# lane — the lane's own build compiles nothing, its log holds no warning, the ratchet has nothing to
# judge: GREEN. `touch` the file, run again: RED. The ratchet is per file by design and stays so;
# what was missing is that the lane's build must be the one that compiles the files under review.

BASE_REF = "origin/main"
CORE_REL = "VideoScan/VideoScanCore/"
# The four synchronized groups of VideoScan.xcodeproj; the VideoScan scheme's test action builds all four.
APP_TARGET_DIRS = ("VideoScan/VideoScan/", "VideoScan/VideoScanTests/", "VideoScan/VideoScanUITests/",
                   "VideoScan/VideoScanBackground/")


def _git(repo: Path, *args: str) -> Tuple[int, str, str]:
    try:
        p = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True,
                           stdin=subprocess.DEVNULL, timeout=120)
        return p.returncode, p.stdout, p.stderr
    except (OSError, subprocess.TimeoutExpired) as exc:
        return -1, "", str(exc)


def changed_swift_files(repo: Path = REPO, base: str = BASE_REF) -> Tuple[List[str], str, Optional[str]]:
    """(repo-relative .swift files this branch changed, the merge-base, error).

    Changed = differs between `git merge-base HEAD <base>` and the WORKING TREE (so committed, staged
    and unstaged edits alike; a rename counts under its new name), plus untracked files git does not
    ignore (a new test file is compiled the moment it exists: the targets are synchronized folders).
    Deleted files are left out — there is nothing to compile. On `main` itself, ahead of origin/main,
    that is exactly the merged-but-unpushed work.
    A base that cannot be found is an ERROR, never an empty list: "could not ask" must not read as
    "nothing changed". Memory: the list of changed paths."""
    rc, out, err = _git(repo, "merge-base", "HEAD", base)
    mb = out.strip()
    if rc != 0 or not mb:
        detail = " ".join(err.split())[-200:] or f"rc={rc}"
        return [], "", (f"cannot tell which Swift files this branch changed: `git merge-base HEAD {base}` failed "
                        f"({detail}) — fetch {base} (git fetch origin main) and run the lane again")
    names: Set[str] = set()
    for args in (("diff", "--name-only", "-z", "--diff-filter=d", mb, "--"),
                 ("ls-files", "-z", "--others", "--exclude-standard")):
        rc, out, err = _git(repo, *args)
        if rc != 0:
            detail = " ".join(err.split())[-200:] or f"rc={rc}"
            return [], mb, f"cannot tell which Swift files this branch changed: `git {' '.join(args)}` failed ({detail})"
        names.update(n for n in out.split("\0") if n)
    return sorted(n for n in names if n.endswith(".swift") and (Path(repo) / n).is_file()), mb, None


def lane_halves(rel: str) -> Set[str]:
    """Which halves of the lane compile this repo-relative Swift file: "app" (xcodebuild, scheme
    VideoScan: the app, its tests, UI tests, the background helper, and VideoScanCore's library as a
    package) and/or "core" (swift build --build-tests: every target of the VideoScanCore package).
    Empty = no lane build compiles it (scripts/, tools/, TestDriver/, the package manifest, test
    Fixtures the package excludes), so the ratchet cannot judge it and says so in its count.
    An unknown place under VideoScan/ is ASSUMED built (app; under the package: core): if it is not,
    the lane goes RED with "changed but not compiled" and a person looks — never silently unjudged."""
    if rel.startswith(CORE_REL):
        tail = rel[len(CORE_REL):]
        if tail == "Package.swift" or (tail.startswith("Tests/") and "Fixtures" in Path(tail).parts):
            return set()
        if tail.startswith("Sources/VideoScanCore/"):
            return {"app", "core"}
        return {"core"}
    if rel.startswith("VideoScan/"):
        return {"app"}
    return set()


def force_recompile(repo: Path, rels: Iterable[str]) -> List[str]:
    """Touch each file (mtime = now; content, and so the tree hash the stamp records, unchanged);
    returns the files that could NOT be touched — the lane is RED on any ("could not force a
    recompile of"), because an untouched file is not recompiled and the Core half's evidence is
    only a file NAME, which another file could supply.
    Why a touch: both builds decide per file by modification time — measured 2026-12-04 on Xcode 27 /
    Swift 6.4.2, a touched file is recompiled alone by xcodebuild (1 SwiftCompile line) and by
    `swift build` — so the lane stays incremental. Deleting build products instead would reach into
    DerivedData's layout. (C++: `touch foo.cpp && make` — the same trick, for the same reason.)"""
    failed: List[str] = []
    for rel in rels:
        try:
            os.utime(Path(repo) / rel, None)
        except OSError:
            failed.append(rel)
    return failed


def core_files_by_name(repo: Path = REPO) -> Dict[str, List[str]]:
    """{bare name: the repo-relative Swift files of that name the Core half compiles} — the package's
    Sources/ and Tests/ (never .build). `swift build -v` says only "Compile main.swift", and the
    package has four: when one of them changed, the lane touches ALL of that name and asks for as
    many Compile lines, so a line can never vouch for the wrong file.
    Memory: ~700 short paths."""
    out: Dict[str, List[str]] = {}
    pkg = Path(repo) / CORE_REL
    for top in ("Sources", "Tests"):
        for path in sorted((pkg / top).rglob("*.swift")):
            rel = path.relative_to(repo).as_posix()
            if "core" in lane_halves(rel):
                out.setdefault(path.name, []).append(rel)
    return out


def not_compiled(expected: Dict[str, Set[str]], app_log: Optional[Path], core_log: Optional[Path],
                 same_named: Optional[Dict[str, List[str]]] = None) -> List[Tuple[str, str]]:
    """One (file, why) per (changed file, half) whose build log does not show the file compiled.
    `expected`: file -> the halves that ran and build it. App half: the file's full path on an
    xcodebuild SwiftCompile line. Core half: `swift build -v` prints bare names ("Compile X.swift",
    one line per file also in a cold build; only its "Compiling a.swift, b.swift" progress lines are
    batched and they are not read). A name needs as many Compile lines as there are files of that
    name — changed ones, and (`same_named`, core_files_by_name) every other one in the package,
    which main() touched too: fewer lines and nobody can tell which file they were for.
    A missing log proves nothing: every file expected in that half is listed."""
    app_rels: Set[str] = set()
    core_names: Dict[str, int] = {}
    if app_log is not None:
        app_rels, _ = warning_ratchet.compiled_files([app_log])
    if core_log is not None:
        core_names = warning_ratchet.swiftpm_compile_counts([core_log])
    out: List[Tuple[str, str]] = []
    core_changed: Dict[str, List[str]] = {}
    for rel in sorted(expected):
        if "app" in expected[rel] and rel not in app_rels:
            out.append((rel, "app half: no SwiftCompile line names it"))
        if "core" in expected[rel]:
            core_changed.setdefault(Path(rel).name, []).append(rel)
    for name, rels in sorted(core_changed.items()):
        need = len(set(rels) | set((same_named or {}).get(name, [])))
        got = core_names.get(name, 0)
        if got >= need:
            continue
        if got == 0:
            out += [(rel, f"core half: no `Compile {name}` line for it") for rel in rels]
        else:
            # One line each for the first `got` when ONLY changed files carry the name; with an
            # unchanged namesake in the package there is no telling whose line it is.
            unsure = rels if need > len(rels) else rels[got:]
            out += [(rel, f"core half: cannot tell which {name} was compiled — {got} `Compile {name}` line(s) "
                          f"for {need} file(s) of that name") for rel in unsure]
    return sorted(out)


# ---------------------------------------------------------------- gauntlet manifest (GH #400)

MANIFEST_REL = "scripts/gauntlet/manifest.json"
MANIFEST_HOW = (f"refresh {MANIFEST_REL}: bring each named file's `tests`/`suites` lists (a new file: its stage; "
                "a stage: its floor and selectors) in line with "
                "`swift scripts/gauntlet/inventory.swift --discover .`, until "
                f"`swift scripts/gauntlet/inventory.swift --validate . {MANIFEST_REL}` prints \"errors\" : [ ] "
                "(docs/guides/testing.md, Inventory) — then run the lane again")


def manifest_check(root: Path = REPO) -> Tuple[List[str], float]:
    """(errors, seconds) from the gauntlet's own validator on the tree at `root`:
    `swift scripts/gauntlet/inventory.swift --validate <root> <root>/scripts/gauntlet/manifest.json`.
    The same check the gauntlet preflight runs, so a manifest that is stale here
    is one that would BLOCK every stage on the M4 (GH #400: a test added to an
    existing file passed pre-commit and this lane four times). A run that
    produced no readable verdict (no manifest, bad JSON, swift missing, timeout)
    is ONE error — "could not check" never reads as "nothing wrong".
    Source scan only: no build, ~6 s. Memory: the validator's JSON verdict."""
    script = REPO / "scripts" / "gauntlet" / "inventory.swift"
    t0 = time.monotonic()
    try:
        proc = subprocess.run(["swift", str(script), "--validate", str(root), str(Path(root) / MANIFEST_REL)],
                              capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300)
        rc, out, err = proc.returncode, proc.stdout, proc.stderr
    except (OSError, subprocess.TimeoutExpired) as exc:
        rc, out, err = -1, "", str(exc)
    elapsed = time.monotonic() - t0
    try:
        errors = json.loads(out)["errors"]
        if not isinstance(errors, list):
            raise ValueError("errors is not a list")
        errors = [str(e) for e in errors]
    except (ValueError, KeyError, TypeError):
        errors = None
    if errors is None or (rc != 0 and not errors):
        detail = " ".join((err or out).split())[-300:] or "no output"
        return [f"{MANIFEST_REL} could not be validated (rc={rc}): {detail}"], elapsed
    return errors, elapsed


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    ls = sub.add_parser("list", help="print the sensors the lane runs")
    ls.add_argument("--ids", action="store_true", help="one identifier per line, nothing else")
    # allow_abbrev=False (GH #553): argparse took `--app` for `--app-only`; a flag that narrows the run
    # has one spelling, the one run_sensors.sh also refuses to stamp.
    rn = sub.add_parser("run", help="build (Debug) and run the lane", allow_abbrev=False)
    only = rn.add_mutually_exclusive_group()          # both together ran neither half
    only.add_argument("--app-only", action="store_true",
                      help="skip the VideoScanCore half — the result is PARTIAL: never GREEN, never stamped")
    only.add_argument("--core-only", action="store_true",
                      help="skip the app half — the result is PARTIAL: never GREEN, never stamped")
    rn.add_argument("--base", default=BASE_REF, metavar="REV",
                    help="the changed files are those that differ from `git merge-base HEAD REV` (default: "
                         f"{BASE_REF}). For a host whose {BASE_REF} nobody fetches (scripts/m4_run.sh passes the "
                         "merge-base the sending checkout computed). A REV git cannot find is RED.")
    rn.add_argument("--derived-data", default=None,
                    help="DerivedData for the app half (default: ~/Library/Caches/videoscan-sensor-dd/<checkout>)")
    rn.add_argument("--log-dir", default=None, help="where the two logs go (default: a temp dir, printed)")
    a = ap.parse_args(argv)

    app = discover(APP_TESTS, "VideoScanTests")
    core = discover(CORE_TESTS, "VideoScanCoreTests")
    if a.cmd == "list":
        for s in app + core:
            print(s.xcode_id if a.ids else f"{s.xcode_id}    ({s.file})")
        if not a.ids:
            print(f"# {len(app)} app sensors, {len(core)} core sensors", file=sys.stderr)
        return 0

    if not app and not a.core_only:
        print("SENSOR LANE FAILED: discovered ZERO app sensors — the discovery broke, not a green run", file=sys.stderr)
        return 1
    if not core and not a.app_only:
        # GH #553: with no core sensors the Core half was skipped without a word and the app half
        # alone printed GREEN — the --app-only hole with no flag.
        print("SENSOR LANE FAILED: discovered ZERO core sensors — the discovery broke, not a green run", file=sys.stderr)
        return 1
    log_dir = Path(a.log_dir).expanduser() if a.log_dir else Path(os.environ.get("TMPDIR", "/tmp")) / f"sensor-lane-{checkout_key()}"
    log_dir.mkdir(parents=True, exist_ok=True)
    dd = Path(a.derived_data).expanduser() if a.derived_data else \
        Path.home() / "Library" / "Caches" / "videoscan-sensor-dd" / checkout_key()
    if not a.core_only and external_volume(dd):
        print(f"SENSOR LANE REFUSED: --derived-data {dd} is on an external volume — unattended, the app test host "
              "hangs there before connecting (GH #510). Use the default (~/Library/Caches/videoscan-sensor-dd) or "
              "another path on the internal disk, and delete it when you are done.", file=sys.stderr)
        return 2
    print(f"sensor lane: {len(app)} app + {len(core)} core sensors (Debug) — logs in {log_dir}", flush=True)

    red: List[str] = []
    ran_total = 0
    # Gauntlet manifest (GH #400) — first, because it needs no build and says so
    # in seconds; always, whichever half was asked for, because the GREEN stamp
    # run_sensors.sh records is for the whole tree and the pre-push hook trusts it.
    manifest_errors, el = manifest_check(REPO)
    print(f"  gauntlet manifest (inventory --validate): {len(manifest_errors)} error(s), {el:.0f}s", flush=True)
    red += [f"gauntlet manifest: {e}" for e in manifest_errors]
    # Quiet-machine mark (2026-11-20): the Core lane runs every unmarked test in
    # parallel, so a test that judges a wall-time budget or its process's
    # resident size without `.tags(.quietMachine)` / QuietMachineXCTestCase is
    # RED here (scripts/core_lane.py check_tags; source scan, < 2 s, no build).
    import core_lane                                          # late: core_lane imports this module's lexer
    quiet_errors = core_lane.check_tags(CORE_TESTS)
    print(f"  quiet-machine mark (core_lane.py check): {len(quiet_errors)} unmarked test(s)", flush=True)
    red += [f"quiet-machine mark: {e}" for e in quiet_errors]
    # GH #553: the branch's own Swift files are recompiled by THIS build, so the ratchet judges them.
    halves_run = {"app", "core"} - ({"app"} if a.core_only else set()) - ({"core"} if a.app_only else set())
    changed, merge_base, change_error = changed_swift_files(REPO, a.base)
    if change_error:
        red.append(f"changed files: {change_error}")
    expected = {rel: lane_halves(rel) & halves_run for rel in changed}
    expected = {rel: halves for rel, halves in expected.items() if halves}
    # A changed Core file's namesakes are touched with it (core_files_by_name: the evidence is a bare name).
    same_named: Dict[str, List[str]] = {}
    if any("core" in halves for halves in expected.values()):
        by_name = core_files_by_name(REPO)
        same_named = {Path(rel).name: by_name.get(Path(rel).name, []) for rel, halves in expected.items() if "core" in halves}
    untouched = force_recompile(REPO, sorted(set(expected) | {r for rels in same_named.values() for r in rels}))
    red += [f"could not force a recompile of: {rel} (touch failed — it would not be recompiled, so not judged)"
            for rel in untouched]
    print(f"  changed Swift files (vs merge-base {merge_base[:9] or '?'} with {a.base}, + uncommitted): "
          + ("UNKNOWN" if change_error else
             f"{len(changed)}, {len(expected)} in a target this run builds"
             + (" — touched, so this build recompiles them" if expected else "")), flush=True)
    produced: List[Path] = []          # this run's logs, for the warning ratchet
    if not a.core_only:
        p, f, names, rc, el = run_app(app, log_dir, dd)
        produced.append(log_dir / "sensor-lane-app.log")
        ran_total += p + f
        print(f"  app  (xcodebuild -only-testing): {p} passed, {f} failed, rc={rc}, {el:.0f}s", flush=True)
        if f or rc != 0 or p == 0:
            red += [f"VideoScanTests: {n}" for n in names] or [f"VideoScanTests: rc={rc}, {p} passed — see {log_dir}/sensor-lane-app.log"]
    if not a.app_only:
        p, f, names, rc, el = run_core(core, log_dir)
        produced.append(log_dir / "sensor-lane-core.log")
        ran_total += p + f
        print(f"  core (swift test --filter):      {p} passed, {f} failed, rc={rc}, {el:.0f}s", flush=True)
        if f or rc != 0 or p == 0:
            red += [f"VideoScanCoreTests: {n}" for n in names] or [f"VideoScanCoreTests: rc={rc}, {p} passed — see {log_dir}/sensor-lane-core.log"]
    # Warning ratchet (Swift 6 stage 0, docs/archive/design/swift6_migration_2026_10_25.md):
    # no (file, category) may carry more compiler warnings than
    # scripts/warnings_baseline.tsv records. Per file, so this lane's incremental
    # build is enough; only a clean build rewrites the baseline
    # (`warning_ratchet.py update --clean`). A missing baseline is one red line.
    ratchet_red, n_warn, n_files = ratchet_check(produced)
    # GH #553: every changed file a half of this run builds must be IN that half's log as compiled —
    # a lane that cannot see a changed file must not be green. (The old label called the second
    # number "compiled file(s)"; it is, and always was, the number of files WITH warnings.)
    unseen = not_compiled(expected,
                          log_dir / "sensor-lane-app.log" if "app" in halves_run else None,
                          log_dir / "sensor-lane-core.log" if "core" in halves_run else None, same_named)
    not_judged = {rel for rel, _ in unseen} | (set(untouched) & set(expected))
    judged = len(expected) - len(not_judged)
    print(f"  warning ratchet:                 {n_warn} warning(s) in {n_files} file(s); "
          + ("changed files UNKNOWN, RED" if change_error else
             f"{judged} changed file(s) judged, {'RED' if ratchet_red or not_judged else 'green'} against the baseline"),
          flush=True)
    red += [f"warning ratchet: {r}" for r in ratchet_red]
    red += [f"changed but not compiled: {rel} ({why})" for rel, why in unseen]
    if red:
        print("\nSENSOR LANE RED — fix these before merging / reporting done:", file=sys.stderr)
        for r in red:
            print(f"  ✘ {r}", file=sys.stderr)
        if manifest_errors:
            print(f"  gauntlet manifest → {MANIFEST_HOW}", file=sys.stderr)
        return 1
    if a.app_only or a.core_only:
        # GH #553: this line used to be the GREEN one, and run_sensors.sh stamped the whole tree on it
        # though half the sensors never ran; the pre-push hook then accepted that tree.
        flag, skipped = ("--app-only", "Core") if a.app_only else ("--core-only", "app")
        print(f"sensor lane PARTIAL ({ran_total} tests; {flag}: the {skipped} half did not run) — "
              "not the pre-merge gate, no stamp: run it without the flag")
        return 0
    print(f"sensor lane GREEN ({ran_total} tests)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
