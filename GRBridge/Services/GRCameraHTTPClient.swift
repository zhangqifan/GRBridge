import Foundation
import Network

enum GRCameraHTTPClientError: LocalizedError {
  case invalidResponse(URL?)
  case httpStatus(Int, URL?, String)
  case cameraAPI(Int, String, URL?)
  case decoding(Error, URL?, String)
  case transport(Error, URL?)

  var errorDescription: String? {
    switch self {
    case let .invalidResponse(url):
      "Invalid camera response from \(url?.absoluteString ?? "unknown URL")."
    case let .httpStatus(status, url, body):
      "Camera returned HTTP \(status) for \(url?.absoluteString ?? "unknown URL"). Body: \(body)"
    case let .cameraAPI(code, message, url):
      "Camera API error \(code) for \(url?.absoluteString ?? "unknown URL"): \(message)"
    case let .decoding(error, url, body):
      "Failed to decode camera response from \(url?.absoluteString ?? "unknown URL"): \(error.localizedDescription). Body: \(body)"
    case let .transport(error, url):
      "Camera request failed for \(url?.absoluteString ?? "unknown URL"): \(error.localizedDescription)"
    }
  }
}

private enum CameraPhotoSize: String, Sendable {
  case thumb
  case view

  static let thumbnailCandidates: [CameraPhotoSize] = [.thumb, .view]
}

private struct CameraAPIStatusResponse: Decodable {
  let errCode: Int?
  let errMsg: String?
}

