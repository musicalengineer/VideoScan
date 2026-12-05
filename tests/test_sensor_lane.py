"""scripts/sensor_lane.py — the pre-merge sensor lane (GH #360 item 1).

Pins the DISCOVERY (what the lane runs is found from the test source, so it
must find the real sensors — including the one that stayed red 11 nights — and
leave ordinary behaviour tests out), the identifier shapes xcodebuild and
swift test need, and the verdict (a red sensor or an empty run is never green).
No build here: `run` itself is exercised by scripts/run_sensors.sh."""
from __future__ import annotations

import importlib.util
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("sensor_lane", ROOT / "scripts" / "sensor_lane.py")
sl = importlib.util.module_from_spec(spec)
sys.modules["sensor_lane"] = sl
spec.loader.exec_module(sl)

# GH #553: a lane run asks git which Swift files the branch changed and TOUCHES them. A unit test
# that calls sl.main() must do neither to this checkout, so every test gets "nothing changed";
# the tests of the real functions use the originals kept here.
REAL_CHANGED = getattr(sl, "changed_swift_files", None)
REAL_FORCE = getattr(sl, "force_recompile", None)


@pytest.fixture(autouse=True)
def _a_unit_test_never_touches_this_checkouts_sources(monkeypatch):
    monkeypatch.setattr(sl, "changed_swift_files", lambda *a, **k: ([], "0" * 40, None), raising=False)
    monkeypatch.setattr(sl, "force_recompile", lambda *a, **k: [], raising=False)


APP = sl.discover(sl.APP_TESTS, "VideoScanTests")
CORE = sl.discover(sl.CORE_TESTS, "VideoScanCoreTests")
APP_IDS = {s.xcode_id for s in APP}
CORE_IDS = {s.xcode_id for s in CORE}


def test_the_sensor_that_stayed_red_eleven_nights_is_in_the_lane():
    # FixityStampVolumeIdentityTests walks the tree from #filePath (no SourceTree).
    assert any(i.endswith("/noStoredStampIsComparedByDeviceNumberOutsideTheOneComparison()") for i in APP_IDS)


def test_known_source_scan_sensors_are_found_both_ways():
    # SourceTree-based, in a *Sensor* suite, and the helper's own suite.
    assert any(i.startswith("VideoScanTests/CatalogJSONReadSensorTests/") for i in APP_IDS)
    assert any(i.startswith("VideoScanTests/AtomicFilePublishSensorTests/") for i in APP_IDS)
    assert any(i.startswith("VideoScanTests/SourceTreeTests/") for i in APP_IDS)
    assert any(i.startswith("VideoScanCoreTests/CatalogStoreSensorTests/") for i in CORE_IDS)


def test_the_lane_is_a_slice_not_the_suite():
    # ~12k app tests exist; the lane is the source-scan slice. If discovery
    # ever swallows everything (a helper-name collision did, in development),
    # the lane stops being "seconds" — this catches it.
    total_tests = sum(len(re.findall(r"@Test\b", p.read_text(errors="replace")))
                      for p in sl.swift_files(sl.APP_TESTS))
    assert 200 < len(APP) < total_tests // 5, (len(APP), total_tests)
    assert 0 < len(CORE) < 200


def test_identifiers_have_the_shapes_the_tools_expect():
    for s in APP + CORE:
        assert re.match(r"^VideoScan(Core)?Tests/[A-Za-z_]\w*(/[A-Za-z_]\w*)*/[A-Za-z_]\w*(\([A-Za-z_:]*\))?$", s.xcode_id), s.xcode_id
    swift_testing = next(s for s in APP if s.params != "xctest")
    assert swift_testing.xcode_id.endswith("()") or swift_testing.xcode_id.endswith(":)")
    for s in CORE:
        assert re.compile(s.core_filter).search(f"{s.target}.{'.'.join(s.type_path)}/{s.func}"
                                                + ("" if s.params == "xctest" else f"({s.params})"))


def test_helper_resolution_is_scoped_to_its_file_or_type():
    src = '''
    struct ReadsSourceTests {
        static func source() throws -> String { try SourceTree.appSource(named: "A.swift") }
        @Test func usesTheHelper() throws { #expect(try Self.source().contains("x")) }
        @Test func doesNot() { #expect(1 == 1) }
    }
    '''
    decls = sl.parse(src)
    tests = {d.name for d in decls if d.kind == "func" and d.is_test}
    assert tests == {"usesTheHelper", "doesNot"}
    helper = next(d for d in decls if d.name == "source")
    assert sl.reads_source(src[helper.start:helper.end])
    assert not helper.local


def test_braces_in_strings_and_comments_do_not_break_spans():
    src = '''
    struct T {
        // a stray { in a comment
        @Test func a() { let s = "}{"; let r = #"}"#; _ = (s, r) }
        @Test func b() { /* } */ }
    }
    '''
    names = [(d.name, d.type_path) for d in sl.parse(src) if d.kind == "func"]
    assert names == [("a", ["T"]), ("b", ["T"])]


def test_parameterised_and_xctest_identifiers():
    src = '''
    struct P { @Test(arguments: [1, 2]) func each(_ n: Int) {} }
    final class X: XCTestCase { func testThing() {} func helper() {} }
    '''
    by = {d.name: d for d in sl.parse(src) if d.kind == "func"}
    assert by["each"].is_test and by["each"].params == "_:"
    assert by["testThing"].is_test and by["testThing"].params == "xctest"
    assert not by["helper"].is_test


def test_counting_the_log_names_every_failure():
    log = "\n".join([
        "✔ Test good() passed after 0.001 seconds.",
        "✘ Test noStoredStampIsComparedByDeviceNumberOutsideTheOneComparison() recorded an issue at F.swift:1:1: Expectation failed",
        "✘ Test noStoredStampIsComparedByDeviceNumberOutsideTheOneComparison() failed after 0.010 seconds with 1 issue.",
        "Test Case '-[VideoScanCoreTests.CatalogStoreSensorTests testOnlyTheStoreOpensTheDB]' failed (0.002 seconds).",
        "✘ Test run with 3 tests in 2 suites failed after 0.5 seconds with 2 issues.",
    ])
    passed, failed, names = sl.count(log)
    assert passed == 1 and failed == 2
    assert "noStoredStampIsComparedByDeviceNumberOutsideTheOneComparison()" in names
    assert "VideoScanCoreTests.CatalogStoreSensorTests.testOnlyTheStoreOpensTheDB" in names


def test_a_line_torn_by_parallel_hosts_is_still_counted_and_a_torn_failure_is_named():
    """RED 2026-11-09: the same tree counted 716 passed on one run and 717 on the next.
    One "Test case … passed on" line had lost its "Test " to another host's output."""
    log = "\n".join([
        "Test case 'A/one()' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
        "Test ",
        "case 'HallieShellCLITests/eileensChildren()' passed on 'My Mac - VideoScan (1)' (0.150 seconds)",
        "case 'B/two()' failed on 'My Mac - VideoScan (2)' (0.010 seconds)",
        "Test case 'C/three(_:)' passed on 'My Mac - VideoScan (2)' (0.002 seconds)",
        "a line that only mentions case 'D/four()' passed on something is not at the start",
    ])
    passed, failed, names = sl.count(log)
    assert (passed, failed, names) == (3, 1, ["B/two()"])


