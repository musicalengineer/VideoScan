# Sensor-lane build-log fixtures (GH #553)

Trimmed REAL logs, taken 2026-12-04 on Xcode 27 / Swift 6.4.2, for the compile-evidence parsers
(`scripts/warning_ratchet.py` `compiled_files`, `swiftpm_compile_counts`; `scripts/sensor_lane.py`
`not_compiled`). `@REPO@` stands for the checkout's absolute path; the tests put their own in.

- `xcodebuild_incremental_one_file.log` — the lane's app half after one test file was touched (its warning included).
- `xcodebuild_cold_batches.log` — SwiftCompile lines of a cold build: several files on one line, per target.
- `swiftbuild_v_incremental_one_file.log` — `swift build --build-tests -v` after one Core test file was touched.
- `swiftbuild_v_cold_module.log` — the same after the test module's build products were deleted: still one
  `Compile X.swift` line per file; only the `Compiling a.swift, b.swift, …` progress lines are batched.
