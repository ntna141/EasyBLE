import Foundation
import Testing
@testable import EasyBLE

private func allFrames(type: EasyBLEMessageType, payload: Data) -> [Data] {
    var frames: [Data] = []
    var offset = 0
    while offset < payload.count {
        frames.append(EasyBLEProtocol.frame(type: type, payload: payload, offset: offset))
        offset += min(EasyBLEProtocol.chunkPayloadSize, payload.count - offset)
    }
    return frames
}

private func dataFrame(flags: UInt8, payload: Data) -> Data {
    var frame = Data([EasyBLEProtocol.data, flags, UInt8(payload.count & 0xFF), UInt8(payload.count >> 8)])
    frame.append(payload)
    return frame
}

@Test func parserReassemblesSplitFrames() {
    let payload = Data((0..<4_000).map { UInt8($0 & 0xFF) })
    let framed = allFrames(type: .image, payload: payload).reduce(into: Data()) { $0.append($1) }
    let parser = StreamParser()
    var got: Data?
    parser.onMessage = { _, data in got = data }
    parser.append(framed.prefix(10))
    #expect(got == nil)
    parser.append(Data(framed.dropFirst(10)))
    #expect(got == payload)
}

@Test func parserReadsResult() {
    let parser = StreamParser()
    var status: UInt8?
    parser.onResult = { status = $0 }
    parser.append(EasyBLEProtocol.resultFrame(true))
    #expect(status == 1)
}

@Test func parserReadsResultBetweenChunks() {
    let payload = Data((0..<4_000).map { UInt8($0 & 0xFF) })
    let frames = allFrames(type: .image, payload: payload)
    #expect(frames.count == 2)
    let parser = StreamParser()
    var status: UInt8?
    var got: Data?
    parser.onResult = { status = $0 }
    parser.onMessage = { _, data in got = data }
    parser.append(frames[0])
    parser.append(EasyBLEProtocol.resultFrame(true))
    parser.append(frames[1])
    #expect(status == 1)
    #expect(got == payload)
}

@Test func parserReportsChunkBoundariesBeforeFinalChunk() {
    let payload = Data((0..<7_000).map { UInt8($0 & 0xFF) })
    let frames = allFrames(type: .image, payload: payload)
    #expect(frames.count == 3)
    let parser = StreamParser()
    var chunks = 0
    var got: Data?
    parser.onChunk = { chunks += 1 }
    parser.onMessage = { _, data in got = data }
    for frame in frames {
        parser.append(frame)
    }
    #expect(chunks == 2)
    #expect(got == payload)
}

@Test func parserReadsAckBetweenChunks() {
    let payload = Data((0..<4_000).map { UInt8($0 & 0xFF) })
    let frames = allFrames(type: .text, payload: payload)
    let parser = StreamParser()
    var acks = 0
    var got: Data?
    parser.onAck = { acks += 1 }
    parser.onMessage = { _, data in got = data }
    parser.append(frames[0])
    parser.append(EasyBLEProtocol.ackFrame)
    parser.append(frames[1])
    #expect(acks == 1)
    #expect(got == payload)
}

@Test func parserReportsUnknownOpcode() {
    let parser = StreamParser()
    var failed = false
    parser.onError = { failed = true }
    parser.append(Data([0xFF]))
    #expect(failed)
}

@Test func parserReportsContinueWithoutBegin() {
    let parser = StreamParser()
    var failed = false
    parser.onError = { failed = true }
    parser.append(Data([EasyBLEProtocol.continueOpcode, 0x01, 0x00, 0xAA]))
    #expect(failed)
}

