#if os(iOS)
import AccessorySetupKit
import CoreBluetooth
import Observation
import os
import UIKit

private let easyBLELog = Logger(subsystem: "EasyBLE", category: "link")

@Observable
public final class EasyBLE {
    public private(set) var state: EasyBLEState = .unpaired
    public private(set) var isSending = false
    public private(set) var activeChannel: EasyBLEIncomingChannel?

    public var isConnected: Bool { state == .connected }

    @ObservationIgnored private var machine = LinkState()
    @ObservationIgnored private let session = ASAccessorySession()
    @ObservationIgnored private let parser = StreamParser()
    @ObservationIgnored private let transport = BLETransport()
    @ObservationIgnored private var accessory: ASAccessory?
    @ObservationIgnored private var sendContinuations: [UUID: CheckedContinuation<Void, Error>] = [:]
    @ObservationIgnored private var eventContinuations: [UUID: AsyncStream<EasyBLEEvent>.Continuation] = [:]
    @ObservationIgnored private var setupTimeout: Task<Void, Never>?
    @ObservationIgnored private var resultTimeout: Task<Void, Never>?

    public init() {
        parser.onMessage = { [weak self] rawType, data in
            self?.dispatch(.wireMessage(rawType: rawType, data: data))
        }
        parser.onChunk = { [weak self] in
            self?.dispatch(.wireChunkReceived)
        }
        parser.onResult = { [weak self] status in
            self?.dispatch(.wireResult(status))
        }
        parser.onAck = { [weak self] in
            self?.dispatch(.wireAck)
        }
        parser.onChannelHeader = { [weak self] descriptor in
            self?.dispatch(.wireChannelOffer(descriptor))
        }
        parser.onChannelEvent = { [weak self] event in
            self?.dispatch(.wireChannelEvent(event))
        }
        parser.onError = { [weak self] in
            self?.dispatch(.wireError)
        }

        transport.onInput = { [weak self] input in
            self?.dispatch(input)
        }
        transport.onReceiveBytes = { [weak self] data in
            self?.parser.append(data)
        }

        session.activate(on: .main) { [weak self] event in
            self?.handleSessionEvent(event)
        }
    }

    public var events: AsyncStream<EasyBLEEvent> {
        AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let id = UUID()
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in
                    self?.eventContinuations[id] = nil
                }
            }
        }
    }

    public func pair(name: String, image: UIImage) async throws {
        easyBLELog.info("pair name=\(name, privacy: .public)")
        let descriptor = ASDiscoveryDescriptor()
        descriptor.bluetoothServiceUUID = CBUUID(string: EasyBLEProtocol.serviceUUID)
        try await session.showPicker(for: [
            ASPickerDisplayItem(name: name, productImage: image, descriptor: descriptor),
        ])
        easyBLELog.info("pair picker finished")
    }

    public func unpair() async throws {
        guard let accessory else {
            easyBLELog.info("unpair skipped no accessory")
            return
        }
        easyBLELog.info("unpair")
        try await session.removeAccessory(accessory)
    }

    public func send(_ data: Data, type: EasyBLEMessageType = .binary) async throws {
        let id = UUID()
        try await withCheckedThrowingContinuation { continuation in
            sendContinuations[id] = continuation
            dispatch(.enqueueSend(id: id, type: type, data: data))
        }
    }

    public func sendText(_ text: String) async throws {
        try await send(Data(text.utf8), type: .text)
    }

    public func sendImage(_ data: Data) async throws {
        try await send(data, type: .image)
    }

    public func requestChannel() throws {
        guard isConnected else {
            throw EasyBLEError.notConnected
        }
        dispatch(.requestChannel)
    }

    private func handleSessionEvent(_ event: ASAccessoryEvent) {
        easyBLELog.info("session event=\(String(describing: event.eventType), privacy: .public)")
        switch event.eventType {
        case .accessoryAdded, .accessoryChanged:
            guard let accessory = event.accessory else { return }
            use(accessory)
        case .activated:
            guard let accessory = session.accessories.first else {
                easyBLELog.info("session activated with no accessory")
                return
            }
            use(accessory)
        case .accessoryRemoved:
            accessory = nil
            dispatch(.accessoryRemoved)
            transport.teardown()
        default:
            break
        }
    }

    private func use(_ accessory: ASAccessory) {
        self.accessory = accessory
        guard let id = accessory.bluetoothIdentifier else {
            easyBLELog.info("use accessory without bluetoothIdentifier")
            return
        }
        easyBLELog.info("use accessory \(id.uuidString, privacy: .public)")
        transport.ensureStarted()
        dispatch(.accessoryAvailable(id))
    }

    private func dispatch(_ input: LinkInput) {
        let effects = LinkStateMachine.reduce(state: &machine, input: input)
        if state != machine.connection {
            state = machine.connection
        }
        if isSending != machine.isSending {
            isSending = machine.isSending
        }
        if !machine.hasActiveChannel, activeChannel != nil {
            activeChannel = nil
        }
        for effect in effects {
            run(effect)
        }
    }

    private func run(_ effect: LinkEffect) {
        switch effect {
        case .connect(let id):
            transport.connect(id)

        case .disconnect:
            transport.disconnect()

        case .write(let frame):
            transport.write(frame)

        case .resetParser:
            parser.reset()

        case .setTimer(let kind, let seconds):
            setTimer(kind, seconds: seconds)

        case .resolveSend(let id, let error):
            guard let continuation = sendContinuations.removeValue(forKey: id) else { return }
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }

        case .emitConnected:
            emit(.connected)

        case .emitDisconnected:
            emit(.disconnected)

        case .emitMessage(let message):
            easyBLELog.debug("message type=\(message.type.rawValue) bytes=\(message.data.count)")
            emit(.message(message))

        case .openChannel(let descriptor):
            let channel = EasyBLEIncomingChannel(descriptor: descriptor) { [weak self] channel, enabled in
                guard let self, channel === self.activeChannel else { return }
                self.dispatch(.channelControl(enabled: enabled))
            }
            activeChannel = channel
            easyBLELog.info("channel offered descriptor=\(descriptor.count) bytes")
            emit(.channelOpened(channel))

        case .deliverChannelEvent(let event):
            activeChannel?.deliver(event)

        case .endChannel:
            let channel = activeChannel
            activeChannel = nil
            channel?.end()
        }
    }

    private func emit(_ event: EasyBLEEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    private func setTimer(_ kind: LinkTimer, seconds: TimeInterval?) {
        switch kind {
        case .setup:
            setupTimeout?.cancel()
            setupTimeout = nil
            guard let seconds else { return }
            setupTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                easyBLELog.error("setup timeout after \(seconds)s")
                self?.dispatch(.timerFired(.setup))
            }

        case .result:
            resultTimeout?.cancel()
            resultTimeout = nil
            guard let seconds else { return }
            resultTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                easyBLELog.error("result timeout after \(seconds)s")
                self?.dispatch(.timerFired(.result))
            }
        }
    }
}