def test_a_torn_pass_line_never_hides_a_failure_printed_the_other_way():
    """Codex #276 F8 (RED first): once a torn parallel PASS line was recognised, a
    "✘ Test broken() failed after" line in the same log was no longer counted."""
    log = "\n".join([
        "✘ Test broken() failed after 0.01 seconds.",
        "Test ",
        "case 'Good/ok()' passed on 'My Mac (1)' (0.001 seconds)",
    ])
    assert sl.count(log) == (1, 1, ["broken()"])
    # The same failure printed both ways is one failure, named once by its fuller name.
    both = "\n".join([
        "✘ Test alsoBroken() failed after 0.01 seconds with 1 issue.",
        "Test case 'Suite/alsoBroken()' failed on 'My Mac (1)' (0.010 seconds)",
        "Test case 'Good/ok()' passed on 'My Mac (1)' (0.001 seconds)",
        "✘ Test run with 2 tests in 2 suites failed after 0.5 seconds with 1 issue.",
    ])
    assert sl.count(both) == (1, 1, ["Suite/alsoBroken()"])
    # The XCTest form beside a torn parallel pass (Codex #277).
    xc = "\n".join([
        "Test Case '-[VideoScanTests.Suite testBroken]' failed (0.01 seconds).",
        "case 'Good/ok()' passed on 'My Mac (1)' (0.001 seconds)",
    ])
    assert sl.count(xc) == (1, 1, ["VideoScanTests.Suite.testBroken"])
    # One XCTest failure printed in both forms is one failure (Codex #279).
    twice = "\n".join([
        "Test Case '-[VideoScanTests.Suite testBroken]' failed (0.01 seconds).",
        "Test case 'Suite/testBroken()' failed on 'My Mac (1)' (0.010 seconds)",
        "Test case 'Good/ok()' passed on 'My Mac (1)' (0.001 seconds)",
    ])
    assert sl.count(twice) == (1, 1, ["Suite/testBroken()"])


# ---- GH #454: a result line torn mid-name; every sensor owes a verdict ------

EXPECTED = ["VideoScanTests/A/one()", "VideoScanTests/HallieShellCLITests/eileensChildrenAndTimsParents()",
            "VideoScanTests/P/each(_:)"]


def test_a_line_torn_mid_name_is_recovered_when_exactly_one_sensor_fits():
    """RED 2026-11-07: 690 app sensors ran and passed, the lane counted 689 —
    'eShellCLITests/…passed on' had lost the front of its line to another host."""
    log = "\n".join([
        "Test case 'A/one()' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
        "Test case 'P/each(_:)' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
        "Test case 'P/each(_:)' passed on 'My Mac - VideoScan (1)' (0.002 seconds)",
        "some other host's output Test case 'Halli",
        "eShellCLITests/eileensChildrenAndTimsParents()' passed on 'My Mac - VideoScan (2)' (0.345 seconds)",
    ])
    assert sl.count(log, EXPECTED) == (4, 0, [])


def test_a_sensor_with_no_verdict_line_is_red_and_named():
    log = "\n".join([
        "Test case 'A/one()' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
        "Test case 'P/each(_:)' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
    ])
    passed, failed, names = sl.count(log, EXPECTED)
    assert (passed, failed) == (2, 1)
    assert names == ["HallieShellCLITests/eileensChildrenAndTimsParents(): no verdict line in the log"]
    # a known issue's verdict (withKnownIssue) is a verdict, and is not counted as passed
    known = log + ("\nTest case 'HallieShellCLITests/eileensChildrenAndTimsParents()' recorded an expected failure "
                   "on 'My Mac - VideoScan (1)' (0.1 seconds)")
    assert sl.count(known, EXPECTED) == (2, 0, [])


def test_a_torn_fragment_that_fits_two_sensors_or_one_already_judged_is_not_guessed():
    two = ["VideoScanTests/X/aRows()", "VideoScanTests/Y/aRows()"]
    log = "Rows()' passed on 'My Mac - VideoScan (1)' (0.1 seconds)\n"
    passed, failed, names = sl.count(log, two)
    assert (passed, failed) == (0, 2) and all(n.endswith("no verdict line in the log") for n in names)
    judged = "\n".join([
        "Test case 'A/one()' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
        "one()' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
    ])
    assert sl.count(judged, ["VideoScanTests/A/one()"]) == (1, 0, [])
    # without the sensor list (the core half), nothing changes
    assert sl.count(judged) == (1, 0, [])


# ---- GH #526: the LAST result line torn mid-name; the result bundle has the verdict ----

# What xcodebuild printed 4 runs of 4 on one tree: the last sensor's line cut mid-name, then success.
TORN_LAST = "\n".join([
    "Test case 'A/one()' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
    "Test case 'P/each(_:)' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
    "Test case 'HallieShellCLITests/eileensChil",
    "** TEST SUCCEEDED **",
])
HALLIE = "HallieShellCLITests/eileensChildrenAndTimsParents()"
BUNDLE = "sensor-lane-app.xcresult"


def _bundle_json(results: dict, args: dict = None) -> dict:
    """xcresulttool's `get test-results tests` shape: plan > bundle > suite > Test Case (> Arguments)."""
    suites: dict = {}
    for ident, res in results.items():
        suite, name = ident.rsplit("/", 1)
        node = {"nodeType": "Test Case", "name": name, "nodeIdentifier": ident, "result": res}
        if args and ident in args:
            node["children"] = [{"nodeType": "Arguments", "name": f"arg {i}", "result": r} for i, r in enumerate(args[ident])]
        suites.setdefault(suite, []).append(node)
    return {"testNodes": [{"nodeType": "Test Plan", "name": "VideoScan", "children": [
        {"nodeType": "Unit test bundle", "name": "VideoScanTests", "children": [
            {"nodeType": "Test Suite", "name": s, "children": c} for s, c in suites.items()]}]}]}


def _lane_run(monkeypatch, tmp_path, log: str, tree, expected=EXPECTED, bundle_exists=True, tool_rc=0):
    """sl._run on a fake xcodebuild that prints `log`, with a fake xcresulttool printing `tree` (JSON)."""
    (tmp_path / "log.txt").write_text(log + "\n")
    (tmp_path / "tree.json").write_text(json.dumps(tree))
    fake = tmp_path / "fake_xcresulttool.py"
    fake.write_text("import sys\nsys.stdout.write(open(%r).read())\nsys.exit(%d)\n" % (str(tmp_path / "tree.json"), tool_rc))
    monkeypatch.setattr(sl, "XCRESULTTOOL", (sys.executable, str(fake)), raising=False)
    bundle = tmp_path / BUNDLE
    if bundle_exists:
        bundle.mkdir()
    cmd = [sys.executable, "-c", "import sys; sys.stdout.write(open(%r).read())" % str(tmp_path / "log.txt")]
    p, f, names, rc, _ = sl._run([cmd], tmp_path / "sensor-lane-app.log", expected, bundle)
    return p, f, names, rc


