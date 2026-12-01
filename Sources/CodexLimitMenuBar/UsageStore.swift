import AppKit
import Combine
import Foundation
import ServiceManagement

enum UsageProvider: String, CaseIterable, Identifiable, Codable, Sendable {
  case codex
  case claude
  case gemini

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .codex: return "Codex"
    case .claude: return "Claude"
    case .gemini: return "Gemini"
    }
  }
}

@MainActor
final class UsageStore: ObservableObject {
  enum RefreshState: Equatable {
    case idle
    case refreshing
    case failed(String)
  }

  @Published private(set) var snapshot: UsageSnapshot?
  @Published private(set) var refreshState: RefreshState = .idle
  @Published private(set) var claudeSnapshot: UsageSnapshot?
  @Published private(set) var claudeRefreshState: RefreshState = .idle
  @Published private(set) var claudeNextRetryAt: Date?
  @Published private(set) var geminiSnapshot: UsageSnapshot?
  @Published private(set) var geminiRefreshState: RefreshState = .idle
  @Published private(set) var geminiNextRetryAt: Date?
  @Published private(set) var visibleProviders: Set<UsageProvider>
  @Published private(set) var codexExecutableURL: URL?
  @Published private(set) var launchAtLoginEnabled = false
  @Published private(set) var launchAtLoginError: String?

  static let visibleProvidersKey = "visibleProviders"
  private static let cacheKey = "cachedUsageSnapshot"
  private static let claudeCacheKey = "cachedClaudeUsageSnapshot"
  private static let geminiCacheKey = "cachedGeminiUsageSnapshot"
  private static let refreshInterval: TimeInterval = 5 * 60
  private static let staleAfter: TimeInterval = 60

  private let client: any CodexUsageFetching
  private let claudeClient: any ClaudeUsageFetching
  private let geminiClient: any GeminiUsageFetching
  private let locator: CodexLocator
  private let defaults: UserDefaults
  private let now: () -> Date
  private var claudeFailures = 0
  private var geminiFailures = 0
  private var codexLoadedThisSession = false
  private var claudeLoadedThisSession = false
  private var geminiLoadedThisSession = false
  private var refreshTimer: Timer?
  private var wakeObserver: NSObjectProtocol?

  init(
    client: any CodexUsageFetching = AppServerClient(),
    claudeClient: any ClaudeUsageFetching = ClaudeUsageClient.shared,
    geminiClient: any GeminiUsageFetching = GeminiUsageClient.shared,
    locator: CodexLocator = CodexLocator(),
    defaults: UserDefaults = .standard,
    startAutomatically: Bool = true,
    now: @escaping () -> Date = Date.init
  ) {
    self.client = client
    self.claudeClient = claudeClient
    self.geminiClient = geminiClient
    self.locator = locator
    self.defaults = defaults
    self.now = now
    self.snapshot = Self.loadCachedSnapshot(key: Self.cacheKey, defaults: defaults)
    self.claudeSnapshot = Self.loadCachedSnapshot(key: Self.claudeCacheKey, defaults: defaults)
    self.geminiSnapshot = Self.loadCachedSnapshot(key: Self.geminiCacheKey, defaults: defaults)
    self.visibleProviders = Self.loadVisibleProviders(defaults: defaults)
    self.codexExecutableURL = locator.locate()
    self.launchAtLoginEnabled = SMAppService.mainApp.status == .enabled

    if startAutomatically {
      scheduleRefreshTimer()
      observeWakeFromSleep()

      Task { [weak self] in
        await self?.refresh()
      }
    }
  }

  deinit {
    refreshTimer?.invalidate()
    if let wakeObserver {
      NotificationCenter.default.removeObserver(wakeObserver)
    }
  }

  var orderedVisibleProviders: [UsageProvider] {
    UsageProvider.allCases.filter { visibleProviders.contains($0) }
  }

  func isProviderVisible(_ provider: UsageProvider) -> Bool {
    visibleProviders.contains(provider)
  }

  func canDisableProvider(_ provider: UsageProvider) -> Bool {
    !visibleProviders.contains(provider) || visibleProviders.count > 1
  }

