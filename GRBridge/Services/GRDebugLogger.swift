import Foundation

enum GRDebugLogger {
  static func log(_ message: String) {
    let line = "[GRBridge \(timestamp)] \(message)"
    print(line)
  }

  static func summarize(data: Data, limit: Int = 2_048) -> String {
    guard !data.isEmpty else {
      return "<empty>"
    }

    guard let text = String(data: data, encoding: .utf8) else {
      return "\(data.count) bytes"
    }

    let compact = text
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\t", with: " ")

    guard compact.count > limit else {
      return compact
    }

    return "\(compact.prefix(limit))..."
  }

  private static var timestamp: String {
    String(format: "%.3f", Date().timeIntervalSince1970)
  }
}
