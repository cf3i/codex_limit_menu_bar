import Foundation
import XCTest

@testable import CodexLimitMenuBar

final class GeminiUsageClientTests: XCTestCase {
  func testDecodesActualAntigravityUsageShapeAndIgnoresEpochReset() throws {
    let data = Data(#"""
      {
        "conversation_id": "",
        "status": "SUCCESS",
        "duration_seconds": 0,
        "num_turns": 0,
        "command": {
          "name": "usage",
          "data": {
            "groups": [
              {
                "name": "Gemini Models",
                "buckets": [
                  {
                    "id": "gemini-weekly",
                    "name": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remaining_fraction": 0.9886513352394104,
                    "reset_time": "2026-12-08T10:22:53Z"
                  },
                  {
                    "id": "gemini-5h",
                    "name": "Five Hour Limit Remaining",
                    "window": "5h",
                    "remaining_fraction": 0.9846051335334778,
                    "reset_time": "2026-12-01T15:22:53Z"
                  }
                ]
              },
              {
                "name": "Claude and GPT models",
                "buckets": [
                  {
                    "id": "3p-weekly",
                    "name": "Weekly Limit Remaining",
                    "window": "weekly",
                    "remaining_fraction": 1,
                    "reset_time": "1970-01-01T00:00:00Z"
                  },
                  {
                    "id": "3p-5h",
                    "name": "Five Hour Limit Remaining",
                    "window": "5h",
                    "remaining_fraction": 1,
                    "reset_time": "1970-01-01T00:00:00Z"
                  }
                ]
              }
            ]
          }
        }
      }
      """#.utf8)

    let snapshot = try GeminiUsageClient.decodeResponse(data)
    XCTAssertEqual(try XCTUnwrap(snapshot.geminiFiveHourRemainingPercent), 98.46051335334778, accuracy: 0.001)
    XCTAssertEqual(try XCTUnwrap(snapshot.geminiWeeklyRemainingPercent), 98.86513352394104, accuracy: 0.001)
    XCTAssertEqual(try XCTUnwrap(snapshot.geminiMenuBarRemainingPercent), 98.46051335334778, accuracy: 0.001)
    XCTAssertEqual(snapshot.windows.count, 4)
    XCTAssertEqual(snapshot.windows.map(\.title), [
      "5-hour limit", "Weekly limit", "5-hour limit", "Weekly limit",
    ])
    XCTAssertEqual(snapshot.windows[0].bucketName, "Gemini")
    XCTAssertEqual(snapshot.windows[2].bucketName, "Claude and GPT models")
    XCTAssertNotNil(snapshot.windows[0].window.resetDate)
    XCTAssertNotNil(snapshot.windows[1].window.resetDate)
    XCTAssertNil(snapshot.windows[2].window.resetDate)
    XCTAssertNil(snapshot.windows[3].window.resetDate)
  }

  func testWeeklyOnlyGeminiPlanFallsBackToWeeklyInMenuBar() throws {
    let data = Data(#"""
      {
        "status": "SUCCESS",
        "command": {
          "name": "usage",
          "data": {
            "groups": [
              {
                "name": "Gemini Models",
                "buckets": [
                  {
                    "id": "gemini-weekly",
                    "window": "weekly",
                    "remaining_fraction": 0.75,
                    "reset_time": "2026-12-08T10:22:53.500Z"
                  }
                ]
              }
            ]
          }
        }
      }
      """#.utf8)

    let snapshot = try GeminiUsageClient.decodeResponse(data)
    XCTAssertNil(snapshot.geminiFiveHourRemainingPercent)
    XCTAssertEqual(snapshot.geminiWeeklyRemainingPercent, 75)
    XCTAssertEqual(snapshot.geminiMenuBarRemainingPercent, 75)
    XCTAssertEqual(snapshot.windows.map(\.title), ["Weekly limit"])
    XCTAssertNotNil(snapshot.windows.first?.window.resetDate)
  }

  func testClampsRemainingFraction() throws {
    for (fraction, expected) in [(-0.2, 0.0), (1.4, 100.0)] {
      let json = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":\(fraction)}]}]}}}
        """
      let snapshot = try GeminiUsageClient.decodeResponse(Data(json.utf8))
      XCTAssertEqual(snapshot.geminiFiveHourRemainingPercent, expected)
    }
  }