  func setProviderVisible(_ provider: UsageProvider, _ visible: Bool) {
    if visible {
      guard !visibleProviders.contains(provider) else { return }
      visibleProviders.insert(provider)
    } else {
      guard visibleProviders.contains(provider), visibleProviders.count > 1 else { return }
      visibleProviders.remove(provider)
    }
    Self.saveVisibleProviders(visibleProviders, defaults: defaults)
  }

  var isRefreshing: Bool {
    (visibleProviders.contains(.codex) && isCodexRefreshing)
      || (visibleProviders.contains(.claude) && isClaudeRefreshing)
      || (visibleProviders.contains(.gemini) && isGeminiRefreshing)
  }

  var canRefreshVisible: Bool {
    (visibleProviders.contains(.codex) && !isCodexRefreshing)
      || (visibleProviders.contains(.claude) && canRefreshClaude)
      || (visibleProviders.contains(.gemini) && canRefreshGemini)
  }

  var isCodexRefreshing: Bool { refreshState == .refreshing }
  var isClaudeRefreshing: Bool { claudeRefreshState == .refreshing }
  var isGeminiRefreshing: Bool { geminiRefreshState == .refreshing }

  var canRefreshClaude: Bool {
    !isClaudeRefreshing && (claudeNextRetryAt.map { $0 <= now() } ?? true)
  }

  var canRefreshGemini: Bool {
    !isGeminiRefreshing && (geminiNextRetryAt.map { $0 <= now() } ?? true)
  }

  var errorMessage: String? {
    guard case .failed(let message) = refreshState else { return nil }
    return message
  }

  var claudeErrorMessage: String? {
    guard case .failed(let message) = claudeRefreshState else { return nil }
    return message
  }

  var geminiErrorMessage: String? {
    guard case .failed(let message) = geminiRefreshState else { return nil }
    return message
  }

  var codexShowsLastKnownData: Bool {
    snapshot != nil && (!codexLoadedThisSession || errorMessage != nil || isOld(snapshot))
  }

  var claudeShowsLastKnownData: Bool {
    claudeSnapshot != nil
      && (!claudeLoadedThisSession || claudeErrorMessage != nil || isOld(claudeSnapshot))
  }

  var geminiShowsLastKnownData: Bool {
    geminiSnapshot != nil
      && (!geminiLoadedThisSession || geminiErrorMessage != nil || isOld(geminiSnapshot))
  }

  var menuBarText: String {
    orderedVisibleProviders.map { provider in
      switch provider {
      case .codex: return codexMenuBarText
      case .claude: return claudeMenuBarText
      case .gemini: return geminiMenuBarText
      }
    }.joined(separator: " | ")
  }

  var codexMenuBarText: String {
    menuValue(snapshot?.weeklyRemainingPercent, refreshing: isCodexRefreshing)
  }

  var claudeMenuBarText: String {
    menuValue(claudeSnapshot?.claudeFiveHourRemainingPercent, refreshing: isClaudeRefreshing)
  }

  var geminiMenuBarText: String {
    menuValue(geminiSnapshot?.geminiMenuBarRemainingPercent, refreshing: isGeminiRefreshing)
  }

  private var geminiShowsWeeklyInMenuBar: Bool {
    geminiSnapshot?.geminiFiveHourRemainingPercent == nil
      && geminiSnapshot?.geminiWeeklyRemainingPercent != nil
  }

  var headerTitle: String {
    let names = orderedVisibleProviders.map(\.displayName)
    switch names.count {
    case 1: return names[0]
    case 2: return "\(names[0]) & \(names[1])"
    default: return names.joined(separator: " · ")
    }
  }

  var headerSubtitle: String {
    let parts = orderedVisibleProviders.map { provider -> String in
      switch provider {
      case .codex: return "Codex weekly"
      case .claude: return "Claude 5h"
      case .gemini: return geminiShowsWeeklyInMenuBar ? "Gemini weekly" : "Gemini 5h"
      }
    }
    return "\(parts.joined(separator: " · ")) remaining"
  }

