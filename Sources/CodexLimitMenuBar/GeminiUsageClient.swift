import Foundation

enum GeminiUsageClientError: LocalizedError, Equatable {
  case cliNotFound
  case cliFailed
  case cliTimedOut
  case invalidResponse
  case noRateLimits
  case usageUnavailable

  var errorDescription: String? {
    switch self {
    case .cliNotFound:
      return "Antigravity CLI (agy) was not found. Install it and sign in, then refresh."
    case .cliFailed:
      return "Antigravity CLI could not read Gemini usage. Open agy and check /usage, then refresh."
    case .cliTimedOut:
      return "Antigravity CLI did not respond in time. Check your connection or open agy."
    case .invalidResponse:
      return "Antigravity CLI returned an unreadable usage response."
    case .noRateLimits:
      return "No Gemini subscription limits were returned. Open agy and check /usage."
    case .usageUnavailable:
      return "Antigravity CLI could not retrieve Gemini usage. It will retry automatically; check /usage in agy if this continues."
    }
  }
}

protocol GeminiUsageFetching: Sendable {
  func fetchRateLimits() async throws -> UsageSnapshot
}

// The official Antigravity CLI owns authentication and token renewal. This app
// only decodes quota values; it never reads, copies, or sends Google credentials.
actor GeminiUsageClient: GeminiUsageFetching {
  static let shared = GeminiUsageClient()
  private var pending: Task<UsageSnapshot, Error>?
  private let reader: @Sendable () async throws -> UsageSnapshot

  init(reader: @escaping @Sendable () async throws -> UsageSnapshot = {
    try await Task.detached(priority: .utility) {
      guard let executable = GeminiUsageProcess.locate() else {
        throw GeminiUsageClientError.cliNotFound
      }
      return try GeminiUsageProcess.run(executable: executable)
    }.value
  }) {
    self.reader = reader
  }

  func fetchRateLimits() async throws -> UsageSnapshot {
    if let pending { return try await pending.value }
    let reader = reader
    let task = Task { try await reader() }
    pending = task
    defer { pending = nil }
    return try await task.value
  }

  static func decodeResponse(_ data: Data) throws -> UsageSnapshot {
    do {
      return try JSONDecoder().decode(GeminiCLIUsageEnvelope.self, from: data).snapshot()
    } catch let error as GeminiUsageClientError {
      throw error
    } catch {
      throw GeminiUsageClientError.invalidResponse
    }
  }
}
