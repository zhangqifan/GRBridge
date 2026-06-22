import Foundation

struct DiscoveredCamera: Identifiable, Equatable {
  let id: UUID
  var name: String
  var rssi: Int
}

enum CameraOperationMode: Int8, CaseIterable, Equatable {
  case capture = 0
  case playback = 1
  case bleStartup = 2
  case other = 3
  case powerOffTransfer = 4

  var title: String {
    switch self {
    case .capture:
      "Capture"
    case .playback:
      "Playback"
    case .bleStartup:
      "BLE Startup"
    case .other:
      "Other"
    case .powerOffTransfer:
      "Power-Off Transfer"
    }
  }
}

enum CameraConnectionState: Equatable {
  case idle
  case scanning
  case connecting(String)
  case connected(String)
  case ready(String)
  case failed(String)

  var title: String {
    switch self {
    case .idle:
      "Idle"
    case .scanning:
      "Scanning"
    case let .connecting(name):
      "Connecting \(name)"
    case let .connected(name):
      "Connected \(name)"
    case let .ready(name):
      "Ready \(name)"
    case .failed:
      "Failed"
    }
  }
}

struct CameraPhoto: Identifiable, Equatable, Hashable {
  let storage: String?
  let folder: String
  let file: String

  init(storage: String? = nil, folder: String, file: String) {
    self.storage = storage
    self.folder = folder
    self.file = file
  }

  var id: String {
    if let storage, !storage.isEmpty {
      return "\(storage)/\(folder)/\(file)"
    }

    return "\(folder)/\(file)"
  }

  var kind: CameraPhotoKind {
    CameraPhotoKind(fileName: file)
  }

  var chronologicalPath: String {
    "\(folder)/\(file)"
  }
}

enum CameraPhotoKind: String, Equatable, Hashable {
  case jpeg
  case dng
  case movie
  case other

  init(fileName: String) {
    let ext = (fileName as NSString).pathExtension.lowercased()
    switch ext {
    case "jpg", "jpeg":
      self = .jpeg
    case "dng":
      self = .dng
    case "mov", "mp4":
      self = .movie
    default:
      self = .other
    }
  }

  var systemImage: String {
    switch self {
    case .jpeg:
      "photo"
    case .dng:
      "camera.aperture"
    case .movie:
      "film"
    case .other:
      "doc"
    }
  }
}

struct CameraPhotoListResponse: Decodable {
  let errCode: Int?
  let errMsg: String?
  let dirs: [CameraPhotoDirectory]

  var fileCount: Int {
    dirs.reduce(0) { count, directory in
      count + directory.files.count
    }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    errCode = try container.decodeIfPresent(Int.self, forKey: .errCode)
    errMsg = try container.decodeIfPresent(String.self, forKey: .errMsg)
    dirs = (try? container.decode([CameraPhotoDirectory].self, forKey: .dirs)) ?? []
  }

  private enum CodingKeys: String, CodingKey {
    case errCode
    case errMsg
    case dirs
  }
}

struct CameraPhotoDirectory: Decodable {
  let name: String
  let files: [String]

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = try container.decode(String.self, forKey: .name)

    if let fileNames = try? container.decode([String].self, forKey: .files) {
      files = fileNames
    } else {
      files = ((try? container.decode([CameraPhotoFileName].self, forKey: .files)) ?? []).map(\.value)
    }
  }

  private enum CodingKeys: String, CodingKey {
    case name
    case files
  }
}

struct CameraPropertiesResponse: Decodable {
  let errCode: Int?
  let errMsg: String?
  let model: String?
  let operationMode: String?
  let storages: [CameraStorage]

  var availablePhotoStorageNames: [String] {
    var seen = Set<String>()
    return storages.compactMap { storage in
      guard storage.canContainVisibleFiles, !storage.name.isEmpty, !seen.contains(storage.name) else {
        return nil
      }

      seen.insert(storage.name)
      return storage.name
    }
  }

  var debugSummary: String {
    let storageSummary = storages.map(\.debugSummary).joined(separator: ", ")
    return "model=\(model ?? "?") mode=\(operationMode ?? "?") storage=[\(storageSummary)]"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    errCode = try container.decodeIfPresent(Int.self, forKey: .errCode)
    errMsg = try container.decodeIfPresent(String.self, forKey: .errMsg)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    operationMode = try container.decodeIfPresent(String.self, forKey: .operationMode)
    storages = (try? container.decode([CameraStorage].self, forKey: .storages)) ?? []
  }

  private enum CodingKeys: String, CodingKey {
    case errCode
    case errMsg
    case model
    case operationMode
    case storages
  }
}

struct CameraStorage: Decodable {
  let name: String
  let equipped: Bool?
  let available: Bool?
  let writable: Bool?
  let numOfPhotos: Int?
  let numOfMovies: Int?

  var canContainVisibleFiles: Bool {
    (available ?? equipped ?? true) && ((numOfPhotos ?? 1) > 0 || (numOfMovies ?? 1) > 0)
  }

  var debugSummary: String {
    "\(name):equipped=\(equipped.debugValue),available=\(available.debugValue),writable=\(writable.debugValue),photos=\(numOfPhotos.debugValue),movies=\(numOfMovies.debugValue)"
  }
}

private struct CameraPhotoFileName: Decodable {
  let value: String

  init(from decoder: Decoder) throws {
    if let container = try? decoder.singleValueContainer(),
       let value = try? container.decode(String.self) {
      self.value = value
      return
    }

    let container = try decoder.container(keyedBy: CodingKeys.self)
    if let value = try? container.decode(String.self, forKey: .file) {
      self.value = (value as NSString).lastPathComponent
    } else if let value = try? container.decode(String.self, forKey: .name) {
      self.value = (value as NSString).lastPathComponent
    } else if let value = try? container.decode(String.self, forKey: .filepath) {
      self.value = (value as NSString).lastPathComponent
    } else {
      throw DecodingError.keyNotFound(
        CodingKeys.file,
        DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing file name.")
      )
    }
  }

  private enum CodingKeys: String, CodingKey {
    case file
    case name
    case filepath
  }
}

private extension Optional where Wrapped == Bool {
  var debugValue: String {
    map(String.init) ?? "?"
  }
}

private extension Optional where Wrapped == Int {
  var debugValue: String {
    map(String.init) ?? "?"
  }
}