actor GRCameraHTTPClient {
  private let baseURL = URL(string: "http://192.168.0.1/v1")!
  private let session: URLSession
  private let decoder = JSONDecoder()
  private let wifiTransport = GRWiFiHTTPTransport()

  init() {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 12
    configuration.timeoutIntervalForResource = 60
    configuration.waitsForConnectivity = false
    configuration.allowsCellularAccess = false
    configuration.allowsExpensiveNetworkAccess = true
    configuration.allowsConstrainedNetworkAccess = true
    session = URLSession(configuration: configuration)
  }

  func ping() async throws {
    _ = try await data(for: request(pathComponents: ["ping"]))
  }

  func shoot() async throws {
    var request = request(pathComponents: ["camera", "shoot"])
    request.httpMethod = "POST"
    _ = try await data(for: request)
  }

  func fetchProperties() async throws -> CameraPropertiesResponse {
    let request = request(pathComponents: ["props"])
    let response: CameraPropertiesResponse = try await decoded(CameraPropertiesResponse.self, request: request)
    try validateCameraStatus(code: response.errCode, message: response.errMsg, request: request)
    GRDebugLogger.log("Camera props: \(response.debugSummary)")
    return response
  }

  func fetchPhotos(limit: Int = 200, storage: String? = nil) async throws -> [CameraPhoto] {
    try await fetchPhotos(
      attempts: photoListAttempts(storage: storage, limit: limit, allowsFallbacks: true)
    )
  }

  func fetchPhotos(limit: Int = 200, storages: [String]) async throws -> [CameraPhoto] {
    let storageNames = Self.uniqueStorageNames(storages)
    guard !storageNames.isEmpty else {
      return try await fetchPhotos(limit: limit, storage: nil)
    }

    var loadedPhotos: [CameraPhoto] = []
    var lastError: Error?

    for storage in storageNames {
      do {
        let photos = try await fetchPhotos(
          attempts: photoListAttempts(storage: storage, limit: limit, allowsFallbacks: false)
        )
        loadedPhotos.append(contentsOf: photos)
      } catch {
        lastError = error
        GRDebugLogger.log(
          "Photo list storage failed: storage=\(storage) error=\(error.localizedDescription)"
        )
      }
    }

    let photos = Self.chronologicallySortedUniquePhotos(loadedPhotos)
    if photos.isEmpty, let lastError {
      throw lastError
    }

    GRDebugLogger.log("Photo list merged: storages=\(storageNames.joined(separator: ",")) files=\(photos.count)")
    return photos
  }

  private func fetchPhotos(attempts: [(storage: String?, limit: Int?)]) async throws -> [CameraPhoto] {
    var lastError: Error?

    for attempt in attempts {
      do {
        let response = try await fetchPhotoList(storage: attempt.storage, limit: attempt.limit)
        let photos = response.dirs.flatMap { directory in
          directory.files.map { file in
            CameraPhoto(storage: attempt.storage, folder: directory.name, file: file)
          }
        }
        GRDebugLogger.log(
          "Photo list parsed: dirs=\(response.dirs.count) files=\(response.fileCount) storage=\(attempt.storage ?? "all") limit=\(attempt.limit.map(String.init) ?? "none")"
        )
        return photos
      } catch {
        lastError = error
        GRDebugLogger.log(
          "Photo list attempt failed: storage=\(attempt.storage ?? "all") limit=\(attempt.limit.map(String.init) ?? "none") error=\(error.localizedDescription)"
        )
      }
    }

    throw lastError ?? GRCameraHTTPClientError.invalidResponse(nil)
  }

  private func fetchPhotoList(storage: String?, limit: Int?) async throws -> CameraPhotoListResponse {
    var queryItems: [URLQueryItem] = []
    if let storage, !storage.isEmpty {
      queryItems.append(URLQueryItem(name: "storage", value: storage))
    }
    if let limit {
      queryItems.append(URLQueryItem(name: "limit", value: "\(limit)"))
    }

    let request = request(pathComponents: ["photos"], queryItems: queryItems)
    let response: CameraPhotoListResponse = try await decoded(
      CameraPhotoListResponse.self,
      request: request
    )
    try validateCameraStatus(code: response.errCode, message: response.errMsg, request: request)
    return response
  }

  func fetchThumbnail(for photo: CameraPhoto) async throws -> Data {
    var lastError: Error?

    for size in CameraPhotoSize.thumbnailCandidates {
      do {
        return try await fetchPhotoData(for: photo, size: size)
      } catch let error as GRCameraHTTPClientError {
        lastError = error
        guard case .cameraAPI = error else {
          throw error
        }

        GRDebugLogger.log(
          "Thumbnail size failed: id=\(photo.id) size=\(size.rawValue) error=\(error.localizedDescription)"
        )
      } catch {
        throw error
      }
    }

    throw lastError ?? GRCameraHTTPClientError.invalidResponse(nil)
  }

  func downloadOriginal(for photo: CameraPhoto) async throws -> Data {
    try await fetchPhotoData(for: photo, size: nil)
  }

  private func decoded<T: Decodable>(_ type: T.Type, request: URLRequest) async throws -> T {
    let data = try await data(for: request)
    do {
      return try decoder.decode(T.self, from: data)
    } catch {
      let body = debugBodySummary(data: data, contentType: "application/json")
      GRDebugLogger.log("HTTP decode failed: url=\(request.url?.absoluteString ?? "?") error=\(error.localizedDescription) body=\(body)")
      throw GRCameraHTTPClientError.decoding(error, request.url, body)
    }
  }

  private func data(for request: URLRequest) async throws -> Data {
    let method = request.httpMethod ?? "GET"
    GRDebugLogger.log("HTTP -> \(method) \(request.url?.absoluteString ?? "?")")

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch {
      GRDebugLogger.log("HTTP transport failed: url=\(request.url?.absoluteString ?? "?") error=\(error.localizedDescription)")
      do {
        let fallbackResponse = try await wifiTransport.data(for: request)
        let body = debugBodySummary(data: fallbackResponse.data, contentType: fallbackResponse.contentType)
        GRDebugLogger.log("HTTP Wi-Fi fallback <- \(fallbackResponse.statusCode) \(request.url?.absoluteString ?? "?") bytes=\(fallbackResponse.data.count) body=\(body)")

        guard (200..<300).contains(fallbackResponse.statusCode) else {
          throw GRCameraHTTPClientError.httpStatus(fallbackResponse.statusCode, request.url, body)
        }

        return fallbackResponse.data
      } catch let error as GRCameraHTTPClientError {
        GRDebugLogger.log("HTTP Wi-Fi fallback failed: url=\(request.url?.absoluteString ?? "?") error=\(error.localizedDescription)")
        throw error
      } catch {
        GRDebugLogger.log("HTTP Wi-Fi fallback failed: url=\(request.url?.absoluteString ?? "?") error=\(error.localizedDescription)")
        throw GRCameraHTTPClientError.transport(error, request.url)
      }
    }

    guard let httpResponse = response as? HTTPURLResponse else {
      GRDebugLogger.log("HTTP invalid response: url=\(request.url?.absoluteString ?? "?")")
      throw GRCameraHTTPClientError.invalidResponse(request.url)
    }

    let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? ""
    let body = debugBodySummary(data: data, contentType: contentType)
    GRDebugLogger.log("HTTP <- \(httpResponse.statusCode) \(request.url?.absoluteString ?? "?") bytes=\(data.count) body=\(body)")

    guard (200..<300).contains(httpResponse.statusCode) else {
      throw GRCameraHTTPClientError.httpStatus(httpResponse.statusCode, request.url, body)
    }

    return data
  }

  private func validateCameraStatus(code: Int?, message: String?, request: URLRequest) throws {
    guard let code, code != 200 else {
      return
    }

    throw GRCameraHTTPClientError.cameraAPI(code, message ?? "Unknown camera API error.", request.url)
  }

  private func fetchPhotoData(for photo: CameraPhoto, size: CameraPhotoSize?) async throws -> Data {
    let request = request(
      pathComponents: ["photos", photo.folder, photo.file],
      queryItems: photoQueryItems(storage: photo.storage, size: size)
    )
    let payload = try await data(for: request)
    try validateCameraDataPayload(payload, request: request)
    return payload
  }

  private func validateCameraDataPayload(_ data: Data, request: URLRequest) throws {
    guard let status = try? decoder.decode(CameraAPIStatusResponse.self, from: data) else {
      return
    }

    try validateCameraStatus(code: status.errCode, message: status.errMsg, request: request)
  }

  private func photoQueryItems(storage: String?, size: CameraPhotoSize?) -> [URLQueryItem] {
    var queryItems: [URLQueryItem] = []
    if let storage, !storage.isEmpty {
      queryItems.append(URLQueryItem(name: "storage", value: storage))
    }
    if let size {
      queryItems.append(URLQueryItem(name: "size", value: size.rawValue))
    }

    return queryItems
  }

  private func photoListAttempts(
    storage: String?,
    limit: Int,
    allowsFallbacks: Bool
  ) -> [(storage: String?, limit: Int?)] {
    var attempts: [(storage: String?, limit: Int?)] = [
      (storage, nil),
      (storage, limit),
    ]

    if allowsFallbacks {
      attempts += [
        (nil, nil),
        (nil, limit),
        ("sd1", nil),
        ("sd1", limit),
        ("in", nil),
        ("in", limit),
      ]
    }

    var seen = Set<String>()
    attempts.removeAll { attempt in
      let key = "\(attempt.storage ?? "all")|\(attempt.limit.map(String.init) ?? "none")"
      if seen.contains(key) {
        return true
      }
      seen.insert(key)
      return false
    }

    return attempts
  }

  private static func uniqueStorageNames(_ storages: [String]) -> [String] {
    var seen = Set<String>()
    return storages.compactMap { storage in
      guard !storage.isEmpty, !seen.contains(storage) else {
        return nil
      }

      seen.insert(storage)
      return storage
    }
  }

  private static func chronologicallySortedUniquePhotos(_ photos: [CameraPhoto]) -> [CameraPhoto] {
    var seen = Set<String>()
    let uniquePhotos = photos.filter { photo in
      guard !seen.contains(photo.id) else {
        return false
      }

      seen.insert(photo.id)
      return true
    }

    return uniquePhotos.sorted { lhs, rhs in
      let pathOrder = lhs.chronologicalPath.compare(
        rhs.chronologicalPath,
        options: [.caseInsensitive, .numeric, .widthInsensitive]
      )
      if pathOrder != .orderedSame {
        return pathOrder == .orderedAscending
      }

      return (lhs.storage ?? "").compare(
        rhs.storage ?? "",
        options: [.caseInsensitive, .numeric, .widthInsensitive]
      ) == .orderedAscending
    }
  }

  private func debugBodySummary(data: Data, contentType: String) -> String {
    if contentType.localizedCaseInsensitiveContains("json") ||
      contentType.localizedCaseInsensitiveContains("text") ||
      data.count <= 512 {
      return GRDebugLogger.summarize(data: data)
    }

    return "\(data.count) bytes"
  }

  private func request(pathComponents: [String], queryItems: [URLQueryItem] = []) -> URLRequest {
    var url = baseURL
    for component in pathComponents {
      url.appendPathComponent(component)
    }

    if !queryItems.isEmpty {
      var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
      components?.queryItems = queryItems
      url = components?.url ?? url
    }

    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    return request
  }
}

