import Foundation
import Photos

enum PhotoLibrarySaverError: LocalizedError {
  case denied

  var errorDescription: String? {
    switch self {
    case .denied:
      "Photo Library access was denied."
    }
  }
}

struct PhotoLibrarySaver {
  func save(data: Data, fileName: String, kind: CameraPhotoKind) async throws {
    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    guard status == .authorized || status == .limited else {
      throw PhotoLibrarySaverError.denied
    }

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      PHPhotoLibrary.shared().performChanges {
        let request = PHAssetCreationRequest.forAsset()
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = fileName
        request.addResource(with: kind.assetResourceType, data: data, options: options)
      } completionHandler: { success, error in
        if let error {
          continuation.resume(throwing: error)
          return
        }

        if success {
          continuation.resume()
        } else {
          continuation.resume(throwing: PhotoLibrarySaverError.denied)
        }
      }
    }
  }
}

private extension CameraPhotoKind {
  var assetResourceType: PHAssetResourceType {
    switch self {
    case .movie:
      .video
    case .jpeg, .dng, .other:
      .photo
    }
  }
}