def test_a_torn_last_line_is_green_when_the_result_bundle_says_passed(monkeypatch, tmp_path):
    """RED first (GH #526): 0 failures in the bundle, yet RED with 'no verdict line in the log'."""
    tree = _bundle_json({"A/one()": "Passed", "P/each(_:)": "Passed", HALLIE: "Passed"})
    assert _lane_run(monkeypatch, tmp_path, TORN_LAST, tree) == (3, 0, [], 0)
    assert not (tmp_path / BUNDLE).exists(), "a clean half frees its bundle"


def test_a_torn_last_line_stays_red_when_the_result_bundle_says_failed(monkeypatch, tmp_path):
    tree = _bundle_json({"A/one()": "Passed", "P/each(_:)": "Passed", HALLIE: "Failed"})
    p, f, names, rc = _lane_run(monkeypatch, tmp_path, TORN_LAST, tree)
    assert (p, f) == (2, 1)
    assert names == [f"{HALLIE}: failed (from the result bundle; no verdict line in the log)"]
    assert (tmp_path / BUNDLE).exists(), "a red half keeps its bundle to look at"
    # a parameterized sensor with ONE failed argument is failed, whatever its node says
    tree = _bundle_json({"A/one()": "Passed", "P/each(_:)": "Passed", HALLIE: "Passed"},
                        args={HALLIE: ["Passed", "Failed"]})
    (tmp_path / BUNDLE).rmdir()
    p, f, names, rc = _lane_run(monkeypatch, tmp_path, TORN_LAST, tree)
    assert (p, f) == (2, 1) and names[0].startswith(HALLIE + ": failed")


def test_a_torn_last_line_stays_red_when_the_sensor_is_not_in_the_result_bundle(monkeypatch, tmp_path):
    tree = _bundle_json({"A/one()": "Passed", "P/each(_:)": "Passed"})
    p, f, names, rc = _lane_run(monkeypatch, tmp_path, TORN_LAST, tree)
    assert (p, f) == (2, 1)
    assert names == [f"{HALLIE}: no verdict line in the log, nor in the result bundle"]
    # "unknown" (it never ran) is not a verdict either
    (tmp_path / BUNDLE).rmdir()
    tree = _bundle_json({"A/one()": "Passed", "P/each(_:)": "Passed", HALLIE: "unknown"})
    assert _lane_run(monkeypatch, tmp_path, TORN_LAST, tree)[:3] == (2, 1, names)


def test_a_torn_last_line_stays_red_when_the_result_bundle_is_missing_or_unreadable(monkeypatch, tmp_path):
    tree = _bundle_json({HALLIE: "Passed"})
    no_verdict = [f"{HALLIE}: no verdict line in the log"]
    for d in ("absent", "tool-failed", "not-json"):
        (tmp_path / d).mkdir()
    assert _lane_run(monkeypatch, tmp_path / "absent", TORN_LAST, tree, bundle_exists=False)[:3] == (2, 1, no_verdict)
    assert _lane_run(monkeypatch, tmp_path / "tool-failed", TORN_LAST, tree, tool_rc=1)[:3] == (2, 1, no_verdict)
    assert _lane_run(monkeypatch, tmp_path / "not-json", TORN_LAST, "not a tree")[:3] == (2, 1, no_verdict)


def test_the_result_bundle_never_overrules_a_console_verdict(monkeypatch, tmp_path):
    """Never weaken: a sensor the console says FAILED stays failed though the bundle says Passed."""
    log = "\n".join([
        "Test case 'A/one()' failed on 'My Mac - VideoScan (1)' (0.001 seconds)",
        "Test case 'P/each(_:)' passed on 'My Mac - VideoScan (1)' (0.001 seconds)",
        "Test case 'HallieShellCLITests/eileensChil",
        "** TEST FAILED **",
    ])
    tree = _bundle_json({"A/one()": "Passed", "P/each(_:)": "Passed", HALLIE: "Passed"})
    p, f, names, rc = _lane_run(monkeypatch, tmp_path, log, tree)
    assert (p, f, names) == (2, 1, ["A/one()"])
    # skipped / expected failure in the bundle: a verdict, never counted as passed
    (tmp_path / BUNDLE).rmdir()
    for res in ("Skipped", "Expected Failure"):
        tree = _bundle_json({HALLIE: res})
        assert _lane_run(monkeypatch, tmp_path, TORN_LAST, tree) == (2, 0, [], 0)


def test_the_app_half_writes_a_fresh_result_bundle_into_the_log_dir(monkeypatch, tmp_path):
    calls = _capture_runs(monkeypatch)
    stale = tmp_path / BUNDLE
    (stale / "Data").mkdir(parents=True)
    sl.run_app(APP[:2], tmp_path, tmp_path / "dd")
    (cmd,) = calls
    i = cmd.index("-resultBundlePath")
    assert cmd[i + 1] == str(stale)
    assert not stale.exists(), "a stale bundle must never vouch for this run (and xcodebuild refuses an existing path)"


def test_an_empty_run_is_never_green(monkeypatch, tmp_path, capsys):
    # The app half "ran" zero tests (a filter that matched nothing): red.
    monkeypatch.setattr(sl, "manifest_check", lambda *a, **k: ([], 0.0))
    monkeypatch.setattr(sl, "run_app", lambda *a, **k: (0, 0, [], 0, 1.0))
    monkeypatch.setattr(sl, "run_core", lambda *a, **k: (3, 0, [], 0, 1.0))
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 1
    assert "SENSOR LANE RED" in capsys.readouterr().err
    monkeypatch.setattr(sl, "run_app", lambda *a, **k: (700, 0, [], 0, 1.0))
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 0
    monkeypatch.setattr(sl, "run_app", lambda *a, **k: (699, 1, ["x()"], 65, 1.0))
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 1
    assert "VideoScanTests: x()" in capsys.readouterr().err


# ---- GH #400: the gauntlet manifest is validated in the lane ----------------

STAGES = ["unit", "regression", "integration", "performance", "hallie", "stress", "ui"]


def _tree_with_manifest(root: Path, listed: list, declared: list) -> Path:
    """A minimal checkout: one Python test file declaring `declared`, and a
    manifest that lists `listed` for it (python is unadapted, so it is blocked)."""
    (root / "tests").mkdir(parents=True)
    (root / "tests" / "test_x.py").write_text("".join(f"def {n}():\n    pass\n\n" for n in declared))
    (root / "scripts" / "gauntlet").mkdir(parents=True)
    manifest = {
        "schema": 1,
        "assignments": [{"path": "tests/test_x.py", "kind": "python", "stage": "unit", "suites": ["test_x.py"],
                         "tests": listed, "blocked_reason": "no python adapter"}],
        "stages": [{"name": n, "expected_floor": 1, "selectors": [], "package_selectors": [],
                    "blocked": [{"name": "tests/test_x.py", "reason": "no python adapter"}] if n == "unit" else []}
                   for n in STAGES],
    }
    (root / "scripts" / "gauntlet" / "manifest.json").write_text(json.dumps(manifest))
    return root