private struct GRWiFiHTTPResponse {
  let statusCode: Int
  let contentType: String
  let data: Data
}

private enum GRWiFiHTTPTransportError: LocalizedError {
  case unsupportedURL(URL?)
  case connectionFailed(String)
  case invalidResponse
  case timeout

  var errorDescription: String? {
    switch self {
    case let .unsupportedURL(url):
      "Unsupported camera URL: \(url?.absoluteString ?? "unknown URL")."
    case let .connectionFailed(message):
      "Wi-Fi TCP connection failed: \(message)"
    case .invalidResponse:
      "Invalid HTTP response from camera Wi-Fi."
    case .timeout:
      "Wi-Fi TCP request timed out."
    }
  }
}

private final class GRWiFiHTTPTransport: @unchecked Sendable {
  func data(for request: URLRequest) async throws -> GRWiFiHTTPResponse {
    guard let url = request.url,
          url.scheme == "http",
          let host = url.host,
          let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 80)) else {
      throw GRWiFiHTTPTransportError.unsupportedURL(request.url)
    }

    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .wifi

    let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
    let operation = GRWiFiHTTPOperation(connection: connection, request: request)
    return try await operation.start()
  }
}

private final class GRWiFiHTTPOperation: @unchecked Sendable {
  private let connection: NWConnection
  private let request: URLRequest
  private let queue = DispatchQueue(label: "GRBridge.GRWiFiHTTPTransport")
  private var responseData = Data()
  private var continuation: CheckedContinuation<GRWiFiHTTPResponse, Error>?
  private var timeoutWorkItem: DispatchWorkItem?

