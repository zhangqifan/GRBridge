import SwiftUI

struct WiFiSectionView: View {
  @Bindable var model: CameraSessionModel

  var body: some View {
    CameraSectionCard("Wi-Fi", systemImage: "wifi") {
      VStack(alignment: .leading, spacing: 12) {
        TextField("SSID", text: $model.ssid)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .textFieldStyle(.roundedBorder)

        SecureField("Passphrase", text: $model.passphrase)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .textFieldStyle(.roundedBorder)

        ViewThatFits {
          HStack(spacing: 10) {
            wakeButton
            joinButton
            loadButton
          }
          VStack(spacing: 10) {
            wakeButton
            joinButton
            loadButton
          }
        }
      }
    }
  }

  private var wakeButton: some View {
    Button {
      Task {
        await model.wakeCameraAndEnableWiFi()
      }
    } label: {
      Label("Wake", systemImage: "power")
        .frame(maxWidth: .infinity)
    }
    .cameraPrimaryButtonStyle()
    .disabled(model.isBusy)
  }

  private var joinButton: some View {
    Button {
      Task {
        await model.connectCameraWiFi()
      }
    } label: {
      Label("Join", systemImage: "wifi")
        .frame(maxWidth: .infinity)
    }
    .cameraSecondaryButtonStyle()
    .disabled(model.ssid.isEmpty || model.passphrase.isEmpty || model.isJoiningWiFi)
  }

  private var loadButton: some View {
    Button {
      Task {
        await model.loadPhotos()
      }
    } label: {
      Label("Load", systemImage: "photo.on.rectangle")
        .frame(maxWidth: .infinity)
    }
    .cameraSecondaryButtonStyle()
    .disabled(model.isLoadingPhotos)
  }
}