needs_swift = pytest.mark.skipif(sys.platform != "darwin" or shutil.which("swift") is None,
                                 reason="macOS-only: runs scripts/gauntlet/inventory.swift with swift")


@needs_swift
def test_a_test_added_to_an_existing_file_without_a_manifest_edit_is_an_error(tmp_path):
    """RED first (GH #400, 2026-10-30 and 11/06, 11/08, 11/10): a new test function in
    an EXISTING file passed pre-commit and the lane, and blocked the M4 gauntlet in 1 s."""
    stale = _tree_with_manifest(tmp_path / "stale", listed=["test_a"], declared=["test_a", "test_b"])
    errors, _ = sl.manifest_check(stale)
    assert errors == ["tests inventory changed (unassigned or stale): tests/test_x.py"]


@needs_swift
def test_a_manifest_that_matches_the_source_has_no_errors(tmp_path):
    good = _tree_with_manifest(tmp_path / "good", listed=["test_a", "test_b"], declared=["test_a", "test_b"])
    assert sl.manifest_check(good)[0] == []


@needs_swift
def test_a_manifest_that_cannot_be_checked_is_an_error_not_a_pass(tmp_path):
    # No manifest at all, and one that is not JSON: the validator exits 2 with no
    # errors list. "Could not check" must never read as "nothing wrong".
    (tmp_path / "none").mkdir()
    errors, _ = sl.manifest_check(tmp_path / "none")
    assert len(errors) == 1 and "could not be validated" in errors[0]
    bad = _tree_with_manifest(tmp_path / "bad", listed=["test_a"], declared=["test_a"])
    (bad / "scripts" / "gauntlet" / "manifest.json").write_text("{ not json")
    errors, _ = sl.manifest_check(bad)
    assert len(errors) == 1 and "could not be validated" in errors[0]


@needs_swift
def test_this_checkouts_manifest_is_current():
    # Truth: the real validator on the real tree (what the gauntlet preflight runs).
    errors, _ = sl.manifest_check(ROOT)
    assert errors == [], errors


def test_a_stale_manifest_makes_the_lane_red_and_says_how_to_refresh(monkeypatch, tmp_path, capsys):
    monkeypatch.setattr(sl, "run_app", lambda *a, **k: (700, 0, [], 0, 1.0))
    monkeypatch.setattr(sl, "run_core", lambda *a, **k: (3, 0, [], 0, 1.0))
    monkeypatch.setattr(sl, "manifest_check",
                        lambda *a, **k: (["tests inventory changed (unassigned or stale): tests/test_x.py"], 5.0))
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 1
    out = capsys.readouterr()
    assert "SENSOR LANE RED" in out.err
    assert "gauntlet manifest: tests inventory changed (unassigned or stale): tests/test_x.py" in out.err
    assert "inventory.swift --discover" in out.err and "scripts/gauntlet/manifest.json" in out.err
    assert "sensor lane GREEN" not in out.out
    # ... also when only one half is asked for: the stamp covers the tree either way.
    assert sl.main(["run", "--app-only", "--log-dir", str(tmp_path)]) == 1
    assert sl.main(["run", "--core-only", "--log-dir", str(tmp_path)]) == 1
    monkeypatch.setattr(sl, "manifest_check", lambda *a, **k: ([], 5.0))
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 0
    assert "sensor lane GREEN (703 tests)" in capsys.readouterr().out


# ---- sealed: every test process the lane starts runs in a sealed home (DECISIONS 2026-11-22) ----

def _capture_runs(monkeypatch):
    calls = []

    def fake_run(args, **kw):
        calls.append(list(args))
        return subprocess.CompletedProcess(args, 0)
    monkeypatch.setattr(sl.subprocess, "run", fake_run)
    return calls


def test_the_app_half_runs_its_test_host_in_a_sealed_home(monkeypatch, tmp_path):
    calls = _capture_runs(monkeypatch)
    sl.run_app(APP[:2], tmp_path, tmp_path / "dd")
    (cmd,) = calls
    sealed = [sys.executable, str(ROOT / "scripts" / "sealed_home.py"), "run", "--empty", "--"]
    assert cmd[:len(sealed)] == sealed, cmd
    assert cmd[len(sealed):len(sealed) + 2] == ["xcodebuild", "test"]


def test_the_core_half_builds_under_the_real_home_then_tests_sealed(monkeypatch, tmp_path):
    calls = _capture_runs(monkeypatch)
    sl.run_core(CORE[:2], tmp_path)
    build, test = calls
    assert build[:3] == ["swift", "build", "--build-tests"], "the build keeps the real home (SwiftPM caches)"
    sealed = [sys.executable, str(ROOT / "scripts" / "sealed_home.py"), "run", "--empty", "--plain", "--"]
    assert test[:len(sealed)] == sealed, test
    assert test[len(sealed):len(sealed) + 3] == ["swift", "test", "--skip-build"], "the sealed step must not build"


def test_a_failed_core_build_does_not_run_the_tests(monkeypatch, tmp_path):
    calls = []
    monkeypatch.setattr(sl.subprocess, "run", lambda args, **kw: (calls.append(args), subprocess.CompletedProcess(args, 1))[1])
    p, f, names, rc, el = sl.run_core(CORE[:1], tmp_path)
    assert rc == 1 and len(calls) == 1


def test_derived_data_on_an_external_volume_is_refused_gh510(monkeypatch, tmp_path, capsys):
    ran = []
    monkeypatch.setattr(sl, "run_app", lambda *a, **k: ran.append(a) or (700, 0, [], 0, 1.0))
    monkeypatch.setattr(sl, "run_core", lambda *a, **k: ran.append(a) or (3, 0, [], 0, 1.0))
    monkeypatch.setattr(sl, "manifest_check", lambda *a, **k: ([], 0.0))
    assert sl.main(["run", "--derived-data", "/Volumes/SomeDrive/dd/x", "--log-dir", str(tmp_path)]) == 2
    err = capsys.readouterr().err
    assert "REFUSED" in err and "#510" in err and not ran
    assert not sl.external_volume(Path.home() / "Library" / "Caches" / "x")


# ---- GH #553 item 2: a run that skips a half is PARTIAL, never GREEN ---------

def _green_halves(monkeypatch):
    monkeypatch.setattr(sl, "manifest_check", lambda *a, **k: ([], 0.0))
    monkeypatch.setattr(sl, "run_app", lambda *a, **k: (700, 0, [], 0, 1.0))
    monkeypatch.setattr(sl, "run_core", lambda *a, **k: (3, 0, [], 0, 1.0))


