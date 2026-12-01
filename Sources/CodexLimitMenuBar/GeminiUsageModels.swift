import Foundation

struct GeminiCLIUsageEnvelope: Decodable, Sendable {
  let status: String?
  let command: GeminiCLIUsageCommand?
}

struct GeminiCLIUsageCommand: Decodable, Sendable {
  let name: String?
  let data: GeminiCLIUsageData?
}

struct GeminiCLIUsageData: Decodable, Sendable {
  let groups: [GeminiQuotaGroup]?
}

struct GeminiQuotaGroup: Decodable, Equatable, Sendable {
  let name: String
  let buckets: [GeminiQuotaBucket]
}

struct GeminiQuotaBucket: Decodable, Equatable, Sendable {
  let id: String?
  let name: String?
  let window: String?
  let remainingFraction: Double
  let resetTime: Date?

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case window
    case remainingFraction = "remaining_fraction"
    case resetTime = "reset_time"
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decodeIfPresent(String.self, forKey: .id)
    name = try values.decodeIfPresent(String.self, forKey: .name)
    window = try values.decodeIfPresent(String.self, forKey: .window)
    remainingFraction = try values.decode(Double.self, forKey: .remainingFraction)
    guard remainingFraction.isFinite else {
      throw GeminiUsageClientError.invalidResponse
    }

    if let text = try values.decodeIfPresent(String.self, forKey: .resetTime), !text.isEmpty {
      let formatter = ISO8601DateFormatter()
      formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      let parsed: Date?
      if let date = formatter.date(from: text) {
        parsed = date
      } else {
        formatter.formatOptions = [.withInternetDateTime]
        parsed = formatter.date(from: text)
      }
      guard let date = parsed else {
        throw GeminiUsageClientError.invalidResponse
      }
      // Antigravity returns 1970-01-01T00:00:00Z for untouched 100% buckets.
      resetTime = date.timeIntervalSince1970 > 0 ? date : nil
    } else {
      resetTime = nil
    }
  }

  var durationMinutes: Int? {
    let candidates = [window, id].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    for value in candidates {
      if value == "5h" || value == "five_hour" || value.hasSuffix("-5h") {
        return 300
      }
      if value == "weekly" || value == "7d" || value == "seven_day" || value.hasSuffix("-weekly") {
        return 10_080
      }
      if value == "daily" || value == "24h" || value == "1d" || value.hasSuffix("-daily") {
        return 1_440
      }
      if let parsed = Self.parseDurationToken(value) {
        return parsed
      }
    }
    return nil
  }

  func limitWindow() -> CodexRateLimitWindow {
    let clampedRemaining = min(1, max(0, remainingFraction))
    let usedPercent = (1 - clampedRemaining) * 100
    return CodexRateLimitWindow(
      usedPercent: usedPercent,
      windowDurationMins: durationMinutes,
      resetsAt: resetTime?.timeIntervalSince1970
    )
  }

  private static func parseDurationToken(_ value: String) -> Int? {
    guard value.count >= 2, let unit = value.last else { return nil }
    let digits = value.dropLast()
    guard let amount = Int(digits), amount > 0 else { return nil }
    switch unit {
    case "m": return amount
    case "h": return amount * 60
    case "d": return amount * 1_440
    default: return nil
    }
  }
}

