# Modified copy of swift-nio-ssh

- Origin: https://github.com/Wellz26/swift-nio-ssh
- Version: 0.3.8
- Commit: 053c2aa
- Upstream of the origin: https://github.com/apple/swift-nio-ssh

Hostdeck keeps this copy because neither the origin nor its upstream can sign in with
keyboard-interactive (RFC 4256), which servers with one-time codes need. It holds the library and
its tests; the example programs, benchmarks and documentation plugin of the origin are left out.

## Added from open upstream proposals

- apple/swift-nio-ssh#242: the keyboard-interactive messages, the client's challenge callback and
  the decoding of the shared message number 60. Moved by hand onto 0.3.8.
- apple/swift-nio-ssh#258: the client delegate is told about partial success.

## Changed by Hostdeck

- A keyboard-interactive offer is a property of `NIOSSHUserAuthenticationOffer`, not a case of its
  `Offer` enum: Citadel switches over that enum exhaustively and would stop compiling.
- An offer can carry a `followUpDelegate` that takes over the rest of the sign-in. Citadel forwards
  only the first request to a custom delegate.
- An answer, or a failed answer promise, that comes after the server moved on from the question is
  dropped. Sending it stopped the process; passing the failure on closed a live connection.
- A second question before the first was answered is a protocol violation.
- The number of prompts and responses in a message is checked against the message's size before
  anything is allocated for them.
- The text of an error never holds the answers, only their number.
- A channel asks the peer for packets of at most 32768 bytes of data. It asked for as much as the
  largest whole packet the parser takes, so a server sending that much ended the connection.
- `NIOSSHHandler.setReceiveWindow(_:forSubsystem:)` gives the channels of a subsystem a larger receive
  window. It is set by name because Citadel creates the SFTP channel itself.
- The channel option `SSHChildChannelOptions.receiveWindow` gives one channel a larger receive window:
  from the start when it is set in the channel's initializer, with a window adjust when set later.

SwiftPM warns about a "conflicting identity for swift-nio-ssh": Citadel names the origin's address,
and this folder takes its place. The warning is expected.

## Taking in a fix from the origin or upstream

Compare the origin's new version with 0.3.8, apply the difference here, run `swift test` in this
folder, then the Hostdeck tests, and update the version and commit above. The security notices of
both repositories apply to this copy.