def test_a_narrowed_run_is_partial_never_green_gh553(monkeypatch, tmp_path, capsys):
    """RED first (2026-12-04): `--app-only` printed "sensor lane GREEN (700 tests)" — the line
    run_sensors.sh stamps the whole tree on — though the Core sensors never ran."""
    _green_halves(monkeypatch)
    for flag, n, skipped in (("--app-only", 700, "Core"), ("--core-only", 3, "app")):
        assert sl.main(["run", flag, "--log-dir", str(tmp_path)]) == 0
        out = capsys.readouterr().out
        assert "sensor lane GREEN" not in out, flag
        assert f"sensor lane PARTIAL ({n} tests; {flag}: the {skipped} half did not run)" in out, out
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 0
    out = capsys.readouterr().out
    assert "sensor lane GREEN (703 tests)" in out and "PARTIAL" not in out


def test_a_red_narrowed_run_is_still_red(monkeypatch, tmp_path, capsys):
    _green_halves(monkeypatch)
    monkeypatch.setattr(sl, "run_app", lambda *a, **k: (699, 1, ["x()"], 65, 1.0))
    assert sl.main(["run", "--app-only", "--log-dir", str(tmp_path)]) == 1
    io = capsys.readouterr()
    assert "SENSOR LANE RED" in io.err and "PARTIAL" not in io.out and "GREEN" not in io.out


def test_flags_that_would_skip_everything_or_are_abbreviated_are_refused(monkeypatch, tmp_path, capsys):
    """`--app-only --core-only` ran neither half; argparse also took `--app` for `--app-only`,
    a spelling run_sensors.sh could not see."""
    _green_halves(monkeypatch)
    for argv in (["--app-only", "--core-only"], ["--app"], ["--core"], ["--derived", "/tmp/x"]):
        with pytest.raises(SystemExit) as e:
            sl.main(["run", *argv, "--log-dir", str(tmp_path)])
        assert e.value.code == 2, argv
    assert "sensor lane" not in capsys.readouterr().out


def test_zero_core_sensors_discovered_is_red_not_a_silently_skipped_half(monkeypatch, tmp_path, capsys):
    """The Core half was skipped without a word when discovery found nothing there, and the
    app half alone printed GREEN: the same hole as --app-only, with no flag."""
    _green_halves(monkeypatch)
    real = sl.discover
    monkeypatch.setattr(sl, "discover", lambda root, target: [] if target == "VideoScanCoreTests" else real(root, target))
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 1
    io = capsys.readouterr()
    assert "ZERO core sensors" in io.err and "sensor lane GREEN" not in io.out


# ---- GH #553 item 1: the branch's own Swift files are recompiled and judged ----
# Reproduced 2026-12-04: `weak var` (never mutated) added to PreviewStreamStartTests.swift, the
# suite built into the lane's DerivedData, then the lane: 0 files compiled, "0 warning(s) in 0
# compiled file(s), green", GREEN and stamped. After `touch`: RED. (No build in these tests: the
# halves are fakes that write the log a build would.)

def _git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=True).stdout.strip()


def _branch_repo(tmp_path: Path) -> Path:
    """main: a, b, gone, gone_unstaged, keep, old_name (.swift), notes.txt. origin/main then moves on
    (keep.swift changes THERE); the branch forks before that."""
    r = tmp_path / "repo"
    r.mkdir()
    _git(r, "init", "-q", "-b", "main")
    _git(r, "config", "user.email", "t@t"); _git(r, "config", "user.name", "t")
    for n in ("a.swift", "b.swift", "gone.swift", "gone_unstaged.swift", "keep.swift", "old_name.swift", "notes.txt"):
        (r / n).write_text(f"// {n}\nlet x = 1\nlet y = 2\nlet z = 3\n")
    (r / ".gitignore").write_text("ignored.swift\n.dd/\n")
    _git(r, "add", "-A"); _git(r, "commit", "-qm", "base")
    _git(r, "checkout", "-q", "-b", "fix/branch")
    _git(r, "checkout", "-q", "main")
    (r / "keep.swift").write_text("// changed on main after the fork\n")
    _git(r, "commit", "-qam", "main moves on")
    _git(r, "update-ref", "refs/remotes/origin/main", "HEAD")
    _git(r, "checkout", "-q", "fix/branch")
    return r


def test_the_changed_set_is_the_merge_base_diff_plus_uncommitted_swift_only_without_deleted(tmp_path):
    r = _branch_repo(tmp_path)
    # committed on the branch: an edit, a new file, a rename, a deletion, a non-Swift edit
    (r / "a.swift").write_text("// a, edited\n")
    (r / "committed.swift").write_text("// new\n")
    _git(r, "mv", "old_name.swift", "new_name.swift")
    _git(r, "rm", "-q", "gone.swift")
    (r / "notes.txt").write_text("edited\n")
    _git(r, "add", "-A"); _git(r, "commit", "-qm", "branch work")
    # uncommitted: staged new, unstaged edit, unstaged delete, untracked (one in a folder with a space),
    # an ignored file, build output, untracked non-Swift
    (r / "staged.swift").write_text("// staged\n"); _git(r, "add", "staged.swift")
    (r / "b.swift").write_text("// b, edited, not staged\n")
    (r / "gone_unstaged.swift").unlink()
    (r / "untracked.swift").write_text("// untracked\n")
    (r / "Dir With Space").mkdir(); (r / "Dir With Space" / "c.swift").write_text("// c\n")
    (r / "ignored.swift").write_text("// ignored\n")
    (r / ".dd").mkdir(); (r / ".dd" / "Generated.swift").write_text("// build product\n")
    (r / "untracked.txt").write_text("x\n")
    files, base, error = REAL_CHANGED(r)
    assert error is None
    assert base == _git(r, "merge-base", "HEAD", "origin/main") != _git(r, "rev-parse", "origin/main")
    assert files == sorted(["a.swift", "committed.swift", "new_name.swift", "staged.swift", "b.swift",
                            "untracked.swift", "Dir With Space/c.swift"])
    # keep.swift changed only on main AFTER the fork: the merge-base, not origin/main's tip, is the base
    assert "keep.swift" not in files


def test_a_tree_identical_to_origin_main_has_no_changed_files(tmp_path):
    r = _branch_repo(tmp_path)
    _git(r, "checkout", "-q", "main")
    assert REAL_CHANGED(r)[::2] == ([], None)


def test_a_base_that_cannot_be_found_is_an_error_not_nothing_changed(tmp_path):
    r = _branch_repo(tmp_path)
    (r / "a.swift").write_text("// edited\n")
    _git(r, "update-ref", "-d", "refs/remotes/origin/main")
    files, base, error = REAL_CHANGED(r)
    assert files == [] and error and "origin/main" in error and "merge-base" in error
    (tmp_path / "not-a-repo").mkdir()
    assert REAL_CHANGED(tmp_path / "not-a-repo")[2]


