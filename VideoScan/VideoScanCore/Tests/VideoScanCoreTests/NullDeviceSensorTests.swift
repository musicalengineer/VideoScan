// NullDeviceSensorTests.swift — SENSOR: `FileHandle.nullDevice` is only ever
// a child process's stdin, stdout or stderr; nothing writes to it.
//
// Why (2026-11-30, IssuesStructureProbeTests "the summary line counts
// FAILED…" red on the M4 and ~1 run in 6 locally): Foundation's Swift
// `FileHandle.write(contentsOf:)` asks `_NSFileHandleIsClosed(self)`, which
// reads a flag at byte offset 0x64 of the object — an NSConcreteFileHandle
// ivar (instance size 104). `FileHandle.nullDevice` is an NSNullFileHandle:
// instance size 8, a 16-byte allocation. The check reads a NEIGHBOURING heap
// block, so whether the null device "is closed" depends on what was
// allocated beside it — after a Process had run in the same test binary,
// "Can not write to FileHandle after it's closed." (NSCocoaErrorDomain 512).
// Measured with lldb on macOS 27.2.1 (disassembly of _NSFileHandleIsClosed:
// `ldarh w8, [x0, #0x64]; ubfx w0, w8, #2, #1`). Handing nullDevice to a
// Process is safe (the task reads no such flag); writing to it from Swift
// is not. A writer owns a real handle (`FileHandle(forWritingAtPath:
// "/dev/null")`) and closes it.
//
// Reads the repo's own Swift sources: app, background, Core, and all tests
// (the hazard is in whatever process runs the line).

import Foundation
import Testing

@Suite("SENSOR — FileHandle.nullDevice is only a child's stdio, never written to")
struct NullDeviceSensorTests {

    /// …/VideoScan/VideoScanCore/Tests/VideoScanCoreTests/<this file> → the repo's VideoScan/ folder.
    static var roots: [URL] {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return ["VideoScan", "VideoScanBackground", "VideoScanCore/Sources", "VideoScanCore/Tests",
                "VideoScanTests", "VideoScanUITests"].map { url.appendingPathComponent($0) }
    }

    /// The rule over one file's text (pure, so the table below can feed it):
    /// every code line that names `FileHandle.nullDevice` assigns it to a
    /// process's standardInput, standardOutput or standardError.
    static func offenders(_ name: String, _ text: String) -> [String] {
        let stdio = /\.standard(Input|Output|Error)\s*=\s*FileHandle\.nullDevice\s*$/
        var out: [String] = []
        for (i, line) in text.components(separatedBy: "\n").enumerated() {
            let code = line.trimmingCharacters(in: .whitespaces)
            guard !code.hasPrefix("//"), code.contains("FileHandle.nullDevice") else { continue }
            if code.firstMatch(of: stdio) == nil { out.append("\(name):\(i + 1): \(code)") }
        }
        return out
    }

    @Test("every use of FileHandle.nullDevice in the repo is a child process's stdio slot")
    func onlyStdio() throws {
        var files = 0
        var found: [String] = []
        for root in Self.roots {
            guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in walk where file.pathExtension == "swift" && file.lastPathComponent != "NullDeviceSensorTests.swift" {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                files += 1
                found += Self.offenders(root.lastPathComponent + "/" + file.lastPathComponent, text)
            }
        }
        #expect(files > 1_000, "the scan read the sources (\(files) files)")
        #expect(found.isEmpty, "FileHandle.nullDevice used as something to write to:\n\(found.joined(separator: "\n"))")
    }

    @Test("the rule itself: stdio slots pass; a handle given to a writer, or written to, is caught")
    func rule() {
        #expect(Self.offenders("a", "p.standardInput = FileHandle.nullDevice").isEmpty)
        #expect(Self.offenders("a", "    proc.standardError = FileHandle.nullDevice").isEmpty)
        #expect(Self.offenders("a", "// Tally(handle: FileHandle.nullDevice) is what went wrong").isEmpty)
        #expect(Self.offenders("a", "let tally = Driver.Tally(handle: FileHandle.nullDevice)").count == 1)
        #expect(Self.offenders("a", "try FileHandle.nullDevice.write(contentsOf: d)").count == 1)
        #expect(Self.offenders("a", "let sink = FileHandle.nullDevice").count == 1)
        #expect(Self.offenders("a", "p.standardOutput = FileHandle.nullDevice; try FileHandle.nullDevice.write(contentsOf: d)").count == 1)
    }
}
