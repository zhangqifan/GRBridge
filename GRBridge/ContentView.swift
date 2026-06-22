import SwiftUI

struct ContentView: View {
  @State private var model = CameraSessionModel()
  @State private var selectedTab = AppTab.photos

  var body: some View {
    TabView(selection: $selectedTab) {
      ForEach(AppTab.allCases) { tab in
        Tab(value: tab) {
          NavigationStack {
            tab.makeContentView(model: model)
          }
        } label: {
          tab.label
        }
      }
    }
  }
}

private enum AppTab: String, CaseIterable, Identifiable {
  case photos
  case settings

  var id: Self { self }

  @MainActor
  @ViewBuilder
  func makeContentView(model: CameraSessionModel) -> some View {
    switch self {
    case .photos:
      PhotoGridView(model: model)
    case .settings:
      CameraConfigurationView(model: model)
    }
  }

  @ViewBuilder
  var label: some View {
    switch self {
    case .photos:
      Label("Photos", systemImage: "photo.on.rectangle.angled")
    case .settings:
      Label("Settings", systemImage: "gearshape")
    }
  }
}

struct CameraConfigurationView: View {
  let model: CameraSessionModel

  var body: some View {
    ScrollView {
      CameraGlassStack(spacing: 16) {
        VStack(alignment: .leading, spacing: 16) {
          StatusHeaderView(
            stateTitle: model.connectionState.title,
            message: model.statusMessage,
            isBusy: model.isBusy || model.isJoiningWiFi || model.isLoadingPhotos
          )

          CameraConnectionOverviewView(
            cameraName: model.selectedCamera?.name ?? "No camera selected",
            signalText: model.selectedCamera.map { "\($0.rssi) dBm" } ?? "No signal",
            ssid: model.ssid.isEmpty ? "Not configured" : model.ssid,
            fileCount: model.photos.count
          )

          BluetoothSectionView(model: model)
          WiFiSectionView(model: model)
        }
      }
      .padding()
    }
    .background(Color(.systemGroupedBackground))
    .navigationTitle("Settings")
  }
}

private struct CameraConnectionOverviewView: View {
  let cameraName: String
  let signalText: String
  let ssid: String
  let fileCount: Int

  private let columns = [
    GridItem(.flexible(minimum: 120), spacing: 12),
    GridItem(.flexible(minimum: 120), spacing: 12),
  ]

  var body: some View {
    LazyVGrid(columns: columns, spacing: 12) {
      CameraMetricTile(title: "Camera", value: cameraName, systemImage: "camera")
      CameraMetricTile(title: "Signal", value: signalText, systemImage: "antenna.radiowaves.left.and.right")
      CameraMetricTile(title: "Wi-Fi", value: ssid, systemImage: "wifi")
      CameraMetricTile(title: "Files", value: "\(fileCount)", systemImage: "photo.stack")
    }
  }
}

private struct CameraMetricTile: View {
  let title: LocalizedStringKey
  let value: String
  let systemImage: String

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Image(systemName: systemImage)
        .font(.headline)
        .foregroundStyle(Color.accentColor)

      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.caption)
          .foregroundStyle(.secondary)
        Text(value)
          .font(.subheadline.weight(.semibold))
          .lineLimit(2)
          .minimumScaleFactor(0.8)
      }
    }
    .frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
    .padding(14)
    .cameraCardSurface(cornerRadius: 16)
  }
}

struct CameraGlassStack<Content: View>: View {
  let spacing: CGFloat
  let content: Content

  init(spacing: CGFloat, @ViewBuilder content: () -> Content) {
    self.spacing = spacing
    self.content = content()
  }

  var body: some View {
    GlassEffectContainer(spacing: spacing) {
      content
    }
  }
}

struct CameraSectionCard<Content: View>: View {
  let title: LocalizedStringKey
  let systemImage: String
  let content: Content

  init(_ title: LocalizedStringKey, systemImage: String, @ViewBuilder content: () -> Content) {
    self.title = title
    self.systemImage = systemImage
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label(title, systemImage: systemImage)
        .font(.headline)

      content
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .cameraCardSurface(cornerRadius: 20)
  }
}

private struct CameraCardSurfaceModifier: ViewModifier {
  let cornerRadius: CGFloat
  let isInteractive: Bool

  @ViewBuilder
  func body(content: Content) -> some View {
    if isInteractive {
      content
        .overlay {
          RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.06))
        }
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
    } else {
      content
        .overlay {
          RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.06))
        }
        .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
    }
  }
}

private struct CameraPrimaryButtonStyleModifier: ViewModifier {
  func body(content: Content) -> some View {
    content.buttonStyle(.glassProminent)
  }
}

private struct CameraSecondaryButtonStyleModifier: ViewModifier {
  func body(content: Content) -> some View {
    content.buttonStyle(.glass)
  }
}

extension View {
  func cameraCardSurface(cornerRadius: CGFloat = 16, isInteractive: Bool = false) -> some View {
    modifier(CameraCardSurfaceModifier(cornerRadius: cornerRadius, isInteractive: isInteractive))
  }

  func cameraPrimaryButtonStyle() -> some View {
    modifier(CameraPrimaryButtonStyleModifier())
  }

  func cameraSecondaryButtonStyle() -> some View {
    modifier(CameraSecondaryButtonStyleModifier())
  }
}

#Preview {
  ContentView()
}
