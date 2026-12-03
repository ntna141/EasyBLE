import Foundation

public enum EasyBLEMessageType: UInt8, Sendable {
    case text = 0x01
    case image = 0x02
    case binary = 0x03
}

public struct EasyBLEMessage: Sendable, Equatable {
    public var type: EasyBLEMessageType
    public var data: Data

    public init(type: EasyBLEMessageType, data: Data) {
        self.type = type
        self.data = data
    }

    public var text: String? {
        type == .text ? String(data: data, encoding: .utf8) : nil
    }
}

public enum EasyBLEState: Sendable, Equatable {
    case unpaired
    case disconnected
    case connecting
    case connected
}

public enum EasyBLEError: Error, Sendable, Equatable {
    case notConnected
    case invalidPayload
    case rejectedByDevice
    case disconnected
    case timeout
}

public enum EasyBLEEvent: Sendable {
    case connected
    case disconnected
    case message(EasyBLEMessage)
    case channelOpened(EasyBLEIncomingChannel)
}