def test_which_half_builds_a_file():
    core = "VideoScan/VideoScanCore/"
    assert sl.lane_halves("VideoScan/VideoScanTests/PreviewStreamStartTests.swift") == {"app"}
    assert sl.lane_halves("VideoScan/VideoScan/Media/PreviewStreamStart.swift") == {"app"}
    assert sl.lane_halves("VideoScan/VideoScanBackground/XPCServer.swift") == {"app"}
    assert sl.lane_halves("VideoScan/VideoScanUITests/SmokeUITests.swift") == {"app"}
    assert sl.lane_halves(core + "Sources/VideoScanCore/Background/XPCConnectionLog.swift") == {"app", "core"}
    assert sl.lane_halves(core + "Sources/videoscan-tree-ingest/main.swift") == {"core"}
    assert sl.lane_halves(core + "Tests/VideoScanCoreTests/RollCallTests.swift") == {"core"}
    # no lane build compiles these: counted as changed, not as judged
    for rel in (core + "Package.swift", core + "Tests/VideoScanCoreTests/Fixtures/Sample.swift",
                "scripts/gauntlet/inventory.swift", "TestDriver/Sources/TestDriver/main.swift", "tools/html_to_pdf.swift"):
        assert sl.lane_halves(rel) == set(), rel
    # unknown places under the project or the package are ASSUMED built: red if they are not, never silent
    assert sl.lane_halves("VideoScan/SomeNewTarget/New.swift") == {"app"}
    assert sl.lane_halves(core + "Plugins/Gen/plugin.swift") == {"core"}
    # the real tree: every tracked Swift file under the four app folders and the package is classified as built
    tracked = _git(ROOT, "ls-files", "VideoScan/*.swift").splitlines()
    assert len(tracked) > 3000
    assert [t for t in tracked if not sl.lane_halves(t)] == [core + "Package.swift"]


def test_touching_is_what_forces_the_recompile_and_a_missing_file_is_not_fatal(tmp_path):
    import os
    f = tmp_path / "A.swift"
    f.write_text("let a = 1\n")
    os.utime(f, (1_000_000, 1_000_000))
    assert REAL_FORCE(tmp_path, ["A.swift", "Gone.swift"]) == ["Gone.swift"], "what could not be touched is returned"
    assert f.stat().st_mtime > 1_700_000_000 and f.read_text() == "let a = 1\n"


X_TESTS = "VideoScan/VideoScanTests/GH553ThrowawayXTests.swift"
Y_TESTS = "VideoScan/VideoScanTests/GH553ThrowawayYTests.swift"
CORE_SRC = "VideoScan/VideoScanCore/Sources/VideoScanCore/GH553Throwaway.swift"
CORE_TEST = "VideoScan/VideoScanCore/Tests/VideoScanCoreTests/GH553ThrowawayCoreTests.swift"
SCRIPT_SWIFT = "scripts/gauntlet/gh553_throwaway.swift"


def _xc_compile(*rels: str) -> str:
    names = ",\\ ".join(Path(r).name for r in rels)
    return (f"SwiftCompile normal arm64 Compiling\\ {names} " + " ".join(str(ROOT / r) for r in rels)
            + " (in target 'VideoScanTests' from project 'VideoScan')\n")


def _lane_with_logs(monkeypatch, changed, app_log: str, core_log: str, error=None):
    """main() with fake halves that write the given build logs; returns the order of events."""
    events = []
    monkeypatch.setattr(sl, "manifest_check", lambda *a, **k: ([], 0.0))
    monkeypatch.setattr(sl, "changed_swift_files", lambda *a, **k: (list(changed), "abcdef0123456789", error))
    monkeypatch.setattr(sl, "force_recompile", lambda repo, rels: events.append(("touch", sorted(rels))) or [])

    def app(sensors, log_dir, dd):
        events.append(("app",))
        (log_dir / "sensor-lane-app.log").write_text(app_log)
        return 700, 0, [], 0, 1.0

    def core(sensors, log_dir):
        events.append(("core",))
        (log_dir / "sensor-lane-core.log").write_text(core_log)
        return 3, 0, [], 0, 1.0
    monkeypatch.setattr(sl, "run_app", app)
    monkeypatch.setattr(sl, "run_core", core)
    return events


def test_a_changed_file_the_build_did_not_compile_is_red_gh553(monkeypatch, tmp_path, capsys):
    """RED first: the lane was GREEN whatever its build compiled — a changed file with a new
    warning, already built by the touched-suite run, was never in the lane's log."""
    changed = [X_TESTS, Y_TESTS, CORE_SRC, CORE_TEST, SCRIPT_SWIFT]
    events = _lane_with_logs(monkeypatch, changed, app_log=_xc_compile(X_TESTS),
                             core_log="Compile GH553ThrowawayCoreTests.swift\n")
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 1
    io = capsys.readouterr()
    assert events[0] == ("touch", sorted([X_TESTS, Y_TESTS, CORE_SRC, CORE_TEST])), "touched BEFORE either build; not the script"
    assert f"changed but not compiled: {Y_TESTS} (app half" in io.err
    assert f"changed but not compiled: {CORE_SRC} (app half" in io.err
    assert f"changed but not compiled: {CORE_SRC} (core half" in io.err
    assert X_TESTS + " (" not in io.err and CORE_TEST + " (" not in io.err and SCRIPT_SWIFT not in io.err
    assert "0 warning(s) in 0 file(s); 2 changed file(s) judged, RED against the baseline" in io.out
    assert "sensor lane GREEN" not in io.out
    assert "changed Swift files (vs merge-base abcdef012 with origin/main, + uncommitted): 5, 4 in a target" in io.out


def test_every_changed_file_compiled_and_clean_is_green_and_the_label_is_true(monkeypatch, tmp_path, capsys):
    changed = [X_TESTS, Y_TESTS, CORE_SRC, CORE_TEST, SCRIPT_SWIFT]
    _lane_with_logs(monkeypatch, changed, app_log=_xc_compile(X_TESTS, Y_TESTS) + _xc_compile(CORE_SRC),
                    core_log="Compile GH553Throwaway.swift\nCompile GH553ThrowawayCoreTests.swift\n")
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 0
    out = capsys.readouterr().out
    assert "warning ratchet:                 0 warning(s) in 0 file(s); 4 changed file(s) judged, green against the baseline" in out
    assert "compiled file(s)" not in out, "the second number is files WITH warnings; it was labelled 'compiled file(s)'"
    assert "sensor lane GREEN (703 tests)" in out


def test_a_new_warning_in_a_changed_file_is_red_once_the_file_is_compiled(monkeypatch, tmp_path, capsys):
    """What the reproduction shows end to end, without the build: compiled -> the warning is in
    this run's log -> the ratchet judges it."""
    warning = (f"{ROOT / X_TESTS}:306:18: warning: weak variable 'stillAlive' was never mutated; "
               "consider changing to 'let' constant [#VariableNeverMutated::WeakMutability]\n")
    _lane_with_logs(monkeypatch, [X_TESTS], app_log=_xc_compile(X_TESTS) + warning, core_log="")
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 1
    io = capsys.readouterr()
    assert f"warning ratchet: {X_TESTS} [other]: 1 warning(s), baseline 0 (+1)" in io.err
    assert "1 warning(s) in 1 file(s); 1 changed file(s) judged, RED against the baseline" in io.out


