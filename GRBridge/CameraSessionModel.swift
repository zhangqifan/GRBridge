import Foundation
import ImageIO
import Observation
import UIKit

@MainActor
@Observable
final class CameraSessionModel {
  private static let thumbnailPrefetchLimit = 24
  private static let thumbnailRequestBatchSize = 3
  private static let thumbnailMaxPixelSize = 240

  var connectionState: CameraConnectionState = .idle
  var statusMessage = "Ready"
  var discoveredCameras: [DiscoveredCamera] = []
  var selectedCameraID: UUID?
  var ssid = ""
  var passphrase = ""
  var photos: [CameraPhoto] = []
  var thumbnails: [String: UIImage] = [:]
  var busyPhotoIDs = Set<String>()
  var isBusy = false
  var isScanning = false
  var isJoiningWiFi = false
  var isLoadingPhotos = false

  @ObservationIgnored private let bluetoothClient = GRBluetoothClient()
  @ObservationIgnored private let wifiConnector = GRWiFiConnector()
  @ObservationIgnored private let httpClient = GRCameraHTTPClient()
  @ObservationIgnored private let photoSaver = PhotoLibrarySaver()

  init() {
    bluetoothClient.onEvent = { [weak self] event in
      Task { @MainActor in
        self?.handle(event)
      }
    }
    bluetoothClient.activate()
  }

  var selectedCamera: DiscoveredCamera? {
    guard let selectedCameraID else {
      return nil
    }
    return discoveredCameras.first { $0.id == selectedCameraID }
  }

  func scanForCameras() {
    GRDebugLogger.log("Scan requested")
    discoveredCameras.removeAll()
    selectedCameraID = nil
    isScanning = true
    connectionState = .scanning
    statusMessage = "Scanning for cameras"
    bluetoothClient.startScanning()
  }

  func stopScanning() {
    GRDebugLogger.log("Scan stopped by user")
    isScanning = false
    bluetoothClient.stopScanning()
    if case .scanning = connectionState {
      connectionState = .idle
      statusMessage = "Scan stopped"
    }
  }

  func selectCamera(_ camera: DiscoveredCamera) {
    selectedCameraID = camera.id
  }

  func connectSelectedCamera() {
    guard let camera = selectedCamera else {
      statusMessage = "Select a camera first"
      return
    }

    do {
      isBusy = true
      connectionState = .connecting(camera.name)
      statusMessage = "Connecting \(camera.name)"
      GRDebugLogger.log("BLE connect requested: name=\(camera.name) id=\(camera.id)")
      try bluetoothClient.connect(to: camera.id)
    } catch {
      setError(error)
    }
  }

  func wakeCameraAndEnableWiFi() async {
    isBusy = true
    defer { isBusy = false }

    do {
      statusMessage = "Waking camera"
      GRDebugLogger.log("Wake camera and enable Wi-Fi started")
      try await bluetoothClient.wakeCameraAndEnableWLAN()
      statusMessage = "Camera Wi-Fi enabled"
      GRDebugLogger.log("Wake camera and enable Wi-Fi finished")
      await readCameraWiFiCredentials()
    } catch {
      setError(error)
    }
  }

  @discardableResult
  func connectCameraWiFi() async -> Bool {
    isJoiningWiFi = true
    defer { isJoiningWiFi = false }

    do {
      statusMessage = "Joining \(ssid)"
      GRDebugLogger.log("Wi-Fi join requested: ssid=\(ssid)")
      try await wifiConnector.connect(ssid: ssid, passphrase: passphrase)
      statusMessage = "Waiting for camera HTTP"
      try await waitForCameraHTTP()
      statusMessage = "Connected to camera Wi-Fi"
      GRDebugLogger.log("Wi-Fi and camera HTTP are ready")
      return true
    } catch {
      wifiConnector.removeConfiguration(ssid: ssid)
      setError(error)
      return false
    }
  }