extension GeminiCLIUsageEnvelope {
  func snapshot(fetchedAt: Date = Date()) throws -> UsageSnapshot {
    if let status, status.uppercased() != "SUCCESS" {
      throw GeminiUsageClientError.usageUnavailable
    }
    guard let command, command.name == "usage", let groups = command.data?.groups else {
      throw GeminiUsageClientError.invalidResponse
    }

    var primaryGroupIndex: Int?
    for (index, group) in groups.enumerated() where !group.buckets.isEmpty {
      let matchesGemini = group.name.localizedCaseInsensitiveContains("gemini")
        || group.buckets.contains { ($0.id ?? "").lowercased().hasPrefix("gemini") }
      if matchesGemini {
        primaryGroupIndex = index
        break
      }
    }

    let orderedIndices: [Int]
    if let primaryGroupIndex {
      orderedIndices = [primaryGroupIndex] + groups.indices.filter { $0 != primaryGroupIndex }
    } else {
      orderedIndices = Array(groups.indices)
    }

    var resultBuckets: [CodexRateLimitBucket] = []
    var usedIDs: Set<String> = []

    for index in orderedIndices {
      let group = groups[index]
      guard !group.buckets.isEmpty else { continue }

      let isPrimaryGemini = index == primaryGroupIndex
      let baseID = isPrimaryGemini ? "gemini" : "gemini-\(Self.slug(group.name))"
      let limitName = isPrimaryGemini ? "Gemini" : group.name

      let sorted = group.buckets.sorted { lhs, rhs in
        let left = lhs.durationMinutes ?? Int.max
        let right = rhs.durationMinutes ?? Int.max
        if left != right { return left < right }
        return (lhs.id ?? lhs.name ?? "") < (rhs.id ?? rhs.name ?? "")
      }

      if sorted.count == 1 {
        let only = sorted[0]
        let window = only.limitWindow()
        let isWeekly = only.durationMinutes == 10_080
        let uniqueID = Self.uniqueID(baseID, used: &usedIDs)
        resultBuckets.append(
          CodexRateLimitBucket(
            limitId: uniqueID,
            limitName: limitName,
            primary: isWeekly ? nil : window,
            secondary: isWeekly ? window : nil
          )
        )
      } else {
        var offset = 0
        while offset < sorted.count {
          let first = sorted[offset].limitWindow()
          let second = (offset + 1 < sorted.count) ? sorted[offset + 1].limitWindow() : nil
          let candidateID = offset == 0 ? baseID : "\(baseID)-\(offset / 2 + 1)"
          let uniqueID = Self.uniqueID(candidateID, used: &usedIDs)
          resultBuckets.append(
            CodexRateLimitBucket(
              limitId: uniqueID,
              limitName: limitName,
              primary: first,
              secondary: second
            )
          )
          offset += 2
        }
      }
    }

    guard !resultBuckets.isEmpty else {
      throw GeminiUsageClientError.noRateLimits
    }
    return UsageSnapshot(fetchedAt: fetchedAt, buckets: resultBuckets)
  }

  private static func slug(_ name: String) -> String {
    let lower = name.lowercased()
    var parts: [String] = []
    var current = ""
    for scalar in lower.unicodeScalars {
      if CharacterSet.alphanumerics.contains(scalar) {
        current.append(Character(scalar))
      } else if !current.isEmpty {
        parts.append(current)
        current = ""
      }
    }
    if !current.isEmpty { parts.append(current) }
    return parts.isEmpty ? "group" : parts.joined(separator: "-")
  }

  private static func uniqueID(_ candidate: String, used: inout Set<String>) -> String {
    if used.insert(candidate).inserted { return candidate }
    var suffix = 2
    while !used.insert("\(candidate)-\(suffix)").inserted {
      suffix += 1
    }
    return "\(candidate)-\(suffix)"
  }
}

extension UsageSnapshot {
  var geminiFiveHourRemainingPercent: Double? {
    guard let window = buckets.first(where: { $0.limitId == "gemini" })?.primary,
      window.windowDurationMins == 300
    else { return nil }
    return window.remainingPercent
  }

  var geminiWeeklyRemainingPercent: Double? {
    guard let bucket = buckets.first(where: { $0.limitId == "gemini" }) else { return nil }
    if let secondary = bucket.secondary, secondary.windowDurationMins == 10_080 {
      return secondary.remainingPercent
    }
    if let primary = bucket.primary, primary.windowDurationMins == 10_080 {
      return primary.remainingPercent
    }
    return bucket.secondary?.remainingPercent
  }

  var geminiMenuBarRemainingPercent: Double? {
    geminiFiveHourRemainingPercent ?? geminiWeeklyRemainingPercent
  }
}
