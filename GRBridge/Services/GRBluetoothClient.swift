@preconcurrency import CoreBluetooth
import Foundation

enum GRBluetoothEvent {
  case bluetoothState(String)
  case discovered(DiscoveredCamera)
  case connected(String)
  case disconnected(String)
  case ready(String)
  case failed(String)
}

enum GRBluetoothClientError: LocalizedError {
  case bluetoothUnavailable(String)
  case cameraNotFound
  case peripheralUnavailable
  case serviceUnavailable
  case characteristicUnavailable(String)
  case characteristicNotReadable(String)
  case characteristicNotWritable(String)
  case emptyCharacteristic(String)
  case operationInProgress(String)

  var errorDescription: String? {
    switch self {
    case let .bluetoothUnavailable(reason):
      "Bluetooth unavailable: \(reason)"
    case .cameraNotFound:
      "Camera not found."
    case .peripheralUnavailable:
      "No connected camera."
    case .serviceUnavailable:
      "Required camera service is unavailable."
    case let .characteristicUnavailable(name):
      "Required characteristic is unavailable: \(name)."
    case let .characteristicNotReadable(name):
      "Characteristic is not readable: \(name)."
    case let .characteristicNotWritable(name):
      "Characteristic is not writable: \(name)."
    case let .emptyCharacteristic(name):
      "Characteristic returned no value: \(name)."
    case let .operationInProgress(name):
      "Bluetooth operation is already in progress: \(name)."
    }
  }
}

@MainActor
final class GRBluetoothClient: NSObject {
  var onEvent: ((GRBluetoothEvent) -> Void)?

  private lazy var central = CBCentralManager(delegate: self, queue: .main)
  private var peripheralsByID: [UUID: CBPeripheral] = [:]
  private var discoveredNamesByID: [UUID: String] = [:]
  private var activePeripheral: CBPeripheral?
  private var characteristicsByUUID: [String: CBCharacteristic] = [:]
  private var pendingServiceUUIDs = Set<String>()
  private var serviceDiscoveryError: Error?
  private var connectAttempt = 0
  private var serviceDiscoveryAttempt = 0
  private var readContinuations: [String: CheckedContinuation<Data, Error>] = [:]
  private var writeContinuations: [String: CheckedContinuation<Void, Error>] = [:]

  private let maxConnectAttempts = 2
  private let maxServiceDiscoveryAttempts = 2

  func activate() {
    _ = central
  }

  func startScanning() {
    GRDebugLogger.log("BLE scan started")
    characteristicsByUUID.removeAll()
    pendingServiceUUIDs.removeAll()
    serviceDiscoveryError = nil
    connectAttempt = 0
    serviceDiscoveryAttempt = 0
    peripheralsByID.removeAll()
    discoveredNamesByID.removeAll()

    guard central.state == .poweredOn else {
      onEvent?(.failed(GRBluetoothClientError.bluetoothUnavailable(central.state.description).localizedDescription))
      return
    }

    central.stopScan()
    central.scanForPeripherals(
      withServices: nil,
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )
  }

  func stopScanning() {
    GRDebugLogger.log("BLE scan stopped")
    central.stopScan()
  }

  func connect(to id: UUID) throws {
    guard let peripheral = peripheralsByID[id] else {
      throw GRBluetoothClientError.cameraNotFound
    }

    central.stopScan()
    connectAttempt = 0
    startConnection(to: peripheral)
  }

  func wakeCameraAndEnableWLAN() async throws {
    try await writeByte(1, to: GRBLEUUID.cameraPower)
    try await pause(milliseconds: 500)
    try await setOperationMode(.playback)
    try await pause(milliseconds: 500)
    try await writeByte(1, to: GRBLEUUID.networkType)
  }

  func setOperationMode(_ mode: CameraOperationMode) async throws {
    try await writeByte(UInt8(bitPattern: mode.rawValue), to: GRBLEUUID.operationMode)
  }

  func readWiFiCredentials() async throws -> (ssid: String, passphrase: String) {
    async let ssidData = read(GRBLEUUID.ssid)
    async let passphraseData = read(GRBLEUUID.passphrase)

    guard let ssid = String(data: try await ssidData, encoding: .utf8), !ssid.isEmpty else {
      throw GRBluetoothClientError.emptyCharacteristic("SSID")
    }

    let passphrase = String(data: try await passphraseData, encoding: .utf8) ?? ""
    return (ssid.trimmingCharacters(in: .controlCharacters), passphrase.trimmingCharacters(in: .controlCharacters))
  }