  func loadPhotos() async {
    isLoadingPhotos = true
    defer { isLoadingPhotos = false }

    do {
      GRDebugLogger.log("Load photos started")
      statusMessage = "Checking camera storage"
      let storages = await availablePhotoStorages()
      statusMessage = storages.isEmpty ? "Loading photo list" : "Loading photo list (\(storages.joined(separator: ", ")))"
      let loadedPhotos = try await httpClient.fetchPhotos(storages: storages)
      photos = loadedPhotos
      statusMessage = "Loaded \(loadedPhotos.count) files"
      GRDebugLogger.log("Load photos finished: files=\(loadedPhotos.count)")
      await loadThumbnails(for: Array(loadedPhotos.prefix(Self.thumbnailPrefetchLimit)))
    } catch {
      GRDebugLogger.log("Load photos failed: \(error.localizedDescription)")
      setError(error)
    }
  }

  func connectWiFiAndLoadPhotos() async {
    let connected = await connectCameraWiFi()
    guard connected else {
      return
    }
    await loadPhotos()
  }

  func loadThumbnailIfNeeded(for photo: CameraPhoto) {
    guard thumbnails[photo.id] == nil, !busyPhotoIDs.contains(photo.id), photo.kind != .movie else {
      return
    }

    busyPhotoIDs.insert(photo.id)
    Task {
      defer {
        Task { @MainActor in
          self.busyPhotoIDs.remove(photo.id)
        }
      }

      do {
        let data = try await httpClient.fetchThumbnail(for: photo)
        await MainActor.run {
          guard let image = Self.thumbnailImage(from: data) else {
            GRDebugLogger.log("Thumbnail decode failed: id=\(photo.id) bytes=\(data.count) body=\(GRDebugLogger.summarize(data: data, limit: 256))")
            statusMessage = "Thumbnail decode failed: \(photo.file)"
            return
          }

          thumbnails[photo.id] = image
        }
      } catch {
        await MainActor.run {
          statusMessage = "Thumbnail failed: \(photo.file)"
          GRDebugLogger.log("Thumbnail failed: id=\(photo.id) error=\(error.localizedDescription)")
        }
      }
    }
  }

  func saveOriginal(_ photo: CameraPhoto) async {
    busyPhotoIDs.insert(photo.id)
    defer { busyPhotoIDs.remove(photo.id) }

    do {
      statusMessage = "Downloading \(photo.file)"
      GRDebugLogger.log("Download original started: id=\(photo.id)")
      let data = try await httpClient.downloadOriginal(for: photo)
      statusMessage = "Saving \(photo.file)"
      try await photoSaver.save(data: data, fileName: photo.file, kind: photo.kind)
      statusMessage = "Saved \(photo.file)"
      GRDebugLogger.log("Download original saved: id=\(photo.id) bytes=\(data.count)")
    } catch {
      GRDebugLogger.log("Download original failed: id=\(photo.id) error=\(error.localizedDescription)")
      setError(error)
    }
  }

  private func readCameraWiFiCredentials() async {
    do {
      let credentials = try await bluetoothClient.readWiFiCredentials()
      ssid = credentials.ssid
      passphrase = credentials.passphrase
      statusMessage = "Read Wi-Fi credentials"
      GRDebugLogger.log("Read Wi-Fi credentials: ssid=\(credentials.ssid) passphraseLength=\(credentials.passphrase.count)")
    } catch {
      statusMessage = "Enter Wi-Fi credentials manually"
      GRDebugLogger.log("Read Wi-Fi credentials failed: \(error.localizedDescription)")
    }
  }

  private func waitForCameraHTTP() async throws {
    var lastError: Error?
    for attempt in 1...8 {
      do {
        GRDebugLogger.log("Camera HTTP ping attempt \(attempt)")
        try await httpClient.ping()
        GRDebugLogger.log("Camera HTTP ping succeeded on attempt \(attempt)")
        return
      } catch {
        lastError = error
        GRDebugLogger.log("Camera HTTP ping failed on attempt \(attempt): \(error.localizedDescription)")
        try await Task.sleep(nanoseconds: 1_000_000_000)
      }
    }

    throw lastError ?? GRCameraHTTPClientError.invalidResponse(nil)
  }