  var menuBarHelp: String {
    var lines: [String] = []
    var errors: [String] = []

    for provider in orderedVisibleProviders {
      switch provider {
      case .codex:
        let note = codexShowsLastKnownData ? " (last known)" : ""
        lines.append("Codex weekly remaining: \(codexMenuBarText)\(note)")
        if let errorMessage { errors.append("Codex: \(errorMessage)") }
      case .claude:
        let note = claudeShowsLastKnownData ? " (last known)" : ""
        lines.append("Claude 5-hour remaining: \(claudeMenuBarText)\(note)")
        if let claudeErrorMessage { errors.append("Claude: \(claudeErrorMessage)") }
      case .gemini:
        let note = geminiShowsLastKnownData ? " (last known)" : ""
        let metric = geminiShowsWeeklyInMenuBar ? "Gemini weekly remaining" : "Gemini 5-hour remaining"
        lines.append("\(metric): \(geminiMenuBarText)\(note)")
        if let geminiErrorMessage { errors.append("Gemini: \(geminiErrorMessage)") }
      }
    }

    return (lines + errors).joined(separator: "\n")
  }

  var menuBarSymbol: String {
    let hasWarning = orderedVisibleProviders.contains { provider in
      switch provider {
      case .codex: return errorMessage != nil || codexShowsLastKnownData
      case .claude: return claudeErrorMessage != nil || claudeShowsLastKnownData
      case .gemini: return geminiErrorMessage != nil || geminiShowsLastKnownData
      }
    }
    if hasWarning {
      return "exclamationmark.triangle"
    }

    let percentages: [Double] = orderedVisibleProviders.compactMap { provider in
      switch provider {
      case .codex: return snapshot?.weeklyRemainingPercent
      case .claude: return claudeSnapshot?.claudeFiveHourRemainingPercent
      case .gemini: return geminiSnapshot?.geminiMenuBarRemainingPercent
      }
    }

    guard let percent = percentages.min() else {
      return "gauge.with.dots.needle.50percent"
    }
    switch percent {
    case 50...:
      return "gauge.with.dots.needle.67percent"
    case 20..<50:
      return "gauge.with.dots.needle.50percent"
    default:
      return "gauge.with.dots.needle.33percent"
    }
  }

  func refreshIfStale() async {
    async let codex: Void = visibleProviders.contains(.codex) ? refreshCodexIfStale() : ()
    async let claude: Void = visibleProviders.contains(.claude) ? refreshClaudeIfStale() : ()
    async let gemini: Void = visibleProviders.contains(.gemini) ? refreshGeminiIfStale() : ()
    _ = await (codex, claude, gemini)
  }

  func refreshIfStale(_ provider: UsageProvider) async {
    switch provider {
    case .codex: await refreshCodexIfStale()
    case .claude: await refreshClaudeIfStale()
    case .gemini: await refreshGeminiIfStale()
    }
  }

  func refresh() async {
    async let codex: Void = visibleProviders.contains(.codex) ? refreshCodex() : ()
    async let claude: Void = visibleProviders.contains(.claude) ? refreshClaude() : ()
    async let gemini: Void = visibleProviders.contains(.gemini) ? refreshGemini() : ()
    _ = await (codex, claude, gemini)
  }

  func refreshCodex() async {
    guard !isCodexRefreshing else { return }
    refreshState = .refreshing

    let executable = locator.locate()
    codexExecutableURL = executable
    guard let executable else {
      refreshState = .failed(
        "Codex CLI was not found. Install it or choose its executable below."
      )
      return
    }

    do {
      let newSnapshot = try await client.fetchRateLimits(executableURL: executable)
      snapshot = newSnapshot
      codexLoadedThisSession = true
      Self.cache(newSnapshot, key: Self.cacheKey, defaults: defaults)
      refreshState = .idle
    } catch {
      refreshState = .failed(error.localizedDescription)
    }
  }

  func refreshClaude() async {
    guard canRefreshClaude else { return }
    claudeRefreshState = .refreshing
    do {
      let newSnapshot = try await claudeClient.fetchRateLimits()
      claudeSnapshot = newSnapshot
      claudeLoadedThisSession = true
      Self.cache(newSnapshot, key: Self.claudeCacheKey, defaults: defaults)
      claudeNextRetryAt = nil
      claudeFailures = 0
      claudeRefreshState = .idle
    } catch {
      // The CLI does not expose HTTP status/Retry-After when usage is unavailable.
      // Back off on every failure, including missing usage and login problems.
      claudeFailures += 1
      let backoff = min(3_600, Self.refreshInterval * pow(2, Double(min(claudeFailures - 1, 4))))
      claudeNextRetryAt = now().addingTimeInterval(backoff)
      claudeRefreshState = .failed(error.localizedDescription)
    }
  }