  func triggerShutter(autofocus: Bool) async throws {
    let parameter: UInt8 = autofocus ? 1 : 0
    try await write(Data([1, parameter]), to: GRBLEUUID.operationRequest)
  }

  private func read(_ uuid: CBUUID) async throws -> Data {
    guard let peripheral = activePeripheral else {
      throw GRBluetoothClientError.peripheralUnavailable
    }

    let characteristic = try characteristic(for: uuid)
    guard characteristic.properties.contains(.read) else {
      throw GRBluetoothClientError.characteristicNotReadable(uuid.uuidString)
    }

    let key = uuid.uuidString
    guard readContinuations[key] == nil else {
      throw GRBluetoothClientError.operationInProgress(key)
    }

    return try await withCheckedThrowingContinuation { continuation in
      readContinuations[key] = continuation
      peripheral.readValue(for: characteristic)
    }
  }

  private func writeByte(_ byte: UInt8, to uuid: CBUUID) async throws {
    try await write(Data([byte]), to: uuid)
  }

  private func write(_ data: Data, to uuid: CBUUID) async throws {
    guard let peripheral = activePeripheral else {
      throw GRBluetoothClientError.peripheralUnavailable
    }

    let characteristic = try characteristic(for: uuid)
    if characteristic.properties.contains(.write) {
      let key = uuid.uuidString
      guard writeContinuations[key] == nil else {
        throw GRBluetoothClientError.operationInProgress(key)
      }

      try await withCheckedThrowingContinuation { continuation in
        writeContinuations[key] = continuation
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
      }
      return
    }

    if characteristic.properties.contains(.writeWithoutResponse) {
      peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
      return
    }

    throw GRBluetoothClientError.characteristicNotWritable(uuid.uuidString)
  }

  private func characteristic(for uuid: CBUUID) throws -> CBCharacteristic {
    guard let characteristic = characteristicsByUUID[uuid.uuidString] else {
      throw GRBluetoothClientError.characteristicUnavailable(uuid.uuidString)
    }
    return characteristic
  }

  private func pause(milliseconds: UInt64) async throws {
    try await Task.sleep(nanoseconds: milliseconds * 1_000_000)
  }

  private func serviceCharacteristicUUIDs(for service: CBService) -> [CBUUID]? {
    switch service.uuid {
    case GRBLEUUID.cameraService:
      [GRBLEUUID.cameraPower, GRBLEUUID.operationMode]
    case GRBLEUUID.wlanService:
      [GRBLEUUID.networkType, GRBLEUUID.ssid, GRBLEUUID.passphrase]
    case GRBLEUUID.shootingService:
      [GRBLEUUID.operationRequest]
    default:
      nil
    }
  }

  private func startConnection(to peripheral: CBPeripheral) {
    connectAttempt += 1
    activePeripheral = peripheral
    characteristicsByUUID.removeAll()
    pendingServiceUUIDs.removeAll()
    serviceDiscoveryError = nil
    peripheral.delegate = self
    GRDebugLogger.log("BLE connecting: id=\(peripheral.identifier) attempt=\(connectAttempt)")
    central.connect(peripheral)
  }

  private func scheduleConnectionRetry(for peripheral: CBPeripheral, reason: String) -> Bool {
    guard connectAttempt < maxConnectAttempts else {
      return false
    }

    GRDebugLogger.log("BLE connect retry scheduled: id=\(peripheral.identifier) nextAttempt=\(connectAttempt + 1) reason=\(reason)")
    onEvent?(.bluetoothState("retrying connection"))

    Task { @MainActor [weak self, weak peripheral] in
      try? await Task.sleep(nanoseconds: 800_000_000)
      guard let self, let peripheral, activePeripheral?.identifier == peripheral.identifier else {
        return
      }

      startConnection(to: peripheral)
    }

    return true
  }

  private func startServiceDiscovery(for peripheral: CBPeripheral) {
    serviceDiscoveryAttempt += 1
    serviceDiscoveryError = nil
    characteristicsByUUID.removeAll()
    pendingServiceUUIDs.removeAll()
    GRDebugLogger.log("BLE service discovery started: id=\(peripheral.identifier) attempt=\(serviceDiscoveryAttempt)")
    peripheral.discoverServices(GRBLEUUID.requiredServiceUUIDs)
  }