private final class BLETransport: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var onInput: ((LinkInput) -> Void)?
    var onReceiveBytes: ((Data) -> Void)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var deviceToPhone: CBCharacteristic?
    private var phoneToDevice: CBCharacteristic?
    private var outgoing = Data()
    private var awaitingEncryptionCheck = false
    private var writeInFlight = false

    func ensureStarted() {
        guard central == nil else { return }
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: EasyBLEProtocol.restoreIdentifier]
        )
    }

    func teardown() {
        disconnect()
        central = nil
        peripheral = nil
    }

    func connect(_ id: UUID) {
        ensureStarted()
        guard let central, central.state == .poweredOn else { return }
        guard let peripheral = central.retrievePeripherals(withIdentifiers: [id]).first ?? self.peripheral else {
            easyBLELog.error("connect no peripheral for \(id.uuidString, privacy: .public)")
            return
        }
        self.peripheral = peripheral
        peripheral.delegate = self
        if peripheral.state == .connected {
            if deviceToPhone?.isNotifying == true {
                onInput?(.transportReady)
                return
            }
            easyBLELog.info("adopting connected peripheral \(id.uuidString, privacy: .public)")
            onInput?(.transportConnected)
            peripheral.discoverServices([CBUUID(string: EasyBLEProtocol.serviceUUID)])
            return
        }
        easyBLELog.info("connect \(id.uuidString, privacy: .public) state=\(peripheral.state.rawValue)")
        central.connect(peripheral, options: [
            CBConnectPeripheralOptionEnableAutoReconnect: true,
        ])
    }

    func disconnect() {
        clearGattState()
        if let peripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
    }

    func write(_ frame: Data) {
        outgoing.append(frame)
        pumpWrites()
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        peripheral = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first
        peripheral?.delegate = self
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        easyBLELog.info("central state=\(central.state.rawValue)")
        onInput?(.bluetoothStateChanged(poweredOn: central.state == .poweredOn))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        easyBLELog.info("didConnect \(peripheral.identifier.uuidString, privacy: .public)")
        self.peripheral = peripheral
        peripheral.delegate = self
        clearGattState()
        onInput?(.transportConnected)
        peripheral.discoverServices([CBUUID(string: EasyBLEProtocol.serviceUUID)])
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        timestamp: CFAbsoluteTime,
        isReconnecting: Bool,
        error: Error?
    ) {
        easyBLELog.error("didDisconnect reconnecting=\(isReconnecting) error=\(error?.localizedDescription ?? "none", privacy: .public)")
        clearGattState()
        onInput?(.transportDisconnected(isReconnecting: isReconnecting))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            easyBLELog.error("discoverServices \(error.localizedDescription, privacy: .public)")
            onInput?(.transportFailed("discoverServices"))
            return
        }
        guard let service = peripheral.services?.first(where: {
            $0.uuid == CBUUID(string: EasyBLEProtocol.serviceUUID)
        }) else {
            easyBLELog.error("EasyBLE service missing")
            onInput?(.transportFailed("service missing"))
            return
        }
        peripheral.discoverCharacteristics(
            [
                CBUUID(string: EasyBLEProtocol.deviceToPhoneUUID),
                CBUUID(string: EasyBLEProtocol.phoneToDeviceUUID),
            ],
            for: service
        )
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        if let error {
            easyBLELog.error("discoverCharacteristics \(error.localizedDescription, privacy: .public)")
            onInput?(.transportFailed("discoverCharacteristics"))
            return
        }
        guard let characteristics = service.characteristics else { return }
        let deviceToPhoneUUID = CBUUID(string: EasyBLEProtocol.deviceToPhoneUUID)
        let phoneToDeviceUUID = CBUUID(string: EasyBLEProtocol.phoneToDeviceUUID)
        guard let deviceToPhone = characteristics.first(where: { $0.uuid == deviceToPhoneUUID }),
              let phoneToDevice = characteristics.first(where: { $0.uuid == phoneToDeviceUUID }) else {
            easyBLELog.error("EasyBLE characteristics missing")
            onInput?(.transportFailed("characteristics missing"))
            return
        }
        self.deviceToPhone = deviceToPhone
        self.phoneToDevice = phoneToDevice
        if deviceToPhone.properties.contains(.read) {
            awaitingEncryptionCheck = true
            peripheral.readValue(for: deviceToPhone)
        } else {
            peripheral.setNotifyValue(true, for: deviceToPhone)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            easyBLELog.error("notify \(error.localizedDescription, privacy: .public)")
            onInput?(.transportFailed("notify"))
            return
        }
        guard characteristic.uuid == CBUUID(string: EasyBLEProtocol.deviceToPhoneUUID) else { return }
        if characteristic.isNotifying {
            easyBLELog.info("session ready mtu=\(peripheral.maximumWriteValueLength(for: .withoutResponse))")
            onInput?(.transportReady)
        } else {
            easyBLELog.error("notifications stopped")
            onInput?(.transportFailed("notifications stopped"))
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == CBUUID(string: EasyBLEProtocol.deviceToPhoneUUID) else { return }
        if awaitingEncryptionCheck {
            awaitingEncryptionCheck = false
            if let error {
                easyBLELog.error("security \(error.localizedDescription, privacy: .public)")
                onInput?(.transportFailed("security"))
                return
            }
            peripheral.setNotifyValue(true, for: characteristic)
            return
        }
        if let error {
            easyBLELog.error("updateValue \(error.localizedDescription, privacy: .public)")
            onInput?(.transportFailed("updateValue"))
            return
        }
        guard let value = characteristic.value, !value.isEmpty else { return }
        easyBLELog.debug("rx \(value.count) bytes")
        onReceiveBytes?(value)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard characteristic.uuid == CBUUID(string: EasyBLEProtocol.phoneToDeviceUUID) else { return }
        writeInFlight = false
        if let error {
            easyBLELog.error("write \(error.localizedDescription, privacy: .public)")
            onInput?(.transportFailed("write"))
            return
        }
        pumpWrites()
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pumpWrites()
    }

    private func pumpWrites() {
        guard let peripheral, let phoneToDevice else { return }
        let useWithoutResponse = phoneToDevice.properties.contains(.writeWithoutResponse)

        while !outgoing.isEmpty {
            if writeInFlight {
                return
            }
            let writeType: CBCharacteristicWriteType
            if useWithoutResponse {
                guard peripheral.canSendWriteWithoutResponse else { return }
                writeType = .withoutResponse
            } else {
                writeType = .withResponse
            }
            let maxLength = max(1, peripheral.maximumWriteValueLength(for: writeType))
            let chunk = Data(outgoing.prefix(maxLength))
            outgoing.removeFirst(chunk.count)
            peripheral.writeValue(chunk, for: phoneToDevice, type: writeType)
            if writeType == .withResponse {
                writeInFlight = true
                return
            }
        }
    }

    private func clearGattState() {
        deviceToPhone = nil
        phoneToDevice = nil
        outgoing.removeAll()
        awaitingEncryptionCheck = false
        writeInFlight = false
    }
}
#endif
