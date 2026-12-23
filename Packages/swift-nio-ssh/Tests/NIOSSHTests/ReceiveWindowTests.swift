//===----------------------------------------------------------------------===//
//
// This source file is an addition made in the Hostdeck copy of swift-nio-ssh.
//
// Licensed under Apache License v2.0
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import Crypto
import NIOCore
import NIOEmbedded
import XCTest

@testable import NIOSSH

/// The sizes a channel advertises: the largest packet it takes, and how much it lets arrive unread.
final class ReceiveWindowTests: XCTestCase {
    private typealias Harness = ChildChannelMultiplexerTests.TestHarness

    private let defaultWindow = UInt32(1 << 17)
    private let raisedWindow = UInt32(8 << 20)

    private func harness(_ initializer: SSHChildChannel.Initializer? = nil) -> Harness {
        let delegate = DummyDelegate()
        let multiplexer = SSHChannelMultiplexer(delegate: delegate, allocator: delegate.allocator, childChannelInitializer: initializer)
        return Harness(delegate: delegate, multiplexer: multiplexer)
    }

    /// Opens a channel which the peer confirms. Nothing is read from it unless asked.
    private func openChannel(_ harness: Harness) throws -> (channel: Channel, localID: UInt32) {
        var childChannel: Channel?
        harness.multiplexer.createChildChannel(channelType: .session) { channel, _ in
            childChannel = channel
            return channel.setOption(ChannelOptions.autoRead, value: false)
        }
        let channel = try XCTUnwrap(childChannel)

        let open = try self.channelOpen(harness.flushedMessages.last)
        try harness.multiplexer.receiveMessage(.channelOpenConfirmation(.init(recipientChannel: open.senderChannel,
                                                                              senderChannel: 1,
                                                                              initialWindowSize: self.defaultWindow,
                                                                              maximumPacketSize: 1 << 15)))
        return (channel, open.senderChannel)
    }

    private func channelOpen(_ message: SSHMessage?) throws -> SSHMessage.ChannelOpenMessage {
        var open: SSHMessage.ChannelOpenMessage?
        if case .some(.channelOpen(let sent)) = message {
            open = sent
        }
        return try XCTUnwrap(open, "Not a channel open: \(String(describing: message))")
    }

    private func windowAdjusts(_ harness: Harness) -> [UInt32] {
        harness.flushedMessages.compactMap { message in
            guard case .channelWindowAdjust(let adjust) = message else { return nil }
            return adjust.bytesToAdd
        }
    }

    private func data(_ localID: UInt32, count: Int) -> SSHMessage {
        .channelData(.init(recipientChannel: localID, data: ByteBuffer(repeating: 0x61, count: count)))
    }

    func testAdvertisesAPacketSizeItAccepts() throws {
        let harness = self.harness { channel, _ in channel.eventLoop.makeSucceededFuture(()) }
        defer { harness.finish() }

        _ = try self.openChannel(harness)
        let open = try self.channelOpen(harness.flushedMessages.first)
        XCTAssertEqual(open.maximumPacketSize, 32768)
        XCTAssertEqual(open.initialWindowSize, self.defaultWindow)

        try harness.multiplexer.receiveMessage(.channelOpen(.init(type: .session,
                                                                  senderChannel: 2,
                                                                  initialWindowSize: self.defaultWindow,
                                                                  maximumPacketSize: 1 << 15)))
        harness.eventLoop.run()
        guard case .some(.channelOpenConfirmation(let confirmation)) = harness.flushedMessages.last else {
            return XCTFail("No channel open confirmation was sent")
        }
        XCTAssertEqual(confirmation.maximumPacketSize, 32768)
        XCTAssertEqual(confirmation.initialWindowSize, self.defaultWindow)
    }

    func testLargestAdvertisedDataPacketIsAccepted() throws {
        let harness = self.harness()
        defer { harness.finish() }

        _ = try self.openChannel(harness)
        let open = try self.channelOpen(harness.flushedMessages.first)

        let keys = NIOSSHSessionKeys(initialInboundIV: .init(repeating: 1, count: 12),
                                     initialOutboundIV: .init(repeating: 2, count: 12),
                                     inboundEncryptionKey: SymmetricKey(size: .bits256),
                                     outboundEncryptionKey: SymmetricKey(size: .bits256),
                                     inboundMACKey: SymmetricKey(size: .bits256),
                                     outboundMACKey: SymmetricKey(size: .bits256))
        let peerKeys = NIOSSHSessionKeys(initialInboundIV: keys.initialOutboundIV,
                                         initialOutboundIV: keys.initialInboundIV,
                                         inboundEncryptionKey: keys.outboundEncryptionKey,
                                         outboundEncryptionKey: keys.inboundEncryptionKey,
                                         inboundMACKey: keys.outboundMACKey,
                                         outboundMACKey: keys.inboundMACKey)

        var serializer = SSHPacketSerializer()
        var parser = SSHPacketParser(allocator: ByteBufferAllocator())
        var buffer = ByteBufferAllocator().buffer(capacity: 1024)

        try serializer.serialize(message: .version("SSH-2.0-SwiftSSH_1.0"), to: &buffer)
        parser.append(bytes: &buffer)
        _ = try parser.nextPacket()

        serializer.addEncryption(try AES256GCMOpenSSHTransportProtection(initialKeys: peerKeys, mac: nil))
        parser.addEncryption(try AES256GCMOpenSSHTransportProtection(initialKeys: keys, mac: nil))

        let message = self.data(0, count: Int(open.maximumPacketSize))
        buffer.clear()
        try serializer.serialize(message: message, to: &buffer)
        parser.append(bytes: &buffer)
        XCTAssertEqual(try parser.nextPacket(), message)
    }

