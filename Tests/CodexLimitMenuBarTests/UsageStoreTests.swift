import Foundation
import XCTest

@testable import CodexLimitMenuBar

private actor MockCodexClient: CodexUsageFetching {
  var result: Result<UsageSnapshot, Error>
  private(set) var calls = 0
  init(_ result: Result<UsageSnapshot, Error>) { self.result = result }
  func setResult(_ result: Result<UsageSnapshot, Error>) { self.result = result }
  func fetchRateLimits(executableURL: URL) async throws -> UsageSnapshot {
    calls += 1
    return try result.get()
  }
}

private actor MockClaudeClient: ClaudeUsageFetching {
  var result: Result<UsageSnapshot, Error>
  private(set) var calls = 0
  init(_ result: Result<UsageSnapshot, Error>) { self.result = result }
  func setResult(_ result: Result<UsageSnapshot, Error>) { self.result = result }
  func fetchRateLimits() async throws -> UsageSnapshot {
    calls += 1
    return try result.get()
  }
}

private actor MockGeminiClient: GeminiUsageFetching {
  var result: Result<UsageSnapshot, Error>
  private(set) var calls = 0
  init(_ result: Result<UsageSnapshot, Error>) { self.result = result }
  func setResult(_ result: Result<UsageSnapshot, Error>) { self.result = result }
  func fetchRateLimits() async throws -> UsageSnapshot {
    calls += 1
    return try result.get()
  }
}

private actor SuspendedCodexClient: CodexUsageFetching {
  private var pending: CheckedContinuation<UsageSnapshot, Error>?
  private var waiter: CheckedContinuation<Void, Never>?
  func fetchRateLimits(executableURL: URL) async throws -> UsageSnapshot {
    try await withCheckedThrowingContinuation { continuation in
      pending = continuation
      waiter?.resume()
      waiter = nil
    }
  }
  func waitUntilRequested() async {
    if pending != nil { return }
    await withCheckedContinuation { waiter = $0 }
  }
  func finish(_ snapshot: UsageSnapshot) { pending?.resume(returning: snapshot); pending = nil }
}

@MainActor
final class UsageStoreTests: XCTestCase {
  private var defaults: UserDefaults!
  private var suite: String!
  private var clock = Date(timeIntervalSince1970: 1_791_072_000)

