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
@testable import NIOSSH
import XCTest

/// Hands every promise to the test.
private final class ManualDelegate: NIOSSHClientUserAuthenticationDelegate {
    var offers: [EventLoopPromise<NIOSSHUserAuthenticationOffer?>] = []
    var challenges: [NIOSSHKeyboardInteractiveChallenge] = []
    var answers: [EventLoopPromise<[String]>] = []

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        self.offers.append(nextChallengePromise)
    }

    func respondToKeyboardInteractiveChallenge(
        _ challenge: NIOSSHKeyboardInteractiveChallenge,
        responsePromise: EventLoopPromise<[String]>
    ) {
        self.challenges.append(challenge)
        self.answers.append(responsePromise)
    }
}

private final class ErrorCollector: ChannelInboundHandler {
    typealias InboundIn = Any
    var errors: [Error] = []

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        self.errors.append(error)
    }
}

/// A whole client connection, with the test in the server's place once the keys are exchanged: the
/// library's own server cannot ask keyboard-interactive questions.
final class KeyboardInteractiveWireTests: XCTestCase {
    private var channel: BackToBackEmbeddedChannel!
    private var delegate: ManualDelegate!
    private var collector: ErrorCollector!
    private var protection: CustomTransportProtection!

    override func setUpWithError() throws {
        // Its "encryption" needs no keys, so the test can write and read packets itself.
        let key = SymmetricKey(size: .bits128)
        self.protection = try CustomTransportProtection(
            initialKeys: .init(
                initialInboundIV: [], initialOutboundIV: [], inboundEncryptionKey: key,
                outboundEncryptionKey: key, inboundMACKey: key, outboundMACKey: key
            ),
            mac: nil
        )
        self.channel = BackToBackEmbeddedChannel()
        self.delegate = ManualDelegate()
        self.collector = ErrorCollector()
        var harness = TestHarness()
        harness.clientAuthDelegate = self.delegate
        harness.transportProtectionAlgoritms = [CustomTransportProtection.self]
        try self.channel.configureWithHarness(harness)
        try self.channel.client.pipeline.addHandler(self.collector).wait()
        try self.channel.activate()
        try self.channel.interactInMemory()
        XCTAssertEqual(self.delegate.offers.count, 1, "the connection is not ready to sign in")
    }

    override func tearDown() {
        try? self.channel.finish()
        self.channel = nil
    }

    private func serverSends(_ message: SSHMessage) throws {
        var packet = ByteBufferAllocator().buffer(capacity: 1024)
        try self.protection.encryptPacket(.init(message: message), to: &packet, sequenceNumber: 0)
        try self.channel.client.writeInbound(IOData.byteBuffer(packet))
        self.channel.run()
    }

    private func clientSent() throws -> [SSHMessage] {
        self.channel.run()
        var bytes = ByteBuffer()
        while case .byteBuffer(var chunk)? = try self.channel.client.readOutbound(as: IOData.self) {
            bytes.writeBuffer(&chunk)
        }
        var messages: [SSHMessage] = []
        while bytes.readableBytes > 0 {
            var payload = try self.protection.decryptAndVerifyRemainingPacket(&bytes, sequenceNumber: 0)
            messages.append(try XCTUnwrap(try payload.readSSHMessage()))
        }
        return messages
    }

    private func offerKeyboardInteractive(_ index: Int) throws {
        self.delegate.offers[index].succeed(.init(username: "foo", keyboardInteractive: .init()))
        let sent = try self.clientSent()
        guard sent.count == 1, case .userAuthRequest(let request) = sent[0],
              case .keyboardInteractive = request.method else {
            return XCTFail("expected one keyboard-interactive request")
        }
    }

    private func question(_ prompt: String) -> SSHMessage {
        .userAuthInfoRequest(.init(name: "", instruction: "", languageTag: "", prompts: [.init(prompt: prompt, echo: false)]))
    }

    private let refusal = SSHMessage.userAuthFailure(.init(authentications: ["keyboard-interactive"], partialSuccess: false))

    func testTwoQuestionsThenSuccess() throws {
        try self.offerKeyboardInteractive(0)
        for (index, prompt) in ["Password: ", "Code: "].enumerated() {
            try self.serverSends(self.question(prompt))
            XCTAssertEqual(self.delegate.challenges.last?.prompts, [.init(prompt: prompt, echo: false)])
            XCTAssertEqual(try self.clientSent(), [])
            self.delegate.answers[index].succeed(["answer \(index)"])
            XCTAssertEqual(try self.clientSent(), [.userAuthInfoResponse(.init(responses: ["answer \(index)"]))])
        }
        try self.serverSends(.userAuthSuccess)
        XCTAssertEqual(self.collector.errors.count, 0)
        XCTAssertNoThrow(try self.channel.createNewChannel())
        XCTAssertEqual(try self.clientSent().count, 1, "signed in, so a channel can be opened")
    }

    func testLateAnswersAfterARefusalChangeNothing() throws {
        for late in [Result<[String], Error>.success(["late"]), .failure(CancellationError())] {
            let index = self.delegate.answers.count
            try self.offerKeyboardInteractive(index)
            try self.serverSends(self.question("Code: "))
            try self.serverSends(self.refusal)
            self.delegate.answers[index].completeWith(late)
            XCTAssertEqual(try self.clientSent(), [])
            XCTAssertEqual(self.collector.errors.count, 0)
        }
        // The connection still signs in.
        try self.offerKeyboardInteractive(2)
        try self.serverSends(self.question("Code: "))
        self.delegate.answers[2].succeed(["in time"])
        XCTAssertEqual(try self.clientSent(), [.userAuthInfoResponse(.init(responses: ["in time"]))])
    }

    func testQuestionWithdrawnAfterSuccessLeavesTheConnectionAlone() throws {
        try self.offerKeyboardInteractive(0)
        try self.serverSends(self.question("Code: "))
        try self.serverSends(.userAuthSuccess)
        self.delegate.answers[0].fail(CancellationError())
        XCTAssertEqual(try self.clientSent(), [])
        XCTAssertEqual(self.collector.errors.count, 0)
    }

    func testWithdrawingAStandingQuestionIsReported() throws {
        try self.offerKeyboardInteractive(0)
        try self.serverSends(self.question("Code: "))
        self.delegate.answers[0].fail(CancellationError())
        XCTAssertEqual(try self.clientSent(), [])
        XCTAssertTrue(self.collector.errors.first is CancellationError)
    }
}
