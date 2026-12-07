"""The session banner's Hallie replay line (2026-11-15).

Regression: the nightlies of 11/05, 11/06 and 11/15 replayed nothing (Ollama
was down) and nothing said so — the nightly row stayed status=ok.
"""
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts"))
import hallie_replay_alert as alert  # noqa: E402

DOWN = ("hallie replay failed before any lane: host http://127.0.0.1:11434 did not answer /api/tags "
        "(or lists no models); wanted model qwen3.8:27b-mlx (documented brain (app setting unset))")
OK = "hallie replay ok: strict 56/56 pass, 0 fail, 0 incomplete; advisory 670/826 pass, 156 fail (advisory); 721s"


def night(logs: Path, stamp: str, replay: str | None) -> None:
    (logs / f"nightly_test_{stamp}.log").write_text("[02:00:05] === Nightly local test run starting ===\n")
    if replay is not None:
        (logs / f"nightly_test_{stamp}.log.hallie-replay").write_text(replay)


def test_the_real_line_of_2026_11_15_is_red(tmp_path):
    night(tmp_path, "20261114_020005", OK + "\n")
    night(tmp_path, "20261115_020005", DOWN + "\n")
    line = alert.alert(tmp_path)
    assert line.startswith("🔴 Hallie replay, nightly of 2026-11-15: failed before any lane: host http://127.0.0.1:11434 did not answer")
    assert "qwen3.8:27b-mlx" in line


def test_an_ok_replay_is_silent_even_after_a_bad_night(tmp_path):
    night(tmp_path, "20261115_020005", DOWN + "\n")
    night(tmp_path, "20261116_020005", OK + "\n")
    assert alert.alert(tmp_path) == ""


def test_strict_failures_and_incomplete_runs_are_red(tmp_path):
    night(tmp_path, "20261103_020005", "hallie replay failed: strict 52/56 pass, 4 fail, 0 incomplete; advisory 622/826 pass, 204 fail (advisory); 2186s\n")
    assert "strict 52/56 pass, 4 fail" in alert.alert(tmp_path)
    night(tmp_path, "20261104_020004", "hallie replay incomplete: strict 0/56 pass, 0 fail, 56 incomplete; advisory 0/826 pass, 0 fail (incomplete); 2s\n")
    assert alert.alert(tmp_path).startswith("🔴 Hallie replay, nightly of 2026-11-04: incomplete: strict 0/56")


def test_a_nightly_with_no_replay_file_or_no_verdict_is_red(tmp_path):
    night(tmp_path, "20261115_020005", None)
    assert alert.alert(tmp_path) == "🔴 Hallie replay left no verdict in the nightly of 2026-11-15 (it did not run, or was cut off)"
    # Cut off after the runner's progress lines: those are not a verdict.
    night(tmp_path, "20261116_020005", "hallie replay: http://127.0.0.1:11434 was down — started /opt/homebrew/bin/ollama serve\n"
                                       "hallie replay: qwen3.8:27b-mlx is loaded on http://127.0.0.1:11434 (41s)\n")
    assert "left no verdict in the nightly of 2026-11-16" in alert.alert(tmp_path)


def test_progress_lines_before_an_ok_verdict_do_not_hide_it(tmp_path):
    night(tmp_path, "20261116_020005", "hallie replay: http://127.0.0.1:11434 was down — started /opt/homebrew/bin/ollama serve\n"
                                       "hallie replay: qwen3.8:27b-mlx is loaded on http://127.0.0.1:11434 (41s)\n" + OK + "\n")
    assert alert.alert(tmp_path) == ""


def test_nonsense_never_raises_and_a_long_line_is_cut(tmp_path):
    assert alert.alert(tmp_path) == ""                      # a host with no nightly: silent
    night(tmp_path, "garbage", "\x00\xff not a verdict\n")
    assert "left no verdict in the nightly of garbage" in alert.alert(tmp_path)
    night(tmp_path, "zz_long", "hallie replay failed: " + "x" * 5000 + "\n")
    assert len(alert.alert(tmp_path)) < 400


