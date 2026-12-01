import Darwin
import Foundation

enum GeminiUsageProcess {
  static let arguments = [
    "--print-timeout=30s",
    "--output-format=json",
    "-p=/usage",
  ]

  static func locate(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    home: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> URL? {
    let directories = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
      + [
        "\(home.path)/.local/bin",
        "\(home.path)/.antigravity/bin",
        "\(home.path)/.npm-global/bin",
        "\(home.path)/.bun/bin",
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
      ]
    return directories.map { URL(fileURLWithPath: $0).appendingPathComponent("agy") }
      .first { FileManager.default.isExecutableFile(atPath: $0.path) }
  }

  static func environment(
    executable: URL,
    inherited: [String: String] = ProcessInfo.processInfo.environment
  ) -> [String: String] {
    let keys = [
      "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL",
      "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
      "https_proxy", "http_proxy", "all_proxy", "no_proxy",
      "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS",
    ]
    var result = inherited.filter { keys.contains($0.key) }
    result["HOME"] = result["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
    result["PATH"] = ([
      executable.deletingLastPathComponent().path,
      "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
    ] + (inherited["PATH"] ?? "").split(separator: ":").map(String.init)).joined(separator: ":")
    return result
  }

  static func run(executable: URL, timeout: TimeInterval = 45) throws -> UsageSnapshot {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("codex-limit-gemini-usage-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
    } catch {
      throw GeminiUsageClientError.cliFailed
    }
    defer { try? FileManager.default.removeItem(at: directory) }

    let process = Process()
    let output = Pipe()
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    defer {
      if process.isRunning {
        process.terminate()
        if exited.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
          kill(process.processIdentifier, SIGKILL)
          _ = exited.wait(timeout: .now() + 1)
        }
      }
      try? output.fileHandleForReading.close()
      try? output.fileHandleForWriting.close()
    }

    process.executableURL = executable
    process.arguments = arguments
    process.environment = environment(executable: executable)
    process.currentDirectoryURL = directory
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    // Parse only quota fields from stdout; never persist raw output or errors.
    process.standardError = FileHandle.nullDevice

    do {
      try process.run()
      try output.fileHandleForWriting.close()
    } catch {
      throw GeminiUsageClientError.cliFailed
    }

    let deadline = DispatchTime.now() + timeout
    var collected = Data()
    var bytes = [UInt8](repeating: 0, count: 16_384)
    while true {
      guard DispatchTime.now() < deadline else {
        throw GeminiUsageClientError.cliTimedOut
      }
      var descriptor = pollfd(
        fd: output.fileHandleForReading.fileDescriptor,
        events: Int16(POLLIN | POLLHUP),
        revents: 0
      )
      let ready = poll(&descriptor, 1, 100)
      if ready < 0 {
        if errno == EINTR { continue }
        throw GeminiUsageClientError.cliFailed
      }
      if ready == 0 { continue }
      let count = Darwin.read(descriptor.fd, &bytes, bytes.count)
      if count == 0 { break }
      guard count > 0 else {
        if errno == EINTR { continue }
        throw GeminiUsageClientError.cliFailed
      }
      collected.append(contentsOf: bytes.prefix(count))
      guard collected.count <= 1_048_576 else {
        throw GeminiUsageClientError.invalidResponse
      }
    }

    guard exited.wait(timeout: deadline) == .success else {
      throw GeminiUsageClientError.cliTimedOut
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
      throw GeminiUsageClientError.cliFailed
    }

    return try GeminiUsageClient.decodeResponse(collected)
  }
}