@Test func parserDecodesChannelFramesSplitAcrossAppends() {
    let descriptor = Data([0x01, 0x01, 0x80, 0x3E, 0x00, 0x00, 0x00, 0x01])
    let payload = Data((0..<240).map { UInt8($0 & 0xFF) })
    var stream = dataFrame(flags: EasyBLEProtocol.dataFlagHeader, payload: descriptor)
    stream.append(dataFrame(flags: 0, payload: payload))
    stream.append(dataFrame(flags: EasyBLEProtocol.dataFlagGap, payload: Data([0x10, 0x00]) + payload.prefix(100)))
    stream.append(dataFrame(flags: EasyBLEProtocol.dataFlagEnd, payload: Data()))

    let parser = StreamParser()
    var header: Data?
    var events: [EasyBLEChannelEvent] = []
    parser.onChannelHeader = { header = $0 }
    parser.onChannelEvent = { events.append($0) }
    for byte in stream {
        parser.append(Data([byte]))
    }

    #expect(header == descriptor)
    #expect(events.count == 4)
    if case .data(let data) = events[0] { #expect(data == payload) } else { Issue.record("expected data") }
    if case .gap(let dropped) = events[1] { #expect(dropped == 16) } else { Issue.record("expected gap") }
    if case .data(let data) = events[2] { #expect(data == payload.prefix(100)) } else { Issue.record("expected data") }
    if case .ended = events[3] {} else { Issue.record("expected ended") }
}

@Test func parserReadsChannelFrameBetweenChunks() {
    let payload = Data((0..<4_000).map { UInt8($0 & 0xFF) })
    let frames = allFrames(type: .image, payload: payload)
    let parser = StreamParser()
    var channelEvents = 0
    var got: Data?
    parser.onChannelEvent = { _ in channelEvents += 1 }
    parser.onMessage = { _, data in got = data }
    parser.append(frames[0])
    parser.append(dataFrame(flags: 0, payload: Data(repeating: 0xAB, count: 240)))
    parser.append(frames[1])
    #expect(channelEvents == 1)
    #expect(got == payload)
}

@Test func parserRejectsOversizedDataFrame() {
    let parser = StreamParser()
    var failed = false
    parser.onError = { failed = true }
    parser.append(Data([EasyBLEProtocol.data, 0x00, 0xF1, 0x00]))
    #expect(failed)
}

@Test func parserRejectsShortGapFrame() {
    let parser = StreamParser()
    var failed = false
    parser.onError = { failed = true }
    parser.append(dataFrame(flags: EasyBLEProtocol.dataFlagGap, payload: Data([0x01])))
    #expect(failed)
}

@Test func controlFrameEncodesEnable() {
    #expect(EasyBLEProtocol.controlFrame(true) == Data([0x08, 0x01]))
    #expect(EasyBLEProtocol.controlFrame(false) == Data([0x08, 0x00]))
}

@Test func incomingChannelFansOutAndEnds() async {
    var controls: [Bool] = []
    let channel = EasyBLEIncomingChannel(descriptor: Data()) { _, enabled in
        controls.append(enabled)
    }
    let first = channel.events
    let second = channel.bytes
    channel.accept()
    channel.accept()
    channel.deliver(.gap(droppedBytes: 480))
    channel.deliver(.data(Data([1, 2, 3])))
    channel.deliver(.ended)
    channel.deliver(.data(Data([4])))

    var firstEvents: [EasyBLEChannelEvent] = []
    for await event in first {
        firstEvents.append(event)
    }
    var secondBytes: [Data] = []
    for await data in second {
        secondBytes.append(data)
    }

    #expect(controls == [true, false])
    #expect(firstEvents.count == 3)
    if case .gap(let dropped) = firstEvents[0] { #expect(dropped == 480) } else { Issue.record("expected gap") }
    if case .data(let data) = firstEvents[1] { #expect(data == Data([1, 2, 3])) } else { Issue.record("expected data") }
    if case .ended = firstEvents[2] {} else { Issue.record("expected ended") }
    #expect(secondBytes == [Data([1, 2, 3])])
    #expect(channel.isEnded)
    channel.close()
    #expect(controls == [true, false])
}

@Test func incomingChannelAcknowledgesDeviceEndOnce() {
    var controls: [Bool] = []
    let channel = EasyBLEIncomingChannel(descriptor: Data()) { _, enabled in
        controls.append(enabled)
    }
    channel.deliver(.ended)
    channel.deliver(.ended)
    channel.close()
    #expect(controls == [false])
    #expect(channel.isEnded)
}

@Test func incomingChannelDoesNotAcknowledgeAfterLocalClose() {
    var controls: [Bool] = []
    let channel = EasyBLEIncomingChannel(descriptor: Data()) { _, enabled in
        controls.append(enabled)
    }
    channel.accept()
    channel.close()
    channel.deliver(.ended)
    #expect(controls == [true, false])
}

@Test func incomingChannelCloseSendsControlOnce() {
    var controls: [Bool] = []
    let channel = EasyBLEIncomingChannel(descriptor: Data()) { _, enabled in
        controls.append(enabled)
    }
    channel.close()
    channel.accept()
    channel.close()
    #expect(controls == [false])
    #expect(channel.isEnded)
    #expect(!channel.isAccepted)
}

@Test func incomingChannelDropsOldestWhenConsumerStalls() async {
    let channel = EasyBLEIncomingChannel(descriptor: Data()) { _, _ in }
    let stream = channel.events
    for index in 0..<(EasyBLEIncomingChannel.bufferedEventLimit + 10) {
        channel.deliver(.data(Data([UInt8(index & 0xFF)])))
    }
    channel.end()
    var count = 0
    for await _ in stream {
        count += 1
    }
    #expect(count == EasyBLEIncomingChannel.bufferedEventLimit)
}

@Test func incomingChannelAcceptSubscribesBeforeControl() async {
    var channel: EasyBLEIncomingChannel!
    channel = EasyBLEIncomingChannel(descriptor: Data()) { _, enabled in
        if enabled {
            // Simulate a packet arriving synchronously during accept()
            channel.deliver(.data(Data([0x42])))
        }
    }
    let stream = channel.accept()
    channel.deliver(.ended)
    var events: [EasyBLEChannelEvent] = []
    for await event in stream {
        events.append(event)
    }
    #expect(events == [.data(Data([0x42])), .ended])
}

@Test func incomingChannelAcceptAudioDecodesAdpcmAndGaps() async {
    // IMA ADPCM, 1 ch, 16000 Hz, 4 samples/block -> 4-byte header + 2-byte payload = 6 bytes/block
    let descriptor = Data([0x01, 0x01, 0x80, 0x3E, 0x00, 0x00, 0x04, 0x00])
    var controls: [Bool] = []
    let channel = EasyBLEIncomingChannel(descriptor: descriptor) { _, enabled in
        controls.append(enabled)
    }
    #expect(channel.audioFormat == EasyBLEAudioFormat(descriptor: descriptor))
    #expect(channel.audioFormat?.sampleRate == 16_000)
    #expect(channel.audioFormat?.blockBytes == 6)

    let pcmStream = channel.acceptAudio()
    #expect(pcmStream != nil)
    // One silent ADPCM block (predictor=0, stepIndex=0, reserved=0, 4 zero nibbles)
    channel.deliver(.data(Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00])))
    // Drop 1 block -> 4 silence samples
    channel.deliver(.gap(droppedBytes: 6))
    channel.deliver(.ended)

    var chunks: [[Int16]] = []
    for await chunk in pcmStream! {
        chunks.append(chunk)
    }
    #expect(controls == [true, false])
    #expect(chunks.count == 2)
    #expect(chunks[0].count == 4)
    #expect(chunks[1] == [0, 0, 0, 0])
}

@Test func incomingChannelAcceptAudioReturnsNilForNonAudioDescriptor() {
    let channel = EasyBLEIncomingChannel(descriptor: Data([0x99])) { _, _ in }
    #expect(channel.audioFormat == nil)
    #expect(channel.acceptAudio() == nil)
    #expect(!channel.isAccepted)
}

@Test func stateMachineConnectsAndQueuesSends() {
    var state = LinkState()
    let id = UUID()

    #expect(LinkStateMachine.reduce(state: &state, input: .accessoryAvailable(id)) == [])
    #expect(state.connection == .disconnected)

    #expect(LinkStateMachine.reduce(state: &state, input: .bluetoothStateChanged(poweredOn: true)) == [
        .connect(id),
    ])
    #expect(state.connection == .connecting)

    #expect(LinkStateMachine.reduce(state: &state, input: .transportConnected) == [
        .resetParser,
        .setTimer(.setup, EasyBLEProtocol.setupTimeout),
    ])
    #expect(LinkStateMachine.reduce(state: &state, input: .transportReady) == [
        .setTimer(.setup, nil),
        .emitConnected,
    ])
    #expect(state.connection == .connected)

    // Enqueue two sends back to back: first goes out immediately, second queues
    let send1 = UUID()
    let send2 = UUID()
    let data1 = Data("one".utf8)
    let data2 = Data([0xAA, 0xBB])

    let effects1 = LinkStateMachine.reduce(state: &state, input: .enqueueSend(id: send1, type: .text, data: data1))
    #expect(effects1 == [
        .setTimer(.result, EasyBLEProtocol.resultTimeout),
        .write(EasyBLEProtocol.frame(type: .text, payload: data1, offset: 0)),
    ])
    #expect(state.isSending)

    let effects2 = LinkStateMachine.reduce(state: &state, input: .enqueueSend(id: send2, type: .binary, data: data2))
    #expect(effects2 == [])
    #expect(state.sendQueue.count == 2)

    // Device accepts send1 -> resolves send1 and immediately starts send2
    let effects3 = LinkStateMachine.reduce(state: &state, input: .wireResult(1))
    #expect(effects3 == [
        .setTimer(.result, nil),
        .resolveSend(send1, nil),
        .setTimer(.result, EasyBLEProtocol.resultTimeout),
        .write(EasyBLEProtocol.frame(type: .binary, payload: data2, offset: 0)),
    ])
    #expect(state.sendQueue.count == 1)

    // Device rejects send2 -> resolves send2 with rejectedByDevice
    let effects4 = LinkStateMachine.reduce(state: &state, input: .wireResult(0))
    #expect(effects4 == [
        .setTimer(.result, nil),
        .resolveSend(send2, .rejectedByDevice),
    ])
    #expect(!state.isSending)
}