  func refreshGemini() async {
    guard canRefreshGemini else { return }
    geminiRefreshState = .refreshing
    do {
      let newSnapshot = try await geminiClient.fetchRateLimits()
      geminiSnapshot = newSnapshot
      geminiLoadedThisSession = true
      Self.cache(newSnapshot, key: Self.geminiCacheKey, defaults: defaults)
      geminiNextRetryAt = nil
      geminiFailures = 0
      geminiRefreshState = .idle
    } catch {
      geminiFailures += 1
      let backoff = min(3_600, Self.refreshInterval * pow(2, Double(min(geminiFailures - 1, 4))))
      geminiNextRetryAt = now().addingTimeInterval(backoff)
      geminiRefreshState = .failed(error.localizedDescription)
    }
  }

  private func refreshCodexIfStale() async {
    if needsRefresh(snapshot) { await refreshCodex() }
  }

  private func refreshClaudeIfStale() async {
    if needsRefresh(claudeSnapshot) { await refreshClaude() }
  }

  private func refreshGeminiIfStale() async {
    if needsRefresh(geminiSnapshot) { await refreshGemini() }
  }

  private func needsRefresh(_ value: UsageSnapshot?) -> Bool {
    value.map { now().timeIntervalSince($0.fetchedAt) >= Self.staleAfter } ?? true
  }

  private func isOld(_ value: UsageSnapshot?) -> Bool {
    value.map { now().timeIntervalSince($0.fetchedAt) >= 2 * Self.refreshInterval } ?? false
  }

  private func menuValue(_ percent: Double?, refreshing: Bool) -> String {
    guard let percent else { return refreshing ? "…" : "--" }
    return "\(Int(percent.rounded()))%"
  }

  func chooseCodexExecutable() {
    let panel = NSOpenPanel()
    panel.title = "Choose the Codex CLI executable"
    panel.message = "Select the `codex` executable installed on this Mac."
    panel.prompt = "Choose"
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.resolvesAliases = true

    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard FileManager.default.isExecutableFile(atPath: url.path) else {
      refreshState = .failed("The selected file is not executable.")
      return
    }

    locator.saveUserSelectedPath(url.path)
    codexExecutableURL = url
    Task { [weak self] in
      await self?.refreshCodex()
    }
  }

  func setLaunchAtLogin(_ enabled: Bool) {
    launchAtLoginError = nil
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    } catch {
      launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
      launchAtLoginError = error.localizedDescription
    }
  }

  private func scheduleRefreshTimer() {
    let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        await self?.refresh()
      }
    }
    timer.tolerance = 20
    RunLoop.main.add(timer, forMode: .common)
    refreshTimer = timer
  }

  private func observeWakeFromSleep() {
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        await self?.refresh()
      }
    }
  }

  private static func cache(_ snapshot: UsageSnapshot, key: String, defaults: UserDefaults) {
    guard let data = try? JSONEncoder().encode(snapshot) else { return }
    defaults.set(data, forKey: key)
  }

  private static func loadCachedSnapshot(key: String, defaults: UserDefaults) -> UsageSnapshot? {
    guard let data = defaults.data(forKey: key) else { return nil }
    return try? JSONDecoder().decode(UsageSnapshot.self, from: data)
  }

  private static func saveVisibleProviders(_ providers: Set<UsageProvider>, defaults: UserDefaults) {
    let ordered = UsageProvider.allCases.filter { providers.contains($0) }.map(\.rawValue)
    defaults.set(ordered, forKey: visibleProvidersKey)
  }

  private static func loadVisibleProviders(defaults: UserDefaults) -> Set<UsageProvider> {
    guard let raw = defaults.stringArray(forKey: visibleProvidersKey) else {
      return Set(UsageProvider.allCases)
    }
    let decoded = Set(raw.compactMap(UsageProvider.init(rawValue:)))
    return decoded.isEmpty ? Set(UsageProvider.allCases) : decoded
  }
}