def test_two_changed_files_of_one_name_need_two_core_compile_lines(tmp_path):
    a = "VideoScan/VideoScanCore/Sources/videoscan-tree-ingest/main.swift"
    b = "VideoScan/VideoScanCore/Sources/videoscan-audio-match/main.swift"
    log = tmp_path / "core.log"
    log.write_text("Compile main.swift\n    builtin-SwiftPerFileCompile main.swift\nCompiling main.swift\n")
    expected = {a: {"core"}, b: {"core"}}
    assert [rel for rel, _ in sl.not_compiled(expected, None, log)] == [a], "one line proves one file"
    log.write_text("Compile main.swift\nCompile main.swift\n")
    assert sl.not_compiled(expected, None, log) == []
    # a log that is not there proves nothing
    assert len(sl.not_compiled(expected, None, tmp_path / "absent.log")) == 2
    assert len(sl.not_compiled({X_TESTS: {"app"}}, tmp_path / "absent.log", None)) == 1


def test_a_partial_run_asks_only_the_half_it_ran(monkeypatch, tmp_path, capsys):
    changed = [X_TESTS, CORE_SRC, CORE_TEST]
    events = _lane_with_logs(monkeypatch, changed, app_log=_xc_compile(X_TESTS, CORE_SRC), core_log="")
    assert sl.main(["run", "--app-only", "--log-dir", str(tmp_path)]) == 0
    out = capsys.readouterr().out
    assert events == [("touch", sorted([X_TESTS, CORE_SRC])), ("app",)]
    assert "2 changed file(s) judged" in out and "sensor lane PARTIAL (700 tests; --app-only" in out


def test_not_knowing_what_changed_is_red(monkeypatch, tmp_path, capsys):
    _lane_with_logs(monkeypatch, [], app_log="", core_log="",
                    error="cannot tell which Swift files this branch changed: `git merge-base HEAD origin/main` failed (x)")
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 1
    io = capsys.readouterr()
    assert "changed files: cannot tell which Swift files this branch changed" in io.err
    assert "sensor lane GREEN" not in io.out


def test_the_core_build_names_the_files_it_compiles(monkeypatch, tmp_path):
    """Plain `swift build` prints "[3 / 7] VideoScanCore" and no file name: no compile evidence."""
    calls = _capture_runs(monkeypatch)
    sl.run_core(CORE[:1], tmp_path)
    assert "-v" in calls[0] and calls[0][:3] == ["swift", "build", "--build-tests"]


# ---- GH #553 review (2026-12-04): the reviewer's four tests, adopted; --base; same-named Core files ----

INGEST_MAIN = "VideoScan/VideoScanCore/Sources/videoscan-tree-ingest/main.swift"
FIXTURES = ROOT / "tests" / "fixtures" / "sensor_lane"


def test_a_touch_that_failed_is_red_not_vouched_for_by_another_file_of_the_same_name(monkeypatch, tmp_path, capsys):
    """Reviewer, RED on 67667a509: the changed main.swift could not be touched (so it is NOT recompiled:
    the warm-build hole), and the build compiled a DIFFERENT, unchanged main.swift. `swift build -v`
    prints only "Compile main.swift": the lane counted it as evidence for the changed file and was GREEN."""
    _lane_with_logs(monkeypatch, [INGEST_MAIN], app_log="",
                    core_log="Compile main.swift\n    builtin-SwiftPerFileCompile main.swift\nCompiling main.swift\n")
    monkeypatch.setattr(sl, "force_recompile", REAL_FORCE)

    def refuse(path, times=None, **k):
        raise PermissionError(1, "Operation not permitted", str(path))
    monkeypatch.setattr(sl.os, "utime", refuse)
    rc = sl.main(["run", "--log-dir", str(tmp_path)])
    io = capsys.readouterr()
    assert "sensor lane GREEN" not in io.out, "GREEN though the changed file was never touched, so never proven recompiled"
    assert rc == 1
    assert f"could not force a recompile of: {INGEST_MAIN}" in io.err
    assert "0 changed file(s) judged, RED" in io.out


def test_the_ratchet_line_is_not_green_when_the_lane_could_not_tell_what_changed(monkeypatch, tmp_path, capsys):
    """Reviewer, RED on 67667a509: "0 changed file(s) judged, green against the baseline" under a RED lane."""
    _lane_with_logs(monkeypatch, [], app_log="", core_log="",
                    error="cannot tell which Swift files this branch changed: x")
    monkeypatch.setattr(sl, "changed_swift_files", lambda *a, **k: ([], "", "cannot tell which Swift files this branch changed: x"))
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 1
    out = capsys.readouterr().out
    line = next(l for l in out.splitlines() if "warning ratchet:" in l)
    assert "green against the baseline" not in line, line
    assert "changed files UNKNOWN, RED" in line
    assert "+ uncommitted): UNKNOWN" in out


def test_touching_leaves_git_status_clean_and_the_tree_hash_alone(tmp_path):
    """Reviewer's pin: touching does not dirty git, move the tree hash, or re-enter the changed set."""
    import os
    r = tmp_path / "repo"
    r.mkdir()
    _git(r, "init", "-q", "-b", "main")
    _git(r, "config", "user.email", "t@t"); _git(r, "config", "user.name", "t")
    (r / "a.swift").write_text("let a = 1\n")
    _git(r, "add", "-A"); _git(r, "commit", "-qm", "base")
    _git(r, "update-ref", "refs/remotes/origin/main", "HEAD")
    os.utime(r / "a.swift", (1_000_000, 1_000_000))
    _git(r, "status", "--porcelain")
    assert REAL_FORCE(r, ["a.swift"]) == []
    assert (r / "a.swift").stat().st_mtime > 1_700_000_000
    assert REAL_CHANGED(r) == ([], _git(r, "rev-parse", "HEAD"), None)
    assert _git(r, "status", "--porcelain", "--untracked-files=no") == ""
    assert _git(r, "diff", "--name-only", "HEAD", "--") == ""


def _m4_shaped_repo(tmp_path: Path):
    """The M4 testbed's shape: origin/main is what that repo last fetched; only <sha> was pushed
    (refs/m4run/<sha>); the work tree is a detached worktree at <sha>."""
    r = tmp_path / "m4repo"
    r.mkdir()
    _git(r, "init", "-q", "-b", "main")
    _git(r, "config", "user.email", "t@t"); _git(r, "config", "user.name", "t")
    (r / "old.swift").write_text("let o = 1\n")
    _git(r, "add", "-A"); _git(r, "commit", "-qm", "what origin/main was at the last fetch")
    _git(r, "update-ref", "refs/remotes/origin/main", "HEAD")
    for i in range(5):                                   # main moved on elsewhere; only the sha was pushed here
        (r / f"merged{i}.swift").write_text("let m = 1\n")
    _git(r, "add", "-A"); _git(r, "commit", "-qm", "five features already on the real origin/main")
    main_tip = _git(r, "rev-parse", "HEAD")
    (r / "branch.swift").write_text("let b = 1\n")
    _git(r, "add", "-A"); _git(r, "commit", "-qm", "the branch under test")
    sha = _git(r, "rev-parse", "HEAD")
    _git(r, "update-ref", f"refs/m4run/{sha}", sha)
    _git(r, "checkout", "-q", "--detach", "refs/remotes/origin/main")
    wt = tmp_path / "work"
    _git(r, "worktree", "add", "-q", "--detach", str(wt), sha)
    return r, wt, main_tip, sha


