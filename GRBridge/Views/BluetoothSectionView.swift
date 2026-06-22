import SwiftUI

struct BluetoothSectionView: View {
  let model: CameraSessionModel

  var body: some View {
    CameraSectionCard("Bluetooth", systemImage: "dot.radiowaves.left.and.right") {
      VStack(alignment: .leading, spacing: 12) {
        ViewThatFits {
          HStack(spacing: 10) {
            scanButton
            stopButton
            connectButton
          }
          VStack(spacing: 10) {
            scanButton
            stopButton
            connectButton
          }
        }

        if model.discoveredCameras.isEmpty {
          ContentUnavailableView("No cameras", systemImage: "antenna.radiowaves.left.and.right")
            .frame(maxWidth: .infinity, minHeight: 120)
        } else {
          VStack(spacing: 8) {
            ForEach(model.discoveredCameras) { camera in
              CameraRowView(
                name: camera.name,
                rssi: camera.rssi,
                isSelected: model.selectedCameraID == camera.id
              ) {
                model.selectCamera(camera)
              }
            }
          }
        }
      }
    }
  }

  private var scanButton: some View {
    Button {
      model.scanForCameras()
    } label: {
      Label("Scan", systemImage: "dot.radiowaves.left.and.right")
        .frame(maxWidth: .infinity)
    }
    .cameraPrimaryButtonStyle()
    .disabled(model.isScanning)
  }

  private var stopButton: some View {
    Button {
      model.stopScanning()
    } label: {
      Label("Stop", systemImage: "stop.circle")
        .frame(maxWidth: .infinity)
    }
    .cameraSecondaryButtonStyle()
    .disabled(!model.isScanning)
  }

  private var connectButton: some View {
    Button {
      model.connectSelectedCamera()
    } label: {
      Label("Connect", systemImage: "link")
        .frame(maxWidth: .infinity)
    }
    .cameraSecondaryButtonStyle()
    .disabled(model.selectedCameraID == nil || model.isBusy)
  }
}

struct CameraRowView: View {
  let name: String
  let rssi: Int
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 12) {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
          .frame(width: 24)

        VStack(alignment: .leading, spacing: 2) {
          Text(name)
            .font(.body)
            .foregroundStyle(.primary)
          Text("RSSI \(rssi)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Spacer()
      }
      .padding(10)
      .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
    .buttonStyle(.plain)
  }
}