    func testSubsystemChannelRaisesItsWindow() throws {
        let harness = self.harness()
        defer { harness.finish() }

        harness.multiplexer.setReceiveWindow(self.raisedWindow, forSubsystem: "sftp")
        let (channel, localID) = try self.openChannel(harness)
        XCTAssertEqual(self.windowAdjusts(harness), [])

        let sent = harness.flushedMessages.count
        channel.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true), promise: nil)

        XCTAssertEqual(harness.flushedMessages.count, sent + 2)
        guard case .some(.channelRequest) = harness.flushedMessage(sent),
              case .some(.channelWindowAdjust(let adjust)) = harness.flushedMessage(sent + 1)
        else {
            return XCTFail("Expected the request and then the adjust, got \(harness.flushedMessages)")
        }
        XCTAssertEqual(adjust.recipientChannel, 1)
        XCTAssertEqual(adjust.bytesToAdd, self.raisedWindow - self.defaultWindow)

        // Far more than the window the channel was opened with, none of it read.
        for _ in 0 ..< 8 {
            try harness.multiplexer.receiveMessage(self.data(localID, count: 1 << 15))
        }
        XCTAssertTrue(channel.isActive)
        XCTAssertEqual(harness.flushedMessages.count, sent + 2)
    }

    /// Through the handler and both ends of a connection, so the adjust is one a peer acts on.
    func testHandlerLetsTheServerSendMoreThanTheOpeningWindow() throws {
        let connection = BackToBackEmbeddedChannel()
        defer { XCTAssertNoThrow(try connection.finish()) }
        try connection.configureWithHarness(TestHarness())
        try connection.activate()
        try connection.interactInMemory()

        try XCTUnwrap(connection.clientSSHHandler).setReceiveWindow(self.raisedWindow, forSubsystem: "sftp")

        var childChannel: Channel?
        connection.clientSSHHandler?.createChannel { channel, _ in
            childChannel = channel
            return channel.setOption(ChannelOptions.autoRead, value: false)
        }
        let client = try XCTUnwrap(childChannel)
        try connection.interactInMemory()
        let server = try XCTUnwrap(connection.activeServerChannels.first)

        client.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: false), promise: nil)
        try connection.interactInMemory()

        var sent = false
        let payload = ByteBuffer(repeating: 0x61, count: 1 << 20)
        server.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(payload))).whenSuccess { sent = true }
        try connection.interactInMemory()
        XCTAssertTrue(sent)

        client.close(promise: nil)
        try connection.interactInMemory()
    }

    func testOtherChannelsKeepTheirWindow() throws {
        let harness = self.harness()
        defer { harness.finish() }

        harness.multiplexer.setReceiveWindow(self.raisedWindow, forSubsystem: "sftp")
        // Not above what the channel already has.
        harness.multiplexer.setReceiveWindow(self.defaultWindow, forSubsystem: "small")

        let requests: [Any] = [
            SSHChannelRequestEvent.ExecRequest(command: "sftp", wantReply: true),
            SSHChannelRequestEvent.ShellRequest(wantReply: true),
            SSHChannelRequestEvent.SubsystemRequest(subsystem: "netconf", wantReply: true),
            SSHChannelRequestEvent.SubsystemRequest(subsystem: "small", wantReply: true),
        ]
        for request in requests {
            let (channel, _) = try self.openChannel(harness)
            channel.triggerUserOutboundEvent(request, promise: nil)
            guard case .some(.channelRequest) = harness.flushedMessages.last else {
                return XCTFail("Expected only the request for \(request)")
            }
        }
        XCTAssertEqual(self.windowAdjusts(harness), [])
    }

    func testClosedChannelSendsNoWindow() throws {
        let harness = self.harness()
        defer { harness.finish() }

        harness.multiplexer.setReceiveWindow(self.raisedWindow, forSubsystem: "sftp")
        let (channel, _) = try self.openChannel(harness)

        channel.close(promise: nil)
        channel.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true), promise: nil)
        XCTAssertEqual(self.windowAdjusts(harness), [])
    }

    func testRaiseTargetKeepsBufferedBytesAccounted() throws {
        var manager = ChildChannelWindowManager(targetWindowSize: 100)
        try manager.bufferFlowControlledBytes(80)

        XCTAssertNil(manager.raiseTarget(to: 100))
        XCTAssertNil(manager.raiseTarget(to: 50))
        XCTAssertEqual(manager.raiseTarget(to: 1000)?.rawValue, 900)
        XCTAssertEqual(manager.targetWindowSize, 1000)

        // The peer has what was left of the old window and the increment, and not a byte more.
        try manager.bufferFlowControlledBytes(920)
        XCTAssertThrowsError(try manager.bufferFlowControlledBytes(1))

        // Delivering everything gives the whole of the new window back.
        XCTAssertEqual(manager.unbufferBytes(1000)?.rawValue, 1000)
    }
}
