import SwiftUI

struct PhotoGridView: View {
  let model: CameraSessionModel

  var body: some View {
    ZStack {
      if model.connectionState.isConnectedToCamera {
        PhotoGridContent(
          photos: model.photos,
          thumbnails: model.thumbnails,
          busyPhotoIDs: model.busyPhotoIDs,
          isLoading: model.isLoadingPhotos,
          loadAction: {
            Task {
              await model.loadPhotos()
            }
          },
          thumbnailAction: { photo in
            model.loadThumbnailIfNeeded(for: photo)
          },
          saveAction: { photo in
            Task {
              await model.saveOriginal(photo)
            }
          }
        )
      } else {
        DisconnectedCameraPhotosView()
      }
    }
    .background(Color(.systemBackground))
    .navigationTitle("Photos")
    .toolbar {
      if model.connectionState.isConnectedToCamera {
        ToolbarItem(placement: .topBarTrailing) {
          Button {
            Task {
              await model.loadPhotos()
            }
          } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
          }
          .disabled(model.isLoadingPhotos)
        }
      }
    }
  }
}

private struct DisconnectedCameraPhotosView: View {
  var body: some View {
    ContentUnavailableView {
      Label("No Camera Connected", systemImage: "camera")
    } description: {
      Text("Connect a camera in Settings to browse its photos.")
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct ConnectedEmptyPhotoGridView: View {
  let isLoading: Bool
  let loadAction: () -> Void

  var body: some View {
    ContentUnavailableView {
      Label("No Photos", systemImage: "photo.stack")
    } description: {
      if isLoading {
        Text("Loading camera files.")
      } else {
        Text("No files loaded from this camera.")
      }
    } actions: {
      if isLoading {
        ProgressView()
      } else {
        Button(action: loadAction) {
          Label("Load Photos", systemImage: "arrow.clockwise")
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct PhotoGridContent: View {
  let photos: [CameraPhoto]
  let thumbnails: [String: UIImage]
  let busyPhotoIDs: Set<String>
  let isLoading: Bool
  let loadAction: () -> Void
  let thumbnailAction: (CameraPhoto) -> Void
  let saveAction: (CameraPhoto) -> Void

  private static let columns = [
    GridItem(.adaptive(minimum: 112), spacing: 2),
  ]

  var body: some View {
    if photos.isEmpty {
      ConnectedEmptyPhotoGridView(isLoading: isLoading, loadAction: loadAction)
    } else {
      ScrollView {
        LazyVGrid(columns: Self.columns, spacing: 2) {
          ForEach(photos) { photo in
            PhotoThumbnailView(
              photo: photo,
              image: thumbnails[photo.id],
              isBusy: busyPhotoIDs.contains(photo.id),
              appearAction: {
                thumbnailAction(photo)
              },
              saveAction: {
                saveAction(photo)
              }
            )
          }
        }
        .padding(2)
      }
    }
  }
}

private struct PhotoThumbnailView: View {
  let photo: CameraPhoto
  let image: UIImage?
  let isBusy: Bool
  let appearAction: () -> Void
  let saveAction: () -> Void

  var body: some View {
    GeometryReader { geometry in
      let side = geometry.size.width

      ZStack {
        Rectangle()
          .fill(Color(.secondarySystemBackground))

        if let image {
          Image(uiImage: image)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: side, height: side)
        } else {
          Image(systemName: photo.kind.systemImage)
            .font(.title2)
            .foregroundStyle(.secondary)
        }

        if isBusy {
          Rectangle()
            .fill(.black.opacity(0.16))
          ProgressView()
            .tint(.white)
        }
      }
      .frame(width: side, height: side)
      .clipped()
    }
    .aspectRatio(1, contentMode: .fit)
    .contentShape(Rectangle())
    .onAppear(perform: appearAction)
    .contextMenu {
      Button {
        saveAction()
      } label: {
        Label("Download", systemImage: "square.and.arrow.down")
      }
      .disabled(isBusy)
    }
    .accessibilityLabel(photo.file)
    .accessibilityAddTraits(.isImage)
    .accessibilityAction(named: "Download") {
      guard !isBusy else {
        return
      }
      saveAction()
    }
  }
}

private extension CameraConnectionState {
  var isConnectedToCamera: Bool {
    switch self {
    case .connected, .ready:
      true
    case .idle, .scanning, .connecting, .failed:
      false
    }
  }
}