def test_the_command_exits_zero_and_the_banner_calls_it(tmp_path):
    night(tmp_path, "20261115_020005", DOWN + "\n")
    proc = subprocess.run([sys.executable, str(REPO / "scripts/hallie_replay_alert.py"), "--logs", str(tmp_path)],
                          capture_output=True, text=True, timeout=30)
    assert proc.returncode == 0 and proc.stdout.startswith("🔴 Hallie replay, nightly of 2026-11-15")
    missing = subprocess.run([sys.executable, str(REPO / "scripts/hallie_replay_alert.py"), "--logs", str(tmp_path / "none")],
                             capture_output=True, text=True, timeout=30)
    assert missing.returncode == 0 and missing.stdout == ""
    hook = (REPO / ".claude/scripts/session_start.sh").read_text()
    assert 'scripts/hallie_replay_alert.py' in hook


# 2026-12-03: the runner ollama "stopped" at 02:41 never exited and held 145 GB until 07:13.
KILLED_LINE = ("hallie replay: KILLED orphaned ollama runner(s) 89679(145.6 GB,TERM) — ollama listed no model loaded, "
               "so nothing was using them (Rick 2026-12-03)")
ALIVE_LINE = "hallie replay: WARNING — a runner is still alive after the unload and was not killed: [{\"pid\":89679}]"


def test_a_killed_orphan_is_yellow_and_names_it_even_under_an_ok_verdict(tmp_path):
    night(tmp_path, "20261203_020006", KILLED_LINE + "\n" + OK + "\n")
    assert alert.alert(tmp_path) == ""
    assert alert.runner_alert(tmp_path) == ("🟡 Hallie replay, nightly of 2026-12-03: killed an orphaned ollama runner "
                                            "89679(145.6 GB,TERM) — ollama leaked it again")


def test_a_runner_left_alive_is_red_and_outranks_a_kill(tmp_path):
    night(tmp_path, "20261203_020006", KILLED_LINE + "\n" + ALIVE_LINE + "\n" + OK + "\n")
    assert alert.runner_alert(tmp_path).startswith("🔴 Hallie replay, nightly of 2026-12-03: an ollama runner is still alive")


def test_no_runner_line_is_silent_and_the_command_prints_both(tmp_path):
    night(tmp_path, "20261202_020006", OK + "\n")
    assert alert.runner_alert(tmp_path) == ""
    night(tmp_path, "20261203_020006", KILLED_LINE + "\n" + DOWN + "\n")
    proc = subprocess.run([sys.executable, str(REPO / "scripts/hallie_replay_alert.py"), "--logs", str(tmp_path)],
                          capture_output=True, text=True, timeout=30)
    out = proc.stdout.splitlines()
    assert proc.returncode == 0 and len(out) == 2 and out[0].startswith("🔴") and out[1].startswith("🟡")


def test_a_check_that_could_not_run_is_yellow_with_its_reason(tmp_path):
    night(tmp_path, "20261204_020006", "hallie replay: WARNING — orphaned runners NOT CHECKED: 2 processes listen on port 11434 "
                                       "(want exactly one ollama serve)\n" + OK + "\n")
    assert alert.runner_alert(tmp_path) == ("🟡 Hallie replay, nightly of 2026-12-04: could not check for orphaned ollama runners — "
                                            "2 processes listen on port 11434 (want exactly one ollama serve)")


def test_a_failing_runner_check_does_not_hide_the_verdict(tmp_path, monkeypatch, capsys):
    night(tmp_path, "20261115_020005", DOWN + "\n")
    monkeypatch.setattr(alert, "runner_alert", lambda logs: (_ for _ in ()).throw(RuntimeError("boom")))
    assert alert.main(["--logs", str(tmp_path)]) == 0
    out = capsys.readouterr().out.splitlines()
    assert out[0].startswith("🔴 Hallie replay, nightly of 2026-11-15") and out[1] == "🟡 Hallie replay runner check unavailable: boom"