  private func availablePhotoStorages() async -> [String] {
    do {
      let properties = try await httpClient.fetchProperties()
      let storages = properties.availablePhotoStorageNames
      GRDebugLogger.log("Available photo storages: \(storages.isEmpty ? "all" : storages.joined(separator: ","))")
      return storages
    } catch {
      GRDebugLogger.log("Camera props failed; loading photos without storage hint: \(error.localizedDescription)")
      return []
    }
  }

  private func loadThumbnails(for photos: [CameraPhoto]) async {
    let candidates = photos.filter { photo in
      thumbnails[photo.id] == nil && !busyPhotoIDs.contains(photo.id) && photo.kind != .movie
    }

    guard !candidates.isEmpty else {
      return
    }

    for photo in candidates {
      busyPhotoIDs.insert(photo.id)
    }

    defer {
      for photo in candidates {
        busyPhotoIDs.remove(photo.id)
      }
    }

    var index = candidates.startIndex
    while index < candidates.endIndex {
      let nextIndex = min(index + Self.thumbnailRequestBatchSize, candidates.endIndex)
      let batch = candidates[index..<nextIndex]

      await withTaskGroup(of: (String, Data?).self) { group in
        for photo in batch {
          group.addTask { [httpClient] in
            do {
              return (photo.id, try await httpClient.fetchThumbnail(for: photo))
            } catch {
              GRDebugLogger.log("Thumbnail request failed: id=\(photo.id) error=\(error.localizedDescription)")
              return (photo.id, nil)
            }
          }
        }

        for await result in group {
          guard let data = result.1 else {
            continue
          }

          guard let image = Self.thumbnailImage(from: data) else {
            GRDebugLogger.log("Thumbnail decode failed: id=\(result.0) bytes=\(data.count) body=\(GRDebugLogger.summarize(data: data, limit: 256))")
            continue
          }

          thumbnails[result.0] = image
        }
      }

      index = nextIndex
    }
  }

  private static func thumbnailImage(from data: Data) -> UIImage? {
    let sourceOptions = [
      kCGImageSourceShouldCache: false,
    ] as CFDictionary

    guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
      return UIImage(data: data)
    }

    let thumbnailOptions = [
      kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxPixelSize,
    ] as CFDictionary

    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else {
      return UIImage(data: data)
    }

    return UIImage(cgImage: image)
  }

  private func handle(_ event: GRBluetoothEvent) {
    switch event {
    case let .bluetoothState(state):
      statusMessage = "Bluetooth \(state)"
    case let .discovered(camera):
      upsert(camera)
    case let .connected(name):
      isScanning = false
      connectionState = .connected(name)
      statusMessage = "Connected \(name)"
    case let .disconnected(name):
      isBusy = false
      connectionState = .idle
      statusMessage = "Disconnected \(name)"
    case let .ready(name):
      isBusy = false
      connectionState = .ready(name)
      statusMessage = "Camera services ready"
      Task {
        await readCameraWiFiCredentials()
      }
    case let .failed(message):
      setErrorMessage(message)
    }
  }

  private func upsert(_ camera: DiscoveredCamera) {
    if let index = discoveredCameras.firstIndex(where: { $0.id == camera.id }) {
      discoveredCameras[index] = camera
    } else {
      discoveredCameras.append(camera)
    }

    discoveredCameras.sort { lhs, rhs in
      lhs.rssi > rhs.rssi
    }
  }

  private func setError(_ error: Error) {
    setErrorMessage(error.localizedDescription)
  }

  private func setErrorMessage(_ message: String) {
    isBusy = false
    isScanning = false
    isJoiningWiFi = false
    isLoadingPhotos = false
    connectionState = .failed(message)
    statusMessage = message
  }
}