  private func finishServiceDiscoveryIfNeeded(for peripheral: CBPeripheral) {
    guard pendingServiceUUIDs.isEmpty else {
      return
    }

    if let serviceDiscoveryError {
      retryOrFailServiceDiscovery(for: peripheral, reason: serviceDiscoveryError.localizedDescription, error: serviceDiscoveryError)
      return
    }

    let available = Set(characteristicsByUUID.keys)
    let missing = GRBLEUUID.requiredCharacteristicUUIDStrings.subtracting(available).sorted()
    guard missing.isEmpty else {
      let message = "Missing required BLE characteristics: \(missing.joined(separator: ","))"
      retryOrFailServiceDiscovery(for: peripheral, reason: message, error: GRBluetoothClientError.serviceUnavailable)
      return
    }

    connectAttempt = 0
    serviceDiscoveryAttempt = 0
    let name = discoveredNamesByID[peripheral.identifier] ?? peripheral.name ?? "Camera"
    onEvent?(.ready(name))
  }

  private func retryOrFailServiceDiscovery(for peripheral: CBPeripheral, reason: String, error: Error) {
    guard serviceDiscoveryAttempt < maxServiceDiscoveryAttempts else {
      GRDebugLogger.log("BLE service discovery failed: id=\(peripheral.identifier) reason=\(reason)")
      failPendingOperations(with: error)
      onEvent?(.failed(reason))
      return
    }

    GRDebugLogger.log("BLE service discovery retry scheduled: id=\(peripheral.identifier) nextAttempt=\(serviceDiscoveryAttempt + 1) reason=\(reason)")
    onEvent?(.bluetoothState("retrying service discovery"))

    Task { @MainActor [weak self, weak peripheral] in
      try? await Task.sleep(nanoseconds: 400_000_000)
      guard let self, let peripheral, activePeripheral?.identifier == peripheral.identifier else {
        return
      }

      startServiceDiscovery(for: peripheral)
    }
  }

  private func cameraName(
    for peripheral: CBPeripheral,
    advertisementData: [String: Any]
  ) -> String? {
    let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
    return [advertisedName, peripheral.name]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { $0.isLikelyGRCameraName }
  }

  private func failPendingOperations(with error: Error) {
    let readContinuations = readContinuations
    let writeContinuations = writeContinuations

    self.readContinuations.removeAll()
    self.writeContinuations.removeAll()

    for continuation in readContinuations.values {
      continuation.resume(throwing: error)
    }

    for continuation in writeContinuations.values {
      continuation.resume(throwing: error)
    }
  }
}

extension GRBluetoothClient: @preconcurrency CBCentralManagerDelegate {
  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    onEvent?(.bluetoothState(central.state.description))
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    guard let name = cameraName(for: peripheral, advertisementData: advertisementData) else {
      return
    }

    GRDebugLogger.log("BLE discovered GR camera: name=\(name) id=\(peripheral.identifier) rssi=\(RSSI.intValue)")
    peripheralsByID[peripheral.identifier] = peripheral
    discoveredNamesByID[peripheral.identifier] = name
    onEvent?(.discovered(DiscoveredCamera(id: peripheral.identifier, name: name, rssi: RSSI.intValue)))
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    let name = discoveredNamesByID[peripheral.identifier] ?? peripheral.name ?? "Camera"
    activePeripheral = peripheral
    GRDebugLogger.log("BLE connected: name=\(name) id=\(peripheral.identifier)")
    onEvent?(.connected(name))

    peripheral.delegate = self
    startServiceDiscovery(for: peripheral)
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    let message = error?.localizedDescription ?? "Failed to connect."
    GRDebugLogger.log("BLE connect failed: id=\(peripheral.identifier) error=\(message)")
    if scheduleConnectionRetry(for: peripheral, reason: message) {
      return
    }

    let resolvedError = error ?? GRBluetoothClientError.peripheralUnavailable
    failPendingOperations(with: resolvedError)
    activePeripheral = nil
    onEvent?(.failed(message))
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    let name = discoveredNamesByID[peripheral.identifier] ?? peripheral.name ?? "Camera"
    activePeripheral = nil
    characteristicsByUUID.removeAll()
    pendingServiceUUIDs.removeAll()
    serviceDiscoveryError = nil
    connectAttempt = 0
    serviceDiscoveryAttempt = 0
    failPendingOperations(with: error ?? GRBluetoothClientError.peripheralUnavailable)
    GRDebugLogger.log("BLE disconnected: name=\(name) id=\(peripheral.identifier) error=\(error?.localizedDescription ?? "none")")
    onEvent?(.disconnected(name))