# Review of 9c0312b2b (GH #554): a runner that was signalled and then could not be looked at is neither
# "still alive" nor "not killed". Its line has its own prefix; the banner must still be red for it.
UNKNOWN_LINE = ('hallie replay: WARNING — runner state NOT KNOWN after the unload (a signal was sent, then the check failed; '
                'whether it exited was not seen): [{"pid":501,"killed":false,"signal":"TERM"}]')


def test_a_runner_whose_state_is_not_known_is_red_and_is_not_called_alive_or_not_killed(tmp_path):
    night(tmp_path, "20261207_020006", UNKNOWN_LINE + "\n" + OK + "\n")
    line = alert.runner_alert(tmp_path)
    assert line.startswith("🔴 Hallie replay, nightly of 2026-12-07: "), line
    assert "not known" in line and "still alive" not in line and "was not killed" not in line, line


def test_the_not_known_line_outranks_a_kill_and_a_not_checked(tmp_path):
    night(tmp_path, "20261207_020006", KILLED_LINE + "\n" + UNKNOWN_LINE + "\n"
          "hallie replay: WARNING — orphaned runners NOT CHECKED: x\n" + OK + "\n")
    line = alert.runner_alert(tmp_path)
    assert line.startswith("🔴") and "not known" in line and "still alive" not in line, line


def test_alive_and_not_known_together_say_both_and_each_word_is_true(tmp_path):
    night(tmp_path, "20261207_020006", ALIVE_LINE + "\n" + UNKNOWN_LINE + "\n" + OK + "\n")
    line = alert.runner_alert(tmp_path)
    assert line.startswith("🔴 Hallie replay, nightly of 2026-12-07: an ollama runner is still alive after the unload"), line
    assert "not known" in line
    night(tmp_path, "20261208_020006", ALIVE_LINE + "\n" + OK + "\n")           # alive alone: the old words, unchanged
    alone = alert.runner_alert(tmp_path)
    assert alone.startswith("🔴 Hallie replay, nightly of 2026-12-08: an ollama runner is still alive") and "not known" not in alone


def test_the_banner_reads_the_lines_the_check_really_prints(tmp_path):
    """Truth, end to end on fakes: the prefixes are the ones ollama_orphans.report writes, not a copy."""
    import ollama_orphans as oo
    rows = [{"pid": 1, "comm": "ollama", "rss_gb": 1.0, "stat": "S", "killed": False, "note": "survived TERM and KILL (stuck exiting?)"}]
    unknown = [{"pid": 2, "comm": "ollama", "rss_gb": 1.0, "stat": "S", "killed": False, "signal": "TERM", "outcome": "unknown",
                "note": "after TERM: the check failed: ps timed out; whether it exited is not known"}]
    for stamp, body, want, never in (("20261207_020006", rows, "still alive", "not known"),
                                     ("20261208_020006", unknown, "not known", "still alive")):
        text = "\n".join(oo.report("http://127.0.0.1:11434", "m", {"status": "left", "reason": "", "rows": body}))
        night(tmp_path, stamp, text + "\n" + OK + "\n")
        line = alert.runner_alert(tmp_path)
        assert line.startswith("🔴") and want in line and never not in line, line


def test_the_banner_keys_on_the_same_two_prefixes_the_check_prints():
    import ollama_orphans as oo
    assert alert.ALIVE == oo.ALIVE_LINE and alert.UNKNOWN == oo.UNKNOWN_LINE
    assert ALIVE_LINE.startswith(oo.ALIVE_LINE) and UNKNOWN_LINE.startswith(oo.UNKNOWN_LINE)
    assert not oo.UNKNOWN_LINE.startswith(alert.NOT_CHECKED) and not oo.ALIVE_LINE.startswith(oo.UNKNOWN_LINE)
