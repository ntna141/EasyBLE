import Foundation

package struct PendingSend: Equatable, Sendable {
    package let id: UUID
    package let type: EasyBLEMessageType
    package let data: Data
}

package enum LinkTimer: Equatable, Sendable {
    case setup
    case result
}

package struct LinkState: Equatable, Sendable {
    package var connection: EasyBLEState = .unpaired
    package var accessoryID: UUID?
    package var bluetoothPoweredOn = false
    package var sendQueue: [PendingSend] = []
    package var txOffset = 0
    package var awaitingChunkAck = false
    package var hasActiveChannel = false

    package init() {}

    package var isSending: Bool { !sendQueue.isEmpty }
}

package enum LinkInput: Sendable {
    case accessoryAvailable(UUID)
    case accessoryRemoved
    case bluetoothStateChanged(poweredOn: Bool)
    case transportConnected
    case transportReady
    case transportDisconnected(isReconnecting: Bool)
    case transportFailed(String)
    case enqueueSend(id: UUID, type: EasyBLEMessageType, data: Data)
    case requestChannel
    case channelControl(enabled: Bool)
    case wireMessage(rawType: UInt8, data: Data)
    case wireChunkReceived
    case wireAck
    case wireResult(UInt8)
    case wireChannelOffer(Data)
    case wireChannelEvent(EasyBLEChannelEvent)
    case wireError
    case timerFired(LinkTimer)
}

package enum LinkEffect: Equatable, Sendable {
    case connect(UUID)
    case disconnect
    case write(Data)
    case resetParser
    case setTimer(LinkTimer, TimeInterval?)
    case resolveSend(UUID, EasyBLEError?)
    case emitConnected
    case emitDisconnected
    case emitMessage(EasyBLEMessage)
    case openChannel(Data)
    case deliverChannelEvent(EasyBLEChannelEvent)
    case endChannel
}