  init(connection: NWConnection, request: URLRequest) {
    self.connection = connection
    self.request = request
  }

  func start() async throws -> GRWiFiHTTPResponse {
    try await withCheckedThrowingContinuation { continuation in
      self.continuation = continuation
      installTimeout()

      connection.stateUpdateHandler = { [weak self] state in
        self?.handle(state)
      }

      connection.start(queue: queue)
    }
  }

  private func handle(_ state: NWConnection.State) {
    switch state {
    case .ready:
      sendRequest()
    case let .failed(error):
      finish(throwing: GRWiFiHTTPTransportError.connectionFailed(error.localizedDescription))
    case .cancelled:
      finish(throwing: GRWiFiHTTPTransportError.connectionFailed("Connection cancelled."))
    default:
      break
    }
  }

  private func sendRequest() {
    guard let url = request.url,
          let host = url.host,
          let data = httpRequestData(url: url, host: host) else {
      finish(throwing: GRWiFiHTTPTransportError.unsupportedURL(request.url))
      return
    }

    GRDebugLogger.log("HTTP Wi-Fi fallback -> \(request.httpMethod ?? "GET") \(url.absoluteString)")
    connection.send(content: data, completion: .contentProcessed { [weak self] error in
      if let error {
        self?.finish(throwing: GRWiFiHTTPTransportError.connectionFailed(error.localizedDescription))
        return
      }

      self?.receive()
    })
  }

  private func receive() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
      guard let self else {
        return
      }

      if let data {
        responseData.append(data)
      }

