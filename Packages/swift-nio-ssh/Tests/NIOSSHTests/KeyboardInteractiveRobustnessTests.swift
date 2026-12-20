//===----------------------------------------------------------------------===//
//
// This source file is an addition made in the Hostdeck copy of swift-nio-ssh.
//
// Licensed under Apache License v2.0
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import NIOCore
import NIOEmbedded
@testable import NIOSSH
import XCTest

/// Offers keyboard-interactive and leaves every challenge unanswered until the test answers it.
private final class SlowDelegate: NIOSSHClientUserAuthenticationDelegate {
    var pending: [EventLoopPromise<[String]>] = []
    var partialSuccess: [Bool] = []

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        nextChallengePromise.succeed(.init(username: "foo", keyboardInteractive: .init()))
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        partialSuccess: Bool,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        self.partialSuccess.append(partialSuccess)
        self.nextAuthenticationType(availableMethods: availableMethods, nextChallengePromise: nextChallengePromise)
    }

    func respondToKeyboardInteractiveChallenge(
        _ challenge: NIOSSHKeyboardInteractiveChallenge,
        responsePromise: EventLoopPromise<[String]>
    ) {
        self.pending.append(responsePromise)
    }
}

/// Forwards only the first request, like a wrapper that knows nothing of later steps.
private final class FirstRequestOnlyDelegate: NIOSSHClientUserAuthenticationDelegate {
    let next: NIOSSHClientUserAuthenticationDelegate
    var calls = 0

    init(next: NIOSSHClientUserAuthenticationDelegate) {
        self.next = next
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        self.calls += 1
        var offer = NIOSSHUserAuthenticationOffer(username: "foo", serviceName: "", offer: .none)
        offer.followUpDelegate = self.next
        nextChallengePromise.succeed(offer)
    }
}

final class KeyboardInteractiveRobustnessTests: XCTestCase {
    private let loop = EmbeddedEventLoop()
    private let question = SSHMessage.UserAuthInfoRequestMessage(
        name: "", instruction: "", languageTag: "", prompts: [.init(prompt: "Code: ", echo: false)]
    )

    private func startedMachine(_ delegate: NIOSSHClientUserAuthenticationDelegate) throws -> UserAuthenticationStateMachine {
        var machine = UserAuthenticationStateMachine(
            role: .client(.init(userAuthDelegate: delegate, serverAuthDelegate: AcceptAllHostKeysDelegate())),
            loop: self.loop,
            sessionID: ByteBuffer(string: "session")
        )
        machine.sendServiceRequest(machine.beginAuthentication()!)
        let first = try machine.receiveServiceAccept(.init(service: "ssh-userauth"))!
        self.loop.run()
        machine.sendUserAuthRequest(try first.wait()!)
        return machine
    }

    func testAnswerAfterTheServerGaveUpIsNotSent() throws {
        let delegate = SlowDelegate()
        var machine = try self.startedMachine(delegate)
        let answer = try machine.receiveUserAuthInfoRequest(self.question)!

        let next = try machine.receiveUserAuthFailure(
            .init(authentications: ["keyboard-interactive"], partialSuccess: false))!
        self.loop.run()
        machine.sendUserAuthRequest(try next.wait()!)
        let second = try machine.receiveUserAuthInfoRequest(self.question)!

        delegate.pending[0].succeed(["late"])
        delegate.pending[1].succeed(["in time"])
        self.loop.run()
        XCTAssertNil(try answer.wait())
        XCTAssertEqual(try second.wait(), .init(responses: ["in time"]))
    }

    func testAnswerAfterSuccessIsNotSent() throws {
        let delegate = SlowDelegate()
        var machine = try self.startedMachine(delegate)
        let answer = try machine.receiveUserAuthInfoRequest(self.question)!
        try machine.receiveUserAuthSuccess()
        delegate.pending[0].succeed(["late"])
        self.loop.run()
        XCTAssertNil(try answer.wait())
    }

    func testSecondQuestionBeforeTheAnswerIsAProtocolViolation() throws {
        let delegate = SlowDelegate()
        var machine = try self.startedMachine(delegate)
        let first = try machine.receiveUserAuthInfoRequest(self.question)!
        XCTAssertThrowsError(try machine.receiveUserAuthInfoRequest(self.question)) { error in
            XCTAssertEqual((error as? NIOSSHError)?.type, .protocolViolation)
        }
        delegate.pending[0].succeed(["code"])
        self.loop.run()
        XCTAssertNil(try first.wait())
    }

    func testFollowUpDelegateTakesOver() throws {
        let slow = SlowDelegate()
        let wrapper = FirstRequestOnlyDelegate(next: slow)
        var machine = try self.startedMachine(wrapper)

        let next = try machine.receiveUserAuthFailure(
            .init(authentications: ["keyboard-interactive"], partialSuccess: true))!
        self.loop.run()
        let request = try XCTUnwrap(try next.wait())
        XCTAssertEqual(request.method, .keyboardInteractive(.init(languageTag: "", submethods: "")))
        machine.sendUserAuthRequest(request)
        XCTAssertEqual(wrapper.calls, 1)
        XCTAssertEqual(slow.partialSuccess, [true])

        let answer = try machine.receiveUserAuthInfoRequest(self.question)!
        slow.pending[0].succeed(["123456"])
        self.loop.run()
        XCTAssertEqual(try answer.wait(), .init(responses: ["123456"]))
    }

    func testCountLargerThanTheMessageIsRefusedBeforeReading() {
        let tenBytes = ByteBuffer(repeating: 0, count: 10)
        XCTAssertTrue(tenBytes.canHold(0, itemsOfAtLeast: 5))
        XCTAssertTrue(tenBytes.canHold(2, itemsOfAtLeast: 5))
        XCTAssertFalse(tenBytes.canHold(3, itemsOfAtLeast: 5))
        XCTAssertFalse(tenBytes.canHold(.max, itemsOfAtLeast: 4))
    }

    func testAnswersAreNotPartOfAnyDescription() {
        let message = SSHMessage.userAuthInfoResponse(.init(responses: ["hunter2", "123456"]))
        var dumped = ""
        dump(message, to: &dumped)
        for text in ["\(message)", String(reflecting: message), dumped] {
            XCTAssertFalse(text.contains("hunter2"), "an answer is in the description")
            XCTAssertFalse(text.contains("123456"), "an answer is in the description")
        }
    }

    func testHugePromptCountIsRejected() throws {
        var buffer = ByteBuffer()
        buffer.writeInteger(SSHMessage.UserAuthInfoRequestMessage.id)
        for _ in 0..<3 { buffer.writeInteger(UInt32(0)) }
        buffer.writeInteger(UInt32.max)
        XCTAssertNil(try buffer.readSSHMessage(keyboardInteractiveInfoRequestExpected: true))

        var response = ByteBuffer()
        response.writeInteger(SSHMessage.UserAuthInfoResponseMessage.id)
        response.writeInteger(UInt32.max)
        XCTAssertNil(try response.readSSHMessage())
    }
}