package enum LinkStateMachine {
    package static func reduce(state: inout LinkState, input: LinkInput) -> [LinkEffect] {
        switch input {
        case .accessoryAvailable(let id):
            let changedAccessory = state.accessoryID != nil && state.accessoryID != id
            state.accessoryID = id
            var effects: [LinkEffect] = []
            if changedAccessory {
                effects.append(contentsOf: resetLink(
                    &state,
                    firstSendError: .disconnected,
                    remainingSendError: .disconnected,
                    nextConnection: .disconnected
                ))
                effects.append(.disconnect)
            } else if state.connection == .unpaired {
                state.connection = .disconnected
            }
            if state.bluetoothPoweredOn, state.connection == .disconnected {
                state.connection = .connecting
                effects.append(.connect(id))
            }
            return effects

        case .accessoryRemoved:
            state.accessoryID = nil
            var effects = resetLink(
                &state,
                firstSendError: .disconnected,
                remainingSendError: .disconnected,
                nextConnection: .unpaired
            )
            effects.append(.disconnect)
            return effects

        case .bluetoothStateChanged(let poweredOn):
            state.bluetoothPoweredOn = poweredOn
            if poweredOn {
                guard let id = state.accessoryID, state.connection == .disconnected else {
                    return []
                }
                state.connection = .connecting
                return [.connect(id)]
            } else {
                guard state.connection == .connected || state.connection == .connecting else {
                    return []
                }
                return resetLink(
                    &state,
                    firstSendError: .disconnected,
                    remainingSendError: .disconnected,
                    nextConnection: state.accessoryID == nil ? .unpaired : .disconnected
                )
            }

        case .transportConnected:
            state.connection = .connecting
            return [.resetParser, .setTimer(.setup, EasyBLEProtocol.setupTimeout)]

        case .transportReady:
            guard state.connection != .connected else { return [] }
            state.connection = .connected
            return [.setTimer(.setup, nil), .emitConnected]

        case .transportDisconnected(let isReconnecting):
            let nextConnection: EasyBLEState
            var shouldConnect: UUID?
            if let id = state.accessoryID {
                if isReconnecting {
                    nextConnection = .connecting
                } else if state.bluetoothPoweredOn {
                    nextConnection = .connecting
                    shouldConnect = id
                } else {
                    nextConnection = .disconnected
                }
            } else {
                nextConnection = .unpaired
            }
            var effects = resetLink(
                &state,
                firstSendError: .disconnected,
                remainingSendError: .disconnected,
                nextConnection: nextConnection
            )
            if let id = shouldConnect {
                effects.append(.connect(id))
            }
            return effects

        case .transportFailed, .wireError:
            return failLink(&state, firstSendError: .disconnected)

        case .enqueueSend(let id, let type, let data):
            guard state.connection == .connected else {
                return [.resolveSend(id, .notConnected)]
            }
            guard !data.isEmpty, data.count <= EasyBLEProtocol.maxMessageSize else {
                return [.resolveSend(id, .invalidPayload)]
            }
            state.sendQueue.append(PendingSend(id: id, type: type, data: data))
            if state.sendQueue.count == 1 {
                return startNextFrame(&state)
            }
            return []

        case .requestChannel:
            guard state.connection == .connected, !state.hasActiveChannel else {
                return []
            }
            return [.write(EasyBLEProtocol.controlFrame(true))]

        case .channelControl(let enabled):
            guard state.hasActiveChannel else { return [] }
            if !enabled {
                state.hasActiveChannel = false
            }
            guard state.connection == .connected else { return [] }
            return [.write(EasyBLEProtocol.controlFrame(enabled))]

        case .wireMessage(let rawType, let data):
            guard let type = EasyBLEMessageType(rawValue: rawType) else {
                return failLink(&state, firstSendError: .disconnected)
            }
            return [
                .write(EasyBLEProtocol.resultFrame(true)),
                .emitMessage(EasyBLEMessage(type: type, data: data)),
            ]

        case .wireChunkReceived:
            return [.write(EasyBLEProtocol.ackFrame)]

        case .wireAck:
            guard state.awaitingChunkAck, !state.sendQueue.isEmpty else {
                return failLink(&state, firstSendError: .disconnected)
            }
            state.awaitingChunkAck = false
            return startNextFrame(&state)

        case .wireResult(let status):
            guard !state.sendQueue.isEmpty, status <= 1 else {
                return failLink(&state, firstSendError: .disconnected)
            }
            if status == 1, state.txOffset < state.sendQueue[0].data.count {
                return failLink(&state, firstSendError: .disconnected)
            }
            let finished = state.sendQueue.removeFirst()
            state.txOffset = 0
            state.awaitingChunkAck = false
            var effects: [LinkEffect] = [
                .setTimer(.result, nil),
                .resolveSend(finished.id, status == 1 ? nil : .rejectedByDevice),
            ]
            if !state.sendQueue.isEmpty {
                effects.append(contentsOf: startNextFrame(&state))
            }
            return effects

        case .wireChannelOffer(let descriptor):
            var effects: [LinkEffect] = []
            if state.hasActiveChannel {
                effects.append(.endChannel)
            }
            state.hasActiveChannel = true
            effects.append(.openChannel(descriptor))
            return effects

        case .wireChannelEvent(let event):
            guard state.hasActiveChannel else { return [] }
            return [.deliverChannelEvent(event)]

        case .timerFired(.setup):
            guard state.connection == .connecting else { return [] }
            return failLink(&state, firstSendError: .timeout)

        case .timerFired(.result):
            guard !state.sendQueue.isEmpty else { return [] }
            return failLink(&state, firstSendError: .timeout)
        }
    }

    private static func startNextFrame(_ state: inout LinkState) -> [LinkEffect] {
        guard let current = state.sendQueue.first else { return [] }
        let frame = EasyBLEProtocol.frame(type: current.type, payload: current.data, offset: state.txOffset)
        state.txOffset += min(EasyBLEProtocol.chunkPayloadSize, current.data.count - state.txOffset)
        state.awaitingChunkAck = state.txOffset < current.data.count
        return [
            .setTimer(.result, EasyBLEProtocol.resultTimeout),
            .write(frame),
        ]
    }

    private static func failLink(_ state: inout LinkState, firstSendError: EasyBLEError) -> [LinkEffect] {
        var effects = resetLink(
            &state,
            firstSendError: firstSendError,
            remainingSendError: .disconnected,
            nextConnection: state.accessoryID == nil ? .unpaired : .disconnected
        )
        effects.append(.disconnect)
        return effects
    }

    private static func resetLink(
        _ state: inout LinkState,
        firstSendError: EasyBLEError,
        remainingSendError: EasyBLEError,
        nextConnection: EasyBLEState
    ) -> [LinkEffect] {
        let wasConnected = state.connection == .connected
        let pending = state.sendQueue
        let hadChannel = state.hasActiveChannel

        state.connection = nextConnection
        state.sendQueue.removeAll()
        state.txOffset = 0
        state.awaitingChunkAck = false
        state.hasActiveChannel = false

        var effects: [LinkEffect] = [
            .setTimer(.setup, nil),
            .setTimer(.result, nil),
            .resetParser,
        ]
        if hadChannel {
            effects.append(.endChannel)
        }
        for (index, item) in pending.enumerated() {
            let error = index == 0 ? firstSendError : remainingSendError
            effects.append(.resolveSend(item.id, error))
        }
        if wasConnected {
            effects.append(.emitDisconnected)
        }
        return effects
    }
}
