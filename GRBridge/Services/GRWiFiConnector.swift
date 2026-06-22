import Foundation
import NetworkExtension

enum GRWiFiConnectorError: LocalizedError {
  case missingSSID
  case missingPassphrase
  case hotspotConfigurationDenied

  var errorDescription: String? {
    switch self {
    case .missingSSID:
      "Missing Wi-Fi SSID."
    case .missingPassphrase:
      "Missing Wi-Fi passphrase."
    case .hotspotConfigurationDenied:
      "Hotspot configuration was denied."
    }
  }
}

struct GRWiFiConnector {
  private static let retryDelayNanoseconds: UInt64 = 800_000_000

  func connect(ssid: String, passphrase: String) async throws {
    let trimmedSSID = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedPassphrase = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)

    guard !trimmedSSID.isEmpty else {
      throw GRWiFiConnectorError.missingSSID
    }

    guard !trimmedPassphrase.isEmpty else {
      throw GRWiFiConnectorError.missingPassphrase
    }

    removeConfiguration(for: trimmedSSID, reason: "before join")

    do {
      try await apply(ssid: trimmedSSID, passphrase: trimmedPassphrase, attempt: 1)
    } catch {
      guard shouldRetry(error) else {
        removeConfiguration(for: trimmedSSID, reason: "after non-retryable failure")
        throw error
      }

      removeConfiguration(for: trimmedSSID, reason: "after failed join")
      GRDebugLogger.log("NEHotspot retry scheduled: ssid=\(trimmedSSID)")
      try await Task.sleep(nanoseconds: Self.retryDelayNanoseconds)

      do {
        try await apply(ssid: trimmedSSID, passphrase: trimmedPassphrase, attempt: 2)
      } catch {
        removeConfiguration(for: trimmedSSID, reason: "after retry failure")
        throw error
      }
    }
  }

  func removeConfiguration(ssid: String) {
    let trimmedSSID = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedSSID.isEmpty else {
      return
    }

    removeConfiguration(for: trimmedSSID, reason: "explicit reset")
  }

  private func apply(ssid: String, passphrase: String, attempt: Int) async throws {
    GRDebugLogger.log("NEHotspot apply started: ssid=\(ssid) attempt=\(attempt)")
    let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
    configuration.joinOnce = true

    try await withCheckedThrowingContinuation { continuation in
      NEHotspotConfigurationManager.shared.apply(configuration) { error in
        guard let error = error as NSError? else {
          GRDebugLogger.log("NEHotspot apply succeeded: ssid=\(ssid) attempt=\(attempt)")
          continuation.resume()
          return
        }

        if error.domain == NEHotspotConfigurationErrorDomain,
           error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
          GRDebugLogger.log("NEHotspot already associated: ssid=\(ssid) attempt=\(attempt)")
          continuation.resume()
          return
        }

        if error.domain == NEHotspotConfigurationErrorDomain,
           error.code == NEHotspotConfigurationError.userDenied.rawValue {
          GRDebugLogger.log("NEHotspot denied by user: ssid=\(ssid) attempt=\(attempt)")
          continuation.resume(throwing: GRWiFiConnectorError.hotspotConfigurationDenied)
          return
        }

        GRDebugLogger.log("NEHotspot apply failed: ssid=\(ssid) attempt=\(attempt) error=\(error.domain)#\(error.code) \(error.localizedDescription)")
        continuation.resume(throwing: error)
      }
    }
  }

  private func removeConfiguration(for ssid: String, reason: String) {
    GRDebugLogger.log("NEHotspot remove configuration: ssid=\(ssid) reason=\(reason)")
    NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
  }

  private func shouldRetry(_ error: Error) -> Bool {
    if case GRWiFiConnectorError.hotspotConfigurationDenied = error {
      return false
    }

    guard let error = error as NSError?,
          error.domain == NEHotspotConfigurationErrorDomain else {
      return true
    }

    switch error.code {
    case NEHotspotConfigurationError.internal.rawValue,
         NEHotspotConfigurationError.pending.rawValue,
         NEHotspotConfigurationError.unknown.rawValue:
      return true
    default:
      return false
    }
  }
}
