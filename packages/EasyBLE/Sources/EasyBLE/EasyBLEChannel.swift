import Foundation
import Observation

public enum EasyBLEChannelEvent: Sendable, Equatable {
    case data(Data)
    case gap(droppedBytes: Int)
    case ended
}

@Observable
public final class EasyBLEIncomingChannel {
    public static let bufferedEventLimit = 256

    public let descriptor: Data
    public private(set) var isAccepted = false
    public private(set) var isEnded = false

    @ObservationIgnored
    private let control: (EasyBLEIncomingChannel, Bool) -> Void
    @ObservationIgnored
    private var continuations: [UUID: AsyncStream<EasyBLEChannelEvent>.Continuation] = [:]

    package init(descriptor: Data, control: @escaping (EasyBLEIncomingChannel, Bool) -> Void) {
        self.descriptor = descriptor
        self.control = control
    }

    public var audioFormat: EasyBLEAudioFormat? {
        EasyBLEAudioFormat(descriptor: descriptor)
    }

    public var events: AsyncStream<EasyBLEChannelEvent> {
        AsyncStream(bufferingPolicy: .bufferingNewest(Self.bufferedEventLimit)) { continuation in
            guard !isEnded else {
                continuation.finish()
                return
            }
            let id = UUID()
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in
                    self?.continuations[id] = nil
                }
            }
        }
    }

    public var bytes: AsyncStream<Data> {
        let source = events
        return AsyncStream(bufferingPolicy: .bufferingNewest(Self.bufferedEventLimit)) { continuation in
            let task = Task {
                for await event in source {
                    if case .data(let data) = event {
                        continuation.yield(data)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Subscribes to channel events before notifying the device so early packets are never missed.
    @discardableResult
    public func accept() -> AsyncStream<EasyBLEChannelEvent> {
        let stream = events
        if !isAccepted, !isEnded {
            isAccepted = true
            control(self, true)
        }
        return stream
    }

    /// Accepts an IMA ADPCM audio channel and yields decoded 16-bit mono PCM chunks,
    /// filling any dropped byte gaps with silence. Returns `nil` if the descriptor is not supported audio.
    public func acceptAudio() -> AsyncStream<[Int16]>? {
        guard let format = audioFormat else { return nil }
        let source = accept()
        let decoder = EasyBLEAdpcmDecoder(format: format)
        return AsyncStream(bufferingPolicy: .bufferingNewest(Self.bufferedEventLimit)) { continuation in
            let task = Task {
                for await event in source {
                    switch event {
                    case .data(let data):
                        let samples = decoder.decode(data)
                        if !samples.isEmpty {
                            continuation.yield(samples)
                        }
                    case .gap(let dropped):
                        let silence = decoder.silence(droppedBytes: dropped)
                        if !silence.isEmpty {
                            continuation.yield(silence)
                        }
                    case .ended:
                        break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func close() {
        guard !isEnded else { return }
        control(self, false)
        end()
    }

    package func deliver(_ event: EasyBLEChannelEvent) {
        guard !isEnded else { return }
        if case .ended = event {
            control(self, false)
            end()
            return
        }
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }

    package func end() {
        guard !isEnded else { return }
        isEnded = true
        for continuation in continuations.values {
            continuation.yield(.ended)
            continuation.finish()
        }
        continuations.removeAll()
    }
}