  override func setUp() {
    super.setUp()
    suite = "CodexLimitMenuBarTests.\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suite)!
    defaults.set("/usr/bin/true", forKey: CodexLocator.userDefaultsKey)
    clock = Date(timeIntervalSince1970: 1_791_072_000)
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suite)
    defaults = nil
    super.tearDown()
  }

  private func snapshot(_ provider: String, used: Double) -> UsageSnapshot {
    UsageSnapshot(fetchedAt: clock, buckets: [CodexRateLimitBucket(
      limitId: provider,
      primary: (provider == "claude" || provider == "gemini")
        ? CodexRateLimitWindow(usedPercent: used, windowDurationMins: 300, resetsAt: nil) : nil,
      secondary: CodexRateLimitWindow(
        usedPercent: (provider == "claude" || provider == "gemini") ? 65 : used,
        windowDurationMins: 10_080, resetsAt: nil
      )
    )])
  }

  private func store(
    codex: any CodexUsageFetching,
    claude: any ClaudeUsageFetching,
    gemini: (any GeminiUsageFetching)? = nil
  ) -> UsageStore {
    UsageStore(
      client: codex,
      claudeClient: claude,
      geminiClient: gemini ?? MockGeminiClient(.success(snapshot("gemini", used: 8))),
      locator: CodexLocator(userDefaults: defaults),
      defaults: defaults,
      startAutomatically: false,
      now: { self.clock }
    )
  }

  func testMenuUsesCodexWeeklyClaudeFiveHourAndGeminiFiveHourWithIndependentCaches() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 61)))
    let claude = MockClaudeClient(.success(snapshot("claude", used: 19)))
    let gemini = MockGeminiClient(.success(snapshot("gemini", used: 8)))
    let usage = store(codex: codex, claude: claude, gemini: gemini)
    XCTAssertEqual(usage.menuBarText, "-- | -- | --")
    await usage.refresh()
    XCTAssertEqual(usage.menuBarText, "39% | 81% | 92%")
    XCTAssertEqual(usage.claudeSnapshot?.claudeWeeklyRemainingPercent, 35)
    XCTAssertEqual(usage.geminiSnapshot?.geminiWeeklyRemainingPercent, 35)
    XCTAssertTrue(usage.menuBarHelp.contains("Codex weekly remaining"))
    XCTAssertTrue(usage.menuBarHelp.contains("Claude 5-hour remaining"))
    XCTAssertTrue(usage.menuBarHelp.contains("Gemini 5-hour remaining"))
    XCTAssertFalse(usage.codexShowsLastKnownData)
    XCTAssertFalse(usage.claudeShowsLastKnownData)
    XCTAssertFalse(usage.geminiShowsLastKnownData)
    let restored = store(codex: codex, claude: claude, gemini: gemini)
    XCTAssertEqual(restored.menuBarText, "39% | 81% | 92%")
    XCTAssertTrue(restored.codexShowsLastKnownData)
    XCTAssertTrue(restored.claudeShowsLastKnownData)
    XCTAssertTrue(restored.geminiShowsLastKnownData)
    XCTAssertTrue(restored.menuBarHelp.contains("last known"))
  }

  func testVisibilityTogglesUpdateMenuBarHeadersHelpAndPersist() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 61)))
    let claude = MockClaudeClient(.success(snapshot("claude", used: 19)))
    let gemini = MockGeminiClient(.success(snapshot("gemini", used: 8)))
    let usage = store(codex: codex, claude: claude, gemini: gemini)
    await usage.refresh()

    // All three
    XCTAssertEqual(usage.menuBarText, "39% | 81% | 92%")
    XCTAssertEqual(usage.headerTitle, "Codex · Claude · Gemini")

    // Codex + Gemini
    usage.setProviderVisible(.claude, false)
    XCTAssertEqual(usage.menuBarText, "39% | 92%")
    XCTAssertEqual(usage.headerTitle, "Codex & Gemini")
    XCTAssertFalse(usage.menuBarHelp.contains("Claude"))
    XCTAssertTrue(usage.menuBarHelp.contains("Codex"))
    XCTAssertTrue(usage.menuBarHelp.contains("Gemini"))

    // Only Gemini
    usage.setProviderVisible(.codex, false)
    XCTAssertEqual(usage.menuBarText, "92%")
    XCTAssertEqual(usage.headerTitle, "Gemini")
    XCTAssertFalse(usage.canDisableProvider(.gemini))

    // Attempt to hide last remaining provider is ignored
    usage.setProviderVisible(.gemini, false)
    XCTAssertEqual(usage.orderedVisibleProviders, [.gemini])
    XCTAssertEqual(usage.menuBarText, "92%")

    // Persisted across restart
    let restored = store(codex: codex, claude: claude, gemini: gemini)
    XCTAssertEqual(restored.orderedVisibleProviders, [.gemini])
    XCTAssertEqual(restored.menuBarText, "92%")

    // Switch to only Codex
    restored.setProviderVisible(.codex, true)
    restored.setProviderVisible(.gemini, false)
    XCTAssertEqual(restored.orderedVisibleProviders, [.codex])
    XCTAssertEqual(restored.menuBarText, "39%")

    // Switch to only Claude
    restored.setProviderVisible(.claude, true)
    restored.setProviderVisible(.codex, false)
    XCTAssertEqual(restored.orderedVisibleProviders, [.claude])
    XCTAssertEqual(restored.menuBarText, "81%")
  }

  func testHiddenProviderIsSkippedDuringRefreshAndErrorsDoNotAffectSymbol() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 10)))
    let claude = MockClaudeClient(.failure(ClaudeUsageClientError.cliFailed))
    let gemini = MockGeminiClient(.success(snapshot("gemini", used: 15)))
    let usage = store(codex: codex, claude: claude, gemini: gemini)

    usage.setProviderVisible(.claude, false)
    await usage.refresh()

    let claudeCalls = await claude.calls
    let codexCalls = await codex.calls
    let geminiCalls = await gemini.calls
    XCTAssertEqual(claudeCalls, 0)
    XCTAssertEqual(codexCalls, 1)
    XCTAssertEqual(geminiCalls, 1)
    XCTAssertEqual(usage.menuBarText, "90% | 85%")
    XCTAssertEqual(usage.menuBarSymbol, "gauge.with.dots.needle.67percent")

    // Re-enabling Claude and refreshing triggers warning only while Claude is visible
    usage.setProviderVisible(.claude, true)
    await usage.refreshClaude()
    XCTAssertEqual(usage.menuBarSymbol, "exclamationmark.triangle")
    usage.setProviderVisible(.claude, false)
    XCTAssertEqual(usage.menuBarSymbol, "gauge.with.dots.needle.67percent")
  }

  func testMissingClaudeFiveHourDoesNotSubstituteWeekly() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 61)))
    let weeklyOnly = UsageSnapshot(fetchedAt: clock, buckets: [CodexRateLimitBucket(
      limitId: "claude",
      secondary: CodexRateLimitWindow(usedPercent: 19, windowDurationMins: 10_080, resetsAt: nil)
    )])
    let claude = MockClaudeClient(.success(weeklyOnly))
    let usage = store(codex: codex, claude: claude)
    await usage.refresh()
    XCTAssertEqual(usage.menuBarText, "39% | -- | 92%")
    XCTAssertEqual(usage.claudeSnapshot?.claudeWeeklyRemainingPercent, 81)
  }

  func testClaudeLoginFailureDoesNotBlockCodexAndRecovers() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 61)))
    let claude = MockClaudeClient(.failure(ClaudeUsageClientError.noRateLimits))
    let usage = store(codex: codex, claude: claude)
    await usage.refresh()
    XCTAssertEqual(usage.menuBarText, "39% | -- | 92%")
    XCTAssertNil(usage.errorMessage)
    XCTAssertNotNil(usage.claudeErrorMessage)
    await claude.setResult(.success(snapshot("claude", used: 19)))
    clock = clock.addingTimeInterval(300)
    await usage.refreshClaude()
    XCTAssertEqual(usage.menuBarText, "39% | 81% | 92%")
    XCTAssertNil(usage.claudeErrorMessage)
  }

  func testCodexFailureKeepsItsCacheWhileOthersUpdate() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 61)))
    let claude = MockClaudeClient(.success(snapshot("claude", used: 19)))
    let gemini = MockGeminiClient(.success(snapshot("gemini", used: 8)))
    let usage = store(codex: codex, claude: claude, gemini: gemini)
    await usage.refresh()
    await codex.setResult(.failure(AppServerClientError.requestTimedOut))
    await claude.setResult(.success(snapshot("claude", used: 30)))
    await gemini.setResult(.success(snapshot("gemini", used: 12)))
    await usage.refresh()
    XCTAssertEqual(usage.menuBarText, "39% | 70% | 88%")
    XCTAssertTrue(usage.codexShowsLastKnownData)
    XCTAssertFalse(usage.claudeShowsLastKnownData)
    XCTAssertFalse(usage.geminiShowsLastKnownData)
    XCTAssertNotNil(usage.errorMessage)
    XCTAssertNil(usage.claudeErrorMessage)
    XCTAssertNil(usage.geminiErrorMessage)
  }

  func testClaudeFailureKeepsItsCacheWhileCodexUpdates() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 61)))
    let claude = MockClaudeClient(.success(snapshot("claude", used: 19)))
    let usage = store(codex: codex, claude: claude)
    await usage.refresh()
    await codex.setResult(.success(snapshot("codex", used: 70)))
    await claude.setResult(.failure(ClaudeUsageClientError.usageUnavailable))
    await usage.refresh()
    XCTAssertEqual(usage.menuBarText, "30% | 81% | 92%")
    XCTAssertFalse(usage.codexShowsLastKnownData)
    XCTAssertTrue(usage.claudeShowsLastKnownData)
    XCTAssertEqual(usage.menuBarSymbol, "exclamationmark.triangle")
  }

  func testGeminiFailureKeepsCacheAndBacksOffWithoutBlockingOthers() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 61)))
    let claude = MockClaudeClient(.success(snapshot("claude", used: 19)))
    let gemini = MockGeminiClient(.success(snapshot("gemini", used: 8)))
    let usage = store(codex: codex, claude: claude, gemini: gemini)
    await usage.refresh()
    await gemini.setResult(.failure(GeminiUsageClientError.usageUnavailable))
    await usage.refreshGemini()
    XCTAssertEqual(usage.menuBarText, "39% | 81% | 92%")
    XCTAssertTrue(usage.geminiShowsLastKnownData)
    XCTAssertEqual(usage.geminiNextRetryAt, clock.addingTimeInterval(300))
    await usage.refresh()
    let calls = await gemini.calls
    XCTAssertEqual(calls, 2)
    clock = clock.addingTimeInterval(300)
    await gemini.setResult(.success(snapshot("gemini", used: 15)))
    await usage.refreshGemini()
    XCTAssertEqual(usage.geminiMenuBarText, "85%")
    XCTAssertNil(usage.geminiNextRetryAt)
    XCTAssertNil(usage.geminiErrorMessage)
  }

  func testClaudeRefreshCompletesWhileCodexIsStillWaiting() async {
    let codex = SuspendedCodexClient()
    let claude = MockClaudeClient(.success(snapshot("claude", used: 19)))
    let usage = store(codex: codex, claude: claude)
    let request = Task { await usage.refreshCodex() }
    await codex.waitUntilRequested()
    await usage.refreshClaude()
    XCTAssertEqual(usage.menuBarText, "… | 81% | --")
    XCTAssertTrue(usage.isCodexRefreshing)
    XCTAssertFalse(usage.isClaudeRefreshing)
    await codex.finish(snapshot("codex", used: 61))
    await request.value
    XCTAssertEqual(usage.menuBarText, "39% | 81% | --")
  }

  func testUnavailableUsageBlocksManualRequestsAndBacksOff() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 61)))
    let claude = MockClaudeClient(.failure(ClaudeUsageClientError.usageUnavailable))
    let usage = store(codex: codex, claude: claude)
    await usage.refresh()
    XCTAssertEqual(usage.claudeNextRetryAt, clock.addingTimeInterval(300))
    await usage.refresh()
    await usage.refreshIfStale()
    let initialCalls = await claude.calls
    XCTAssertEqual(initialCalls, 1)
    XCTAssertEqual(usage.codexMenuBarText, "39%")
    clock = clock.addingTimeInterval(300)
    await claude.setResult(.failure(ClaudeUsageClientError.usageUnavailable))
    await usage.refreshClaude()
    XCTAssertEqual(usage.claudeNextRetryAt, clock.addingTimeInterval(600))
    clock = clock.addingTimeInterval(600)
    await claude.setResult(.success(snapshot("claude", used: 19)))
    await usage.refreshClaude()
    XCTAssertNil(usage.claudeNextRetryAt)
    XCTAssertNil(usage.claudeErrorMessage)
  }

  func testRenewalFailureKeepsCacheAndCoolsDownWithoutBlockingCodex() async {
    let codex = MockCodexClient(.success(snapshot("codex", used: 61)))
    let claude = MockClaudeClient(.success(snapshot("claude", used: 19)))
    let usage = store(codex: codex, claude: claude)
    await usage.refresh()
    await claude.setResult(.failure(ClaudeUsageClientError.cliTimedOut))
    await usage.refreshClaude()
    XCTAssertEqual(usage.menuBarText, "39% | 81% | 92%")
    XCTAssertTrue(usage.claudeShowsLastKnownData)
    XCTAssertEqual(usage.claudeNextRetryAt, clock.addingTimeInterval(300))
    await usage.refresh()
    let calls = await claude.calls
    XCTAssertEqual(calls, 2)
    XCTAssertNil(usage.errorMessage)
    clock = clock.addingTimeInterval(300)
    await claude.setResult(.success(snapshot("claude", used: 30)))
    await usage.refreshClaude()
    XCTAssertEqual(usage.claudeMenuBarText, "70%")
    XCTAssertNil(usage.claudeNextRetryAt)
    XCTAssertNil(usage.claudeErrorMessage)
  }
}