def test_a_detached_worktree_of_a_pushed_sha(tmp_path):
    """Reviewer's pin, and what --base is for. Default base on such a host: stale -> everything since
    the stale ref; absent -> an error (RED). With the sender's base, neither matters."""
    r, wt, main_tip, sha = _m4_shaped_repo(tmp_path)
    files, base, err = REAL_CHANGED(wt)
    assert err is None and len(files) == 6               # every file since the stale ref, each run
    # (b) a branch: the sender passes merge-base(sha, its current origin/main) — an ancestor of sha, so it is here
    assert REAL_CHANGED(wt, main_tip) == (["branch.swift"], main_tip, None)
    # (a) main's tip itself: the base IS the sha, the changed set is empty
    assert REAL_CHANGED(wt, sha) == ([], sha, None)
    _git(r, "update-ref", "-d", "refs/remotes/origin/main")
    files, base, err = REAL_CHANGED(wt)
    assert files == [] and err                           # no base: RED, never "nothing changed"
    assert REAL_CHANGED(wt, main_tip) == (["branch.swift"], main_tip, None), "no ref on the host is needed"
    files, base, err = REAL_CHANGED(wt, "0123456789abcdef0123456789abcdef01234567")
    assert files == [] and err and "0123456789abcdef" in err, "a base that is not in the repo is RED too"


def test_the_base_option_reaches_the_changed_set_and_the_line_names_it(monkeypatch, tmp_path, capsys):
    asked = []
    _lane_with_logs(monkeypatch, [], app_log="", core_log="")
    monkeypatch.setattr(sl, "changed_swift_files", lambda repo, base: asked.append(base) or ([], "f" * 40, None))
    assert sl.main(["run", "--base", "c" * 40, "--log-dir", str(tmp_path)]) == 0
    assert "merge-base fffffffff with " + "c" * 40 in capsys.readouterr().out
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 0
    assert asked == ["c" * 40, "origin/main"]


def test_a_changed_core_file_with_namesakes_touches_them_all_and_needs_a_line_for_each(monkeypatch, tmp_path, capsys):
    """The package has four main.swift (plus none in Tests). One changed: all are touched, and the
    Core log must hold as many `Compile main.swift` lines — fewer, and nobody can tell whose they are."""
    mains = sl.core_files_by_name(ROOT)["main.swift"]
    assert INGEST_MAIN in mains and len(mains) >= 4 and all(m.startswith(sl.CORE_REL + "Sources/") for m in mains)
    assert not any(".build" in Path(p).parts for rels in sl.core_files_by_name(ROOT).values() for p in rels)
    events = _lane_with_logs(monkeypatch, [INGEST_MAIN], app_log="",
                             core_log="Compile main.swift\n" * (len(mains) - 1))
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 1
    io = capsys.readouterr()
    assert events[0] == ("touch", sorted(mains))
    assert (f"changed but not compiled: {INGEST_MAIN} (core half: cannot tell which main.swift was compiled — "
            f"{len(mains) - 1} `Compile main.swift` line(s) for {len(mains)} file(s) of that name)") in io.err
    _lane_with_logs(monkeypatch, [INGEST_MAIN], app_log="", core_log="Compile main.swift\n" * len(mains))
    assert sl.main(["run", "--log-dir", str(tmp_path)]) == 0
    assert "1 changed file(s) judged, green" in capsys.readouterr().out


def _fixture(tmp_path: Path, name: str) -> Path:
    """A trimmed REAL build log (tests/fixtures/sensor_lane), its @REPO@ placeholder set to this checkout."""
    p = tmp_path / name
    p.write_text((FIXTURES / name).read_text().replace("@REPO@", str(ROOT)))
    return p


def test_real_xcodebuild_logs_give_compile_evidence_by_full_path(tmp_path):
    preview = "VideoScan/VideoScanTests/PreviewStreamStartTests.swift"
    one = _fixture(tmp_path, "xcodebuild_incremental_one_file.log")
    assert sl.warning_ratchet.compiled_files([one])[0] == {preview}
    assert sl.not_compiled({preview: {"app"}}, one, None) == []
    assert [r for r, _ in sl.not_compiled({X_TESTS: {"app"}}, one, None)] == [X_TESTS]
    assert sl.warning_ratchet.per_file(sl.warning_ratchet.parse_logs([one])) == {preview: 1}
    # a cold build: many files on one SwiftCompile line, in every target the scheme builds
    cold = _fixture(tmp_path, "xcodebuild_cold_batches.log")
    rels, _ = sl.warning_ratchet.compiled_files([cold])
    for rel in (preview, "VideoScan/VideoScan/Media/PreviewStreamStart.swift", "VideoScan/VideoScanBackground/XPCServer.swift",
                "VideoScan/VideoScanCore/Sources/VideoScanCore/Background/XPCConnectionLog.swift"):
        assert rel in rels, rel
    assert any(r.startswith("VideoScan/VideoScanUITests/") for r in rels)
    assert len(rels) > 20 and not any("GRDB" in r or ".dd/" in r for r in rels), "package checkouts are not ours"


def test_real_swift_build_v_logs_give_one_compile_line_per_file(tmp_path):
    roll = "VideoScan/VideoScanCore/Tests/VideoScanCoreTests/RollCallTests.swift"
    one = _fixture(tmp_path, "swiftbuild_v_incremental_one_file.log")
    assert sl.warning_ratchet.swiftpm_compile_counts([one]) == {"RollCallTests.swift": 1}
    assert sl.not_compiled({roll: {"core"}}, None, one) == []
    assert sl.warning_ratchet.per_file(sl.warning_ratchet.parse_logs([one])) == {roll: 1}, "the warning, ANSI and all"
    # a cold module build: still one `Compile X.swift` per file; the batched "Compiling a.swift, b.swift, …"
    # progress lines are not evidence and are not read as file names
    cold = _fixture(tmp_path, "swiftbuild_v_cold_module.log")
    assert "Compiling PreviewSweepEngineTests.swift, PreviewSweepExecutorFactoryTests.swift," in cold.read_text()
    counts = sl.warning_ratchet.swiftpm_compile_counts([cold])
    assert counts and set(counts.values()) == {1} and "test_entry_point.swift" in counts
    assert all(n.endswith(".swift") and "," not in n for n in counts)