    if let error {
      onEvent?(.failed(error.localizedDescription))
    }
  }
}

extension GRBluetoothClient: @preconcurrency CBPeripheralDelegate {
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    if let error {
      retryOrFailServiceDiscovery(for: peripheral, reason: error.localizedDescription, error: error)
      return
    }

    guard let services = peripheral.services, !services.isEmpty else {
      retryOrFailServiceDiscovery(
        for: peripheral,
        reason: GRBluetoothClientError.serviceUnavailable.localizedDescription,
        error: GRBluetoothClientError.serviceUnavailable
      )
      return
    }

    GRDebugLogger.log("BLE services discovered: \(services.map(\.uuid.uuidString).joined(separator: ","))")
    pendingServiceUUIDs = Set(services.map(\.uuid.uuidString))
    for service in services {
      peripheral.discoverCharacteristics(serviceCharacteristicUUIDs(for: service), for: service)
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    if let error {
      serviceDiscoveryError = error
      GRDebugLogger.log("BLE characteristic discovery failed: service=\(service.uuid.uuidString) error=\(error.localizedDescription)")
      pendingServiceUUIDs.remove(service.uuid.uuidString)
      finishServiceDiscoveryIfNeeded(for: peripheral)
      return
    }

    for characteristic in service.characteristics ?? [] {
      characteristicsByUUID[characteristic.uuid.uuidString] = characteristic
    }
    GRDebugLogger.log("BLE characteristics discovered: service=\(service.uuid.uuidString) count=\(service.characteristics?.count ?? 0)")
    pendingServiceUUIDs.remove(service.uuid.uuidString)
    finishServiceDiscoveryIfNeeded(for: peripheral)
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    let key = characteristic.uuid.uuidString
    guard let continuation = readContinuations.removeValue(forKey: key) else {
      return
    }

    if let error {
      continuation.resume(throwing: error)
      return
    }

    continuation.resume(returning: characteristic.value ?? Data())
  }

  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
    let key = characteristic.uuid.uuidString
    guard let continuation = writeContinuations.removeValue(forKey: key) else {
      return
    }

    if let error {
      continuation.resume(throwing: error)
      return
    }

    continuation.resume()
  }
}

private enum GRBLEUUID {
  static var cameraService: CBUUID { CBUUID(string: "4B445988-CAA0-4DD3-941D-37B4F52ACA86") }
  static var wlanService: CBUUID { CBUUID(string: "F37F568F-9071-445D-A938-5441F2E82399") }
  static var shootingService: CBUUID { CBUUID(string: "9F00F387-8345-4BBC-8B92-B87B52E3091A") }
  static var requiredServiceUUIDs: [CBUUID] { [cameraService, wlanService, shootingService] }

  static var cameraPower: CBUUID { CBUUID(string: "B58CE84C-0666-4DE9-BEC8-2D27B27B3211") }
  static var operationMode: CBUUID { CBUUID(string: "1452335A-EC7F-4877-B8AB-0F72E18BB295") }
  static var networkType: CBUUID { CBUUID(string: "9111CDD0-9F01-45C4-A2D4-E09E8FB0424D") }
  static var ssid: CBUUID { CBUUID(string: "90638E5A-E77D-409D-B550-78F7E1CA5AB4") }
  static var passphrase: CBUUID { CBUUID(string: "0F38279C-FE9E-461B-8596-81287E8C9A81") }
  static var operationRequest: CBUUID { CBUUID(string: "559644B8-E0BC-4011-929B-5CF9199851E7") }
  static var requiredCharacteristicUUIDStrings: Set<String> {
    Set([
      cameraPower,
      operationMode,
      networkType,
      ssid,
      passphrase,
    ].map(\.uuidString))
  }
}

private extension String {
  var isLikelyGRCameraName: Bool {
    uppercased().hasPrefix("GR")
  }
}

private extension CBManagerState {
  var description: String {
    switch self {
    case .unknown:
      "unknown"
    case .resetting:
      "resetting"
    case .unsupported:
      "unsupported"
    case .unauthorized:
      "unauthorized"
    case .poweredOff:
      "powered off"
    case .poweredOn:
      "powered on"
    @unknown default:
      "unknown"
    }
  }
}