@Test func stateMachineMultiChunkSendAndTimeout() {
    var state = LinkState()
    let accessoryID = UUID()
    _ = LinkStateMachine.reduce(state: &state, input: .accessoryAvailable(accessoryID))
    _ = LinkStateMachine.reduce(state: &state, input: .bluetoothStateChanged(poweredOn: true))
    _ = LinkStateMachine.reduce(state: &state, input: .transportReady)

    let big = Data(repeating: 0x5A, count: EasyBLEProtocol.chunkPayloadSize + 10)
    let id1 = UUID()
    let id2 = UUID()

    let first = LinkStateMachine.reduce(state: &state, input: .enqueueSend(id: id1, type: .image, data: big))
    #expect(first == [
        .setTimer(.result, EasyBLEProtocol.resultTimeout),
        .write(EasyBLEProtocol.frame(type: .image, payload: big, offset: 0)),
    ])
    #expect(state.awaitingChunkAck)

    _ = LinkStateMachine.reduce(state: &state, input: .enqueueSend(id: id2, type: .text, data: Data("next".utf8)))

    let second = LinkStateMachine.reduce(state: &state, input: .wireAck)
    #expect(second == [
        .setTimer(.result, EasyBLEProtocol.resultTimeout),
        .write(EasyBLEProtocol.frame(type: .image, payload: big, offset: EasyBLEProtocol.chunkPayloadSize)),
    ])
    #expect(!state.awaitingChunkAck)

    // Timeout on id1 fails id1 with .timeout and queued id2 with .disconnected
    let timedOut = LinkStateMachine.reduce(state: &state, input: .timerFired(.result))
    #expect(timedOut == [
        .setTimer(.setup, nil),
        .setTimer(.result, nil),
        .resetParser,
        .resolveSend(id1, .timeout),
        .resolveSend(id2, .disconnected),
        .emitDisconnected,
        .disconnect,
    ])
    #expect(state.connection == .disconnected)
    #expect(!state.isSending)
}

