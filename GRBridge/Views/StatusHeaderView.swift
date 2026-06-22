import SwiftUI

struct StatusHeaderView: View {
  let stateTitle: String
  let message: String
  let isBusy: Bool

  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: "camera.metering.center.weighted")
        .font(.title2)
        .foregroundStyle(Color.accentColor)
        .frame(width: 44, height: 44)
        .background(Color.accentColor.opacity(0.14), in: Circle())

      VStack(alignment: .leading, spacing: 4) {
        Text(stateTitle)
          .font(.headline)
          .lineLimit(1)
        Text(message)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(3)
          .frame(maxWidth: .infinity, alignment: .leading)
      }

      Spacer(minLength: 8)

      if isBusy {
        ProgressView()
          .controlSize(.small)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .cameraCardSurface(cornerRadius: 20)
  }
}