  func testRejectsErrorsEmptyAndMalformedUsage() {
    let cases: [(String, GeminiUsageClientError)] = [
      (#"{"status":"ERROR","command":{"name":"usage","data":{"groups":[]}}}"#, .usageUnavailable),
      (#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#, .noRateLimits),
      (#"{"status":"SUCCESS","command":{"name":"other","data":{"groups":[]}}}"#, .invalidResponse),
      (#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini","buckets":[{"window":"5h","remaining_fraction":0.5,"reset_time":"bad-date"}]}]}}}"#, .invalidResponse),
      ("not JSON", .invalidResponse),
    ]
    for (json, expected) in cases {
      XCTAssertThrowsError(try GeminiUsageClient.decodeResponse(Data(json.utf8))) {
        XCTAssertEqual($0 as? GeminiUsageClientError, expected)
      }
    }
  }

  func testConcurrentRefreshesShareCLIAndNextRefreshStartsAgain() async throws {
    let reader = CountingGeminiReader()
    let client = GeminiUsageClient(reader: { try await reader.read() })
    try await withThrowingTaskGroup(of: UsageSnapshot.self) { group in
      for _ in 0..<8 { group.addTask { try await client.fetchRateLimits() } }
      for try await snapshot in group {
        XCTAssertEqual(snapshot.geminiFiveHourRemainingPercent, 92)
      }
    }
    let firstCalls = await reader.calls
    XCTAssertEqual(firstCalls, 1)
    _ = try await client.fetchRateLimits()
    let secondCalls = await reader.calls
    XCTAssertEqual(secondCalls, 2)
  }

  func testFailedCLIRequestCanRetryOnNextRefresh() async throws {
    let reader = CountingGeminiReader(failFirst: true)
    let client = GeminiUsageClient(reader: { try await reader.read() })
    do {
      _ = try await client.fetchRateLimits()
      XCTFail("Expected CLI failure")
    } catch {
      XCTAssertEqual(error as? GeminiUsageClientError, .cliFailed)
    }
    let snapshot = try await client.fetchRateLimits()
    XCTAssertEqual(snapshot.geminiFiveHourRemainingPercent, 92)
    let calls = await reader.calls
    XCTAssertEqual(calls, 2)
  }

  func testLiveGeminiRateLimitsWhenEnabled() async throws {
    guard ProcessInfo.processInfo.environment["GEMINI_LIMIT_LIVE_TEST"] == "1" else {
      throw XCTSkip("Set GEMINI_LIMIT_LIVE_TEST=1 to query the signed-in Antigravity/Gemini account.")
    }
    let client = GeminiUsageClient()
    let snapshot = try await client.fetchRateLimits()
    XCTAssertFalse(snapshot.windows.isEmpty)
    XCTAssertNotNil(snapshot.geminiMenuBarRemainingPercent)
    print("Gemini remaining: \(snapshot.geminiMenuBarRemainingPercent ?? -1)%")
  }
}

private actor CountingGeminiReader {
  private(set) var calls = 0
  let failFirst: Bool
  init(failFirst: Bool = false) { self.failFirst = failFirst }

  func read() async throws -> UsageSnapshot {
    calls += 1
    if failFirst && calls == 1 { throw GeminiUsageClientError.cliFailed }
    try await Task.sleep(nanoseconds: 100_000_000)
    let json = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.92}]}]}}}"#
    return try GeminiUsageClient.decodeResponse(Data(json.utf8))
  }
}