      if let error {
        finish(throwing: GRWiFiHTTPTransportError.connectionFailed(error.localizedDescription))
      } else if isComplete {
        finishWithResponse()
      } else {
        receive()
      }
    }
  }

  private func finishWithResponse() {
    do {
      finish(returning: try parse(responseData))
    } catch {
      finish(throwing: error)
    }
  }

  private func httpRequestData(url: URL, host: String) -> Data? {
    var path = url.path.isEmpty ? "/" : url.path
    if let query = url.query, !query.isEmpty {
      path += "?\(query)"
    }

    let method = request.httpMethod ?? "GET"
    let body = request.httpBody ?? Data()
    var headers = [
      "\(method) \(path) HTTP/1.1",
      "Host: \(host)",
      "Accept: */*",
      "User-Agent: GRBridge",
      "Connection: close",
    ]

    if !body.isEmpty {
      headers.append("Content-Length: \(body.count)")
    } else if method != "GET" {
      headers.append("Content-Length: 0")
    }

    var data = Data(headers.joined(separator: "\r\n").utf8)
    data.append(Data("\r\n\r\n".utf8))
    data.append(body)
    return data
  }

  private func parse(_ data: Data) throws -> GRWiFiHTTPResponse {
    guard let headerRange = data.range(of: Data("\r\n\r\n".utf8)),
          let headerText = String(data: data[..<headerRange.lowerBound], encoding: .isoLatin1) else {
      throw GRWiFiHTTPTransportError.invalidResponse
    }

    let lines = headerText.components(separatedBy: "\r\n")
    guard let statusLine = lines.first,
          let statusCode = Int(statusLine.split(separator: " ").dropFirst().first ?? "") else {
      throw GRWiFiHTTPTransportError.invalidResponse
    }

    let headers = Dictionary(
      uniqueKeysWithValues: lines.dropFirst().compactMap { line -> (String, String)? in
        guard let separator = line.firstIndex(of: ":") else {
          return nil
        }

        let key = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (key, value)
      }
    )

    let bodyStart = headerRange.upperBound
    let body = Data(data[bodyStart...])
    let decodedBody: Data
    if headers["transfer-encoding"]?.localizedCaseInsensitiveContains("chunked") == true {
      decodedBody = try decodeChunkedBody(body)
    } else {
      decodedBody = body
    }

    return GRWiFiHTTPResponse(
      statusCode: statusCode,
      contentType: headers["content-type"] ?? "",
      data: decodedBody
    )
  }

  private func decodeChunkedBody(_ data: Data) throws -> Data {
    var cursor = data.startIndex
    var body = Data()

    while cursor < data.endIndex {
      guard let lineRange = data[cursor...].range(of: Data("\r\n".utf8)),
            let line = String(data: data[cursor..<lineRange.lowerBound], encoding: .ascii),
            let length = Int(line.split(separator: ";").first ?? "", radix: 16) else {
        throw GRWiFiHTTPTransportError.invalidResponse
      }

      cursor = lineRange.upperBound
      if length == 0 {
        return body
      }

      let chunkEnd = cursor + length
      guard chunkEnd <= data.endIndex else {
        throw GRWiFiHTTPTransportError.invalidResponse
      }

      body.append(data[cursor..<chunkEnd])
      cursor = chunkEnd

      if cursor + 2 <= data.endIndex {
        cursor += 2
      }
    }

    return body
  }

  private func installTimeout() {
    let workItem = DispatchWorkItem { [weak self] in
      self?.finish(throwing: GRWiFiHTTPTransportError.timeout)
    }
    timeoutWorkItem = workItem
    queue.asyncAfter(deadline: .now() + 15, execute: workItem)
  }

  private func finish(returning response: GRWiFiHTTPResponse) {
    guard let continuation else {
      return
    }

    self.continuation = nil
    timeoutWorkItem?.cancel()
    connection.cancel()
    continuation.resume(returning: response)
  }

  private func finish(throwing error: Error) {
    guard let continuation else {
      return
    }

    self.continuation = nil
    timeoutWorkItem?.cancel()
    connection.cancel()
    continuation.resume(throwing: error)
  }
}