@Test func stateMachineValidatesSendPreconditionsAndReceivesBinary() {
    var state = LinkState()
    let id1 = UUID()
    #expect(LinkStateMachine.reduce(state: &state, input: .enqueueSend(id: id1, type: .text, data: Data("a".utf8))) == [
        .resolveSend(id1, .notConnected),
    ])

    _ = LinkStateMachine.reduce(state: &state, input: .accessoryAvailable(UUID()))
    _ = LinkStateMachine.reduce(state: &state, input: .transportReady)

    let id2 = UUID()
    #expect(LinkStateMachine.reduce(state: &state, input: .enqueueSend(id: id2, type: .binary, data: Data())) == [
        .resolveSend(id2, .invalidPayload),
    ])

    let payload = Data([0x01, 0x02, 0x03])
    #expect(LinkStateMachine.reduce(state: &state, input: .wireMessage(rawType: EasyBLEMessageType.binary.rawValue, data: payload)) == [
        .write(EasyBLEProtocol.resultFrame(true)),
        .emitMessage(EasyBLEMessage(type: .binary, data: payload)),
    ])
}

@Test func stateMachineChannelLifecycleAndDisconnectCleanup() {
    var state = LinkState()
    let accessoryID = UUID()
    _ = LinkStateMachine.reduce(state: &state, input: .accessoryAvailable(accessoryID))
    _ = LinkStateMachine.reduce(state: &state, input: .bluetoothStateChanged(poweredOn: true))
    _ = LinkStateMachine.reduce(state: &state, input: .transportReady)

    #expect(LinkStateMachine.reduce(state: &state, input: .requestChannel) == [
        .write(EasyBLEProtocol.controlFrame(true)),
    ])

    let descriptor = Data([1, 2, 3])
    #expect(LinkStateMachine.reduce(state: &state, input: .wireChannelOffer(descriptor)) == [
        .openChannel(descriptor),
    ])
    #expect(state.hasActiveChannel)

    #expect(LinkStateMachine.reduce(state: &state, input: .channelControl(enabled: true)) == [
        .write(EasyBLEProtocol.controlFrame(true)),
    ])

    // Disconnect ends channel and triggers reconnect
    let disconnected = LinkStateMachine.reduce(state: &state, input: .transportDisconnected(isReconnecting: false))
    #expect(disconnected == [
        .setTimer(.setup, nil),
        .setTimer(.result, nil),
        .resetParser,
        .endChannel,
        .emitDisconnected,
        .connect(accessoryID),
    ])
    #expect(!state.hasActiveChannel)
    #expect(state.connection == .connecting)
}
