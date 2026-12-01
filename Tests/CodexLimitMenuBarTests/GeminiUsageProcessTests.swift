import Darwin
import Foundation
import XCTest

@testable import CodexLimitMenuBar

final class GeminiUsageProcessTests: XCTestCase {
  private func fixture(_ body: (URL) -> String, test: (URL, URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("gemini-process-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("agy")
    try ("#!/bin/sh\n" + body(directory)).write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    try test(directory, executable)
  }

  func testHelperRunsUsageInIsolatedTempDirAndLocatesBinary() throws {
    try fixture({ dir in
      """
      printf '%s\\n' "$@" > '\(dir.path)/arguments'
      pwd > '\(dir.path)/cwd'
      echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.91},{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.84}]}]}}}'
      """
    }) { dir, executable in
      let snapshot = try GeminiUsageProcess.run(executable: executable, timeout: 5)
      XCTAssertEqual(snapshot.geminiFiveHourRemainingPercent, 91)
      XCTAssertEqual(snapshot.geminiWeeklyRemainingPercent, 84)
      let args = try String(contentsOf: dir.appendingPathComponent("arguments"), encoding: .utf8)
      XCTAssertEqual(args, GeminiUsageProcess.arguments.joined(separator: "\n") + "\n")
      let cwd = try String(contentsOf: dir.appendingPathComponent("cwd"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      XCTAssertFalse(FileManager.default.fileExists(atPath: cwd))
      XCTAssertEqual(GeminiUsageProcess.locate(environment: ["PATH": dir.path]), executable)
    }
  }

  func testTimeoutKillsUnresponsiveHelper() throws {
    try fixture({ dir in
      """
      trap '' TERM
      printf '%s' "$$" > '\(dir.path)/pid'
      while :; do :; done
      """
    }) { dir, executable in
      let start = Date()
      XCTAssertThrowsError(try GeminiUsageProcess.run(executable: executable, timeout: 2)) {
        XCTAssertEqual($0 as? GeminiUsageClientError, .cliTimedOut)
      }
      XCTAssertLessThan(Date().timeIntervalSince(start), 6)
      let pid = try XCTUnwrap(
        Int32(String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8))
      )
      XCTAssertEqual(kill(pid, 0), -1)
      XCTAssertEqual(errno, ESRCH)
    }
  }

  func testNonZeroExitIsSanitizedAndDoesNotExposeStderr() throws {
    try fixture({ _ in "echo 'private oauth token' >&2\nexit 1\n" }) { _, executable in
      XCTAssertThrowsError(try GeminiUsageProcess.run(executable: executable, timeout: 5)) {
        XCTAssertEqual($0 as? GeminiUsageClientError, .cliFailed)
        XCTAssertFalse($0.localizedDescription.contains("private oauth token"))
      }
    }
  }

  func testEnvironmentPreservesHomeAndProxyWithoutLeakingUnrelatedVars() {
    let env = GeminiUsageProcess.environment(
      executable: URL(fileURLWithPath: "/test/agy"),
      inherited: [
        "HOME": "/Users/test",
        "HTTPS_PROXY": "http://localhost:8080",
        "GEMINI_API_KEY": "secret",
        "OPENAI_API_KEY": "secret",
      ]
    )
    XCTAssertEqual(env["HOME"], "/Users/test")
    XCTAssertEqual(env["HTTPS_PROXY"], "http://localhost:8080")
    XCTAssertNil(env["GEMINI_API_KEY"])
    XCTAssertNil(env["OPENAI_API_KEY"])
  }
}
