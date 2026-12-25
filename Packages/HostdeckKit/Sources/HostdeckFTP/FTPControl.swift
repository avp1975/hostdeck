import Foundation
import HostdeckCore
import Synchronization

/// One FTP control connection: login (with explicit FTPS and the certificate check), commands strictly one at a
/// time, and passive data channels.
///
/// Replies are read by one read kept in flight while the connection is idle, so a drop is noticed (and `onClose`
/// called, once) without waiting for the next command. A command whose reply does not come in time throws
/// `.timeout`; its late reply is skipped when it comes. Commands are not cut short by task cancellation once sent:
/// the reply has to be read anyway, or the next command would get it.
actor FTPControl {
    nonisolated let server: Server
    /// Names in commands and replies; «Auto» settles with `settleCodec(sample:)`.
    nonisolated let codec: FTPNameCodec
    private(set) var home = "/"
    private(set) var features = FTPFeatures()

    private let stream: any FTPByteStream
    /// For connecting, each reply and each TLS handshake.
    private let timeout: Duration
    /// The port to dial for the one the server names for data: another one only behind a relay (tests).
    private let dataPort: @Sendable (Int) -> Int
    private var controlCertificate: ServerCertificate?
    private var pasvOnly = false
    private var opened = false
    private var closing = false
    private var onClose: (@Sendable () -> Void)?
    /// The open data connection, readable from outside the actor for `lastActivity`.
    private nonisolated let dataStream = Mutex<(any FTPByteStream)?>(nil)
    private var activeData: (any FTPByteStream)? {
        get { dataStream.withLock { $0 } }
        set { dataStream.withLock { $0 = newValue } }
    }
    /// How `FTPFileSystem` lists folders here, once a listing command was refused.
    private(set) var listCommand: FTPListCommand?
    /// The server's reply when `openData` last threw `.serverRefused` (its code tells "unknown command" from a refusal
    /// for this path).
    private(set) var lastRefusal: FTPReply?

    // Reading
    private struct Received {
        var reply: FTPReply
        /// The reply's lines as they came (CRLF included).
        var raw: [Data]
    }

    private struct Waiter {
        var id: Int
        var continuation: CheckedContinuation<Result<Received, RemoteError>, Never>
        var timer: Task<Void, Never>
    }

    private var buffer = Data()
    private var parser = FTPReplyParser()
    private var rawLines: [Data] = []
    private var inbox: [Received] = []
    private var waiter: Waiter?
    private var waiterCount = 0
    private var reading = false
    /// Keep a read in flight while nobody waits (after login): drops are noticed at once.
    private var watching = false
    private var greeted = false
    /// Final replies still owed to commands that timed out; skipped when they come.
    private var owed = 0
    /// Set once the connection is gone.
    private var failure: RemoteError?

    // One command (or data transfer) at a time
    private var busy = false
    private var turnQueue: [CheckedContinuation<Void, Never>] = []

    private init(server: Server, stream: any FTPByteStream, timeout: Duration, codec: FTPNameCodec?,
                 dataPort: @escaping @Sendable (Int) -> Int) {
        self.server = server
        self.stream = stream
        self.timeout = timeout
        self.dataPort = dataPort
        self.codec = codec ?? FTPNameCodec.resolve(setting: server.nameEncoding ?? .auto, sample: [])
    }

    deinit {
        let stream = stream
        Task { await stream.close() }
    }

    /// Connects and logs in: greeting `220` → for FTPS `AUTH TLS`, TLS and the certificate check (before `USER`)
    /// → `USER`/`PASS` → for FTPS `PBSZ 0`, `PROT P` → `FEAT` → `OPTS UTF8 ON` → `TYPE I` → `PWD` (home).
    ///
    /// `codec`: the one the server's other connections use (a name decoded on one is encoded to the same bytes on
    /// all of them); nil makes a new one from `server.nameEncoding`.
    static func open(
        server: Server, password: String, certificates: CertificateTrustStore,
        decide: @escaping CertificateDecision, timeout: Duration = .seconds(15), codec: FTPNameCodec? = nil,
        dataPort: @escaping @Sendable (Int) -> Int = { $0 }
    ) async throws(RemoteError) -> FTPControl {
        let stream = try await FTPTransport.connect(host: server.host, port: server.port, timeout: timeout)
        let control = FTPControl(server: server, stream: stream, timeout: timeout, codec: codec, dataPort: dataPort)
        let result: Result<Void, RemoteError> = await withTaskCancellationHandler {
            do throws(RemoteError) {
                try await control.login(password: password, certificates: certificates, decide: decide)
                return .success(())
            } catch {
                return .failure(error)
            }
        } onCancel: {
            Task { await control.cancelLogin() }
        }
        if case let .failure(error) = result {
            await control.close()
            throw Task.isCancelled ? .cancelled : error
        }
        return control
    }

    // MARK: Login

    private func login(password: String, certificates: CertificateTrustStore,
                       decide: CertificateDecision) async throws(RemoteError) {
        let greeting = try await nextFinal().reply
        switch greeting.code {
        case 220: break
        case 421: throw loginRefusal(greeting)
        default: throw .notFTP
        }

        // Order matters: the certificate is checked (and may be refused) before `USER` is ever sent.
        if server.proto == .ftps {
            let auth = try await loginExchange("AUTH TLS")
            guard auth.code == 234 else { throw .ftpsNotSupported }
            // Nothing sent in plain text before the upgrade may count as a reply after it.
            buffer.removeAll()
            parser = FTPReplyParser()
            rawLines.removeAll()
            inbox.removeAll()
            let stream = stream, host = server.host
            let peer = try await withDeadline(timeout) { () async throws(RemoteError) -> TLSPeer in
                try await stream.startTLS(serverName: host, resuming: nil)
            }
            switch certificates.verdict(host: server.host, port: server.port, certificate: peer.certificate,
                                        systemTrusted: peer.systemTrusted, problems: peer.problems) {
            case .accept:
                break
            case let .ask(check):
                guard await decide(check, peer.certificate) else { throw .certificateRejected }
                // Not remembered (e.g. an unwritable folder): this connection goes on, the next one asks again.
                try? certificates.trust(host: server.host, port: server.port, sha256: peer.certificate.sha256)
            }
            controlCertificate = peer.certificate
        }

        guard let userLine = Self.secretLine("USER", server.user), let passLine = Self.secretLine("PASS", password) else {
            throw .authFailed
        }
        var reply = try await exchange(userLine).reply
        if reply.code == 331 { reply = try await exchange(passLine).reply }
        switch reply.code {
        case 230, 202: break
        case 421: throw loginRefusal(reply)
        case 530 where Self.saysTooManyConnections(reply.text): throw .tooManyConnections
        case _ where requiresTLS(reply): throw .tlsRequired
        default: throw .authFailed
        }

        if server.proto == .ftps {
            for command in ["PBSZ 0", "PROT P"] {
                guard try await loginExchange(command).code == 200 else { throw .ftpsNotSupported }
            }
        }
        let feat = try await loginExchange("FEAT")
        features = feat.code == 211 ? FTPFeatures(feat: feat) : FTPFeatures()
        if features.utf8, server.nameEncoding != .windows1251 {
            _ = try await loginExchange("OPTS UTF8 ON")
        }
        let type = try await loginExchange("TYPE I")
        guard type.code == 200 else { throw .other(loc("The server refused: \(type.text)")) }
        let pwd = try await exchange(Self.line("PWD"))
        _ = try loginChecked(pwd.reply)
        home = pwd.reply.code == 257 ? parsePWD(pwd.raw) ?? "/" : "/"

        opened = true
        watching = true
        pump()
    }

    /// A login step other than the greeting and `USER`/`PASS`: `421` there means the server is going away.
    private func loginExchange(_ command: String) async throws(RemoteError) -> FTPReply {
        try loginChecked(try await exchange(Self.line(command)).reply)
    }

    private func loginChecked(_ reply: FTPReply) throws(RemoteError) -> FTPReply {
        guard reply.code == 421 else { return reply }
        throw Self.saysTooManyConnections(reply.text) ? .tooManyConnections : .connectionLost
    }

    /// `421` at the greeting or to `USER`/`PASS`: the server will not have us, and says why.
    private func loginRefusal(_ reply: FTPReply) -> RemoteError {
        if requiresTLS(reply) { return .tlsRequired }
        if Self.saysTooManyConnections(reply.text) { return .tooManyConnections }
        return .other(loc("The server refused: \(reply.text)"))
    }

    /// A plain FTP login refused for want of TLS (vsftpd: `530 Non-anonymous sessions must use encryption.`,
    /// ProFTPD: `550 SSL/TLS required on the control channel`, Pure-FTPd: `421 Sorry, cleartext sessions … are not
    /// accepted`). Over FTPS the session is encrypted already: there such words are no reason.
    private func requiresTLS(_ reply: FTPReply) -> Bool {
        guard server.proto == .ftp, reply.code >= 400 else { return false }
        let t = reply.text.lowercased()
        return ["tls", "ssl", "encrypt", "cleartext", "secure"].contains { t.contains($0) }
    }

    private func cancelLogin() {
        if !opened { fail(.cancelled) }
    }

    /// vsftpd, ProFTPD and Pure-FTPd say it with `421` («too many connections», «the maximum number of clients …
    /// are already connected», «10 users (the maximum) are already logged in», «can't accept more than 3
    /// connections»); some servers refuse with `530` and these words.
    private static func saysTooManyConnections(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("too many")
            || (t.contains("maximum") && (t.contains("connect") || t.contains("logged in")))
            || (t.contains("more than") && t.contains("connection"))
    }

    // MARK: Commands

    /// `verb argument` (the argument encoded with `codec`) and its final reply. `421` → `.connectionLost`.
    func command(_ verb: String, _ argument: String? = nil) async throws(RemoteError) -> FTPReply {
        let line = try encodedLine(verb, argument)
        await acquire()
        defer { release() }
        if Task.isCancelled { throw .cancelled }
        return try checked(try await exchange(line).reply)
    }

    /// Any answer counts: the server is alive.
    func noop() async throws(RemoteError) {
        _ = try await command("NOOP")
    }

    /// `PWD`, with `""` inside the name unescaped.
    func currentDirectory() async throws(RemoteError) -> String {
        await acquire()
        defer { release() }
        let pwd = try await exchange(Self.line("PWD"))
        _ = try checked(pwd.reply)
        guard pwd.reply.code == 257, let path = parsePWD(pwd.raw) else {
            throw .other(loc("The server refused: \(pwd.reply.text)"))
        }
        return path
    }

    /// «Auto»: names from the first listing decide the encoding of new names (see `FTPNameCodec.settle`).
    func settleCodec(sample: [Data]) {
        codec.settle(sample: sample)
    }

    /// Logged in, not closed and not dropped (as far as it has noticed).
    var isOpen: Bool {
        opened && failure == nil && !closing
    }

    func useListCommand(_ command: FTPListCommand) {
        listCommand = command
    }

    /// When the server last sent anything on this connection or its open data channel.
    nonisolated var lastActivity: ContinuousClock.Instant? {
        [stream.lastReceive, dataStream.withLock { $0 }?.lastReceive].compactMap { $0 }.max()
    }

    /// The certificate this connection accepted (FTPS); its data channels must show the same one.
    var certificate: ServerCertificate? {
        controlCertificate
    }

    /// Called once when the connection drops (not after `close()`); at once if it already dropped.
    func setOnClose(_ handler: @escaping @Sendable () -> Void) {
        if failure != nil, opened, !closing {
            handler()
            return
        }
        onClose = handler
    }

    /// Test hook: behave as if the server had refused `EPSV` (vsftpd answers it, so `PASV` is otherwise unused).
    func forcePASV() {
        pasvOnly = true
    }

    /// `QUIT` when the connection is idle, then the socket is released; returns within 2 s. While a command or
    /// transfer holds the turn, no `QUIT` (it would cross their replies): they end with `.connectionLost`, and an
    /// open data connection is closed too (a download stops at once).
    func close() async {
        guard !closing else { return }
        closing = true
        watching = false
        let deadline = ContinuousClock.now + .seconds(2)
        if failure == nil, opened, !busy {
            busy = true  // the turn, taken at once: nobody sends or reads after this
            let stream = stream, quit = Self.line("QUIT")
            let sent = await waitAtMost(.milliseconds(500)) { () async -> Bool in
                (try? await stream.send(quit)) != nil
            }
            if sent == true {
                _ = try? await nextReply(timeout: .seconds(1))
            }
            fail(.connectionLost)
            release()
        } else {
            fail(.connectionLost)
        }
        let stream = stream, data = activeData
        _ = await waitAtMost(max(deadline - .now, .milliseconds(100))) { () async -> Bool in
            async let dataClosed: Void? = data?.close()
            await stream.close()
            _ = await dataClosed
            return true
        }
    }

    /// A negative reply as an error: `421` → `.connectionLost`; `425` and `426`, which only say that the data
    /// connection of a file failed → `.dataConnectionFailed`; other 4xx/5xx (`550`, `552`/`452` no space, …)
    /// → `.serverRefused`. (`.notFound` is decided by the file system, not here.) Only a `5xx` says that a file cannot
    /// be read; other replies may be different the next time.
    nonisolated func error(for reply: FTPReply, action: RemoteAction, path: String) -> RemoteError {
        if reply.code == 421 { return .connectionLost }
        if action != .list, reply.code == 425 || reply.code == 426 {
            return .dataConnectionFailed(reply: reply.text.isEmpty ? nil : reply.text)
        }
        return .serverRefused(action: action, path: path, reply: reply.text,
                              isTemporary: action == .read && !(500..<600).contains(reply.code))
    }

    private func checked(_ reply: FTPReply) throws(RemoteError) -> FTPReply {
        guard reply.code == 421 else { return reply }
        fail(.connectionLost)
        throw .connectionLost
    }

    // MARK: Data channels

    /// `EPSV` (refused once → `PASV` from then on) → TCP to the data address → `REST` for an `offset` other than 0
    /// (anything but `350` and the command is not sent: the server would start at 0) → the command (refused after a
    /// `350`: the connection is closed) → for FTPS, TLS on the data connection resuming the control session (servers
    /// start it only after the command), same certificate → `125`/`150`. The channel holds the connection's turn
    /// until `finish()` or `abort()`.
    func openData(_ verb: String, _ argument: String?, from offset: UInt64) async throws(RemoteError) -> FTPDataChannel {
        let commandLine = try encodedLine(verb, argument)
        let action = Self.action(for: verb)
        let path = Self.path(in: argument)
        await acquire()
        var keepTurn = false
        defer { if !keepTurn { release() } }
        if Task.isCancelled { throw .cancelled }
        lastRefusal = nil

        let (host, port) = try await passiveAddress(action: action, path: path)
        let data = try await FTPTransport.connect(host: host, port: dataPort(port), timeout: timeout)
        do throws(RemoteError) {
            // Directly before the command: servers forget it with any other one in between.
            if offset > 0 {
                let rest = try checked(try await exchange(Self.line("REST \(offset)")).reply)
                guard rest.code == 350 else {
                    lastRefusal = rest
                    // Another positive reply will be the same the next time: it does not know what `REST` is.
                    throw .serverRefused(action: action, path: path, reply: rest.text,
                                         isTemporary: action == .read && (400..<500).contains(rest.code))
                }
            }
            try await send(commandLine)
        } catch {
            await data.close()
            throw error
        }

        var tls: Task<Result<TLSPeer, RemoteError>, Never>?
        if server.proto == .ftps {
            // Name and session are the control connection's, never the bare data address.
            let control = stream, name = server.host, limit = timeout
            tls = Task {
                do throws(RemoteError) {
                    return .success(try await withDeadline(limit) { () async throws(RemoteError) -> TLSPeer in
                        try await data.startTLS(serverName: name, resuming: control)
                    })
                } catch {
                    return .failure(error)
                }
            }
        }

        let first: FTPReply
        do throws(RemoteError) {
            first = try await nextReply().reply
        } catch {
            await data.close()
            _ = await tls?.value
            await resynchronize()
            throw error
        }
        guard first.code == 125 || first.code == 150 else {
            await data.close()
            _ = await tls?.value
            if first.code == 421 { fail(.connectionLost) }
            // Some servers keep the accepted position for the next transfer, which would then start in the middle of
            // another file: nobody gets this connection any more.
            if offset > 0 { await close() }
            // An empty folder listed without a data transfer.
            if (first.code == 226 || first.code == 250), Self.listingVerbs.contains(verb.uppercased()) {
                return FTPDataChannel(completed: first, control: self, host: host)
            }
            // Another preliminary reply leaves the final one owed.
            if first.code < 200 { await resynchronize() }
            lastRefusal = first
            throw self.error(for: first, action: action, path: path)
        }
        if let tls {
            var refusal: RemoteError?
            switch await tls.value {
            case let .failure(error): refusal = error
            case let .success(peer) where peer.certificate.sha256 != controlCertificate?.sha256: refusal = .certificateRejected
            case .success: break
            }
            if let refusal {
                await data.close()
                await resynchronize()
                throw refusal
            }
        }
        keepTurn = true
        activeData = data
        return FTPDataChannel(control: self, stream: data, host: host, action: action, path: path)
    }

    private func passiveAddress(action: RemoteAction, path: String) async throws(RemoteError) -> (String, Int) {
        if !pasvOnly {
            let epsv = try checked(try await exchange(Self.line("EPSV")).reply)
            if epsv.code == 229, let port = FTPPassive.parseEPSV(epsv) {
                return (stream.peerAddress ?? server.host, port)
            }
            pasvOnly = true
        }
        let pasv = try checked(try await exchange(Self.line("PASV")).reply)
        guard pasv.code == 227, let (pasvHost, port) = FTPPassive.parsePASV(pasv) else {
            throw error(for: pasv, action: action, path: path)
        }
        return (FTPPassive.dataHost(pasvHost: pasvHost, controlHost: server.host, controlPeerIP: stream.peerAddress), port)
    }

    /// The data connection is closed: its final reply. Only `226`/`250` mean the transfer is complete.
    func finishData(action: RemoteAction, path: String) async throws(RemoteError) -> FTPReply {
        defer {
            activeData = nil
            release()
        }
        do throws(RemoteError) {
            while true {
                let reply = try await nextReply().reply
                if reply.code < 200 { continue }
                if reply.code == 226 || reply.code == 250 { return reply }
                if reply.code == 421 { fail(.connectionLost) }
                throw error(for: reply, action: action, path: path)
            }
        } catch {
            if error == .timeout { owed += 1 }
            throw error
        }
    }

    /// The data connection failed: the transfer's final reply, which ends it, or nil when none comes within `limit`
    /// or this connection is gone, too; then follows `abortData()` or `discardData()`.
    func finishLostData(within limit: Duration) async -> FTPReply? {
        let deadline = ContinuousClock.now + min(limit, timeout)
        do throws(RemoteError) {
            var reply: FTPReply
            repeat { reply = try await nextReply(timeout: deadline - .now).reply } while reply.code < 200
            if reply.code == 421 {
                fail(.connectionLost)
                return nil
            }
            activeData = nil
            release()
            return reply
        } catch {
            return nil
        }
    }

    /// The data connection is closed and the transfer given up.
    func abortData() async {
        await resynchronize()
        activeData = nil
        release()
    }

    /// The transfer given up together with the connection (it is not to be used again): closed at once, no `ABOR`.
    func discardData() async {
        await close()
        activeData = nil
        release()
    }

    /// After a transfer cut short: `ABOR`, then `PWD` as a marker — every reply before its `257` belongs to the
    /// transfer or to `ABOR` (servers differ in which they send). `PWD` goes only once a reply came: Pure-FTPd
    /// reads `ABOR` during a transfer together with what follows it and drops the rest. A connection that does not
    /// get there is dropped (a server that answers nothing to `ABOR` costs the full `timeout`).
    private func resynchronize() async {
        guard failure == nil else { return }
        owed = 0
        inbox.removeAll()
        do throws(RemoteError) {
            let deadline = ContinuousClock.now + timeout
            try await send(Self.line("ABOR"))
            var code = try await nextReply(timeout: deadline - .now).reply.code
            try await send(Self.line("PWD"))
            while code != 257 { code = try await nextReply(timeout: deadline - .now).reply.code }
        } catch {
            fail(.connectionLost)
        }
    }

    private static let listingVerbs: Set<String> = ["LIST", "NLST", "MLSD"]

    private static func action(for verb: String) -> RemoteAction {
        switch verb.uppercased() {
        case "RETR": .read
        case "STOR", "APPE", "STOU": .write
        default: .list
        }
    }

    /// The path in `-a /path`; none in a bare `-a` (the folder was entered with `CWD`: the caller names it).
    private static func path(in argument: String?) -> String {
        guard let argument else { return "" }
        guard argument.hasPrefix("-") else { return argument }
        guard let space = argument.firstIndex(of: " ") else { return "" }
        return String(argument[argument.index(after: space)...])
    }

    // MARK: Lines

    private static func line(_ text: String) -> Data {
        Data((text + "\r\n").utf8)
    }

    /// `nil` for a value with a line break (it would end the command early).
    private static func secretLine(_ verb: String, _ value: String) -> Data? {
        value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" } ? nil : line("\(verb) \(value)")
    }

    private func encodedLine(_ verb: String, _ argument: String?) throws(RemoteError) -> Data {
        var data = Data(verb.utf8)
        if let argument {
            guard !argument.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else {
                throw .other(loc("The name “\(argument)” cannot be sent over FTP: it contains a line break."))
            }
            guard let encoded = codec.encode(argument) else {
                let name = argument.utf8.split(separator: 0x2F).map { String(Substring($0)) }.first { codec.encode($0) == nil }
                throw .other(loc("The name “\(name ?? argument)” cannot be written in this server's encoding, \(Self.name(of: codec.encoding))."))
            }
            data.append(0x20)
            data.append(encoded)
        }
        data.append(contentsOf: [0x0D, 0x0A])
        return data
    }

    private static func name(of encoding: String.Encoding) -> String {
        switch encoding {
        case .utf8: "UTF-8"
        case .windowsCP1251: "Windows-1251"
        default: "ISO-8859-1"
        }
    }

    /// `257 "/a ""b"""` → `/a "b"`, each name decoded by `codec`.
    private func parsePWD(_ raw: [Data]) -> String? {
        guard let line = raw.first(where: { $0.starts(with: Data("257".utf8)) }),
              let open = line.firstIndex(of: 0x22) else { return nil }
        var bytes = Data()
        var i = line.index(after: open)
        while i < line.endIndex {
            if line[i] == 0x22 {
                let next = line.index(after: i)
                guard next < line.endIndex, line[next] == 0x22 else { break }
                bytes.append(0x22)
                i = line.index(after: next)
            } else {
                bytes.append(line[i])
                i = line.index(after: i)
            }
        }
        guard bytes.first == 0x2F else { return nil }
        return bytes.split(separator: 0x2F, omittingEmptySubsequences: false)
            .map { codec.decode(Data($0)) }.joined(separator: "/")
    }

    // MARK: Turn

    private func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { turnQueue.append($0) }
    }

    private func release() {
        if turnQueue.isEmpty { busy = false } else { turnQueue.removeFirst().resume() }
    }

    // MARK: Sending and receiving

    /// Sends `line` and waits for its final reply (preliminary `1xx` skipped). Call holding the turn.
    private func exchange(_ line: Data) async throws(RemoteError) -> Received {
        if let failure { throw failure }
        inbox.removeAll()  // nothing unasked-for answers this command
        try await send(line)
        do throws(RemoteError) {
            return try await nextFinal()
        } catch {
            if error == .timeout { owed += 1 }
            throw error
        }
    }

    private func nextFinal() async throws(RemoteError) -> Received {
        while true {
            let received = try await nextReply()
            if received.reply.code >= 200 { return received }
        }
    }

    /// Not cancelled with the calling task: a half-sent command would break the connection.
    private func send(_ data: Data) async throws(RemoteError) {
        if let failure { throw failure }
        let stream = stream
        let result = await Task { () -> Result<Void, RemoteError> in
            do throws(RemoteError) {
                try await stream.send(data)
                return .success(())
            } catch {
                return .failure(error)
            }
        }.value
        if case .failure = result {
            let error = lostError
            fail(error)
            throw error
        }
    }

    private var lostError: RemoteError { opened ? .connectionLost : .connectionReset }

    private func nextReply(timeout: Duration? = nil) async throws(RemoteError) -> Received {
        if !inbox.isEmpty { return inbox.removeFirst() }
        if let failure { throw failure }
        // One reader at a time is what the turn guarantees; a second one would steal the first one's reply.
        guard waiter == nil else {
            assertionFailure("two readers on one FTP control connection")
            throw .other(loc("Internal FTP error: two pending replies."))
        }
        waiterCount += 1
        let id = waiterCount
        let limit = timeout ?? self.timeout
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<Received, RemoteError>, Never>) in
            let timer = Task { [weak self] in
                try? await Task.sleep(for: limit)
                if !Task.isCancelled { await self?.expire(id) }
            }
            waiter = Waiter(id: id, continuation: continuation, timer: timer)
            pump()
        }
        return try result.get()
    }

    private func expire(_ id: Int) {
        guard let current = waiter, current.id == id else { return }
        waiter = nil
        current.continuation.resume(returning: .failure(.timeout))
    }

    /// Starts a read unless one is in flight, the connection is gone, or nobody needs it (during the TLS
    /// handshake no read may be pending: the handshake reads the socket itself).
    private func pump() {
        guard !reading, failure == nil, waiter != nil || watching else { return }
        reading = true
        let stream = stream
        Task { [weak self] in
            let result: Result<Data, RemoteError>
            do throws(RemoteError) {
                result = .success(try await stream.receive(maxLength: 65536))
            } catch {
                result = .failure(error)
            }
            await self?.absorb(result)
        }
    }

    private func absorb(_ result: Result<Data, RemoteError>) {
        reading = false
        guard failure == nil else { return }
        guard case let .success(chunk) = result, !chunk.isEmpty else {
            fail(lostError)
            return
        }
        buffer.append(chunk)
        if !greeted {
            // An SSH banner, an HTTP reply…: not "NNN text". Said at once, not after a timeout.
            let head = Array(buffer.prefix(4))
            guard head.count == 4 || buffer.contains(0x0A) else {
                pump()
                return
            }
            let digits = head.prefix(3).count == 3 && head.prefix(3).allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
            guard digits, head.count == 3 || [0x20, 0x2D, 0x0D, 0x0A].contains(head[3]) else {
                fail(.notFTP)
                return
            }
            greeted = true
        }
        while let end = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex...end])
            buffer.removeSubrange(buffer.startIndex...end)
            rawLines.append(line)
            if let reply = parser.feed(Data(codec.text(line).utf8)) {
                deliver(Received(reply: reply, raw: rawLines))
                rawLines = []
            }
        }
        pump()
    }

    private func deliver(_ received: Received) {
        if owed > 0 {
            if received.reply.code >= 200 { owed -= 1 }
            return
        }
        if let current = waiter {
            waiter = nil
            current.timer.cancel()
            current.continuation.resume(returning: .success(received))
        } else {
            inbox.append(received)
        }
    }

    /// The connection is gone: waiters get `error`, the socket is released, `onClose` runs once (drops only).
    private func fail(_ error: RemoteError) {
        guard failure == nil else { return }
        failure = error
        if let current = waiter {
            waiter = nil
            current.timer.cancel()
            current.continuation.resume(returning: .failure(error))
        }
        guard !closing else { return }
        let stream = stream
        Task { await stream.close() }
        if opened, let handler = onClose {
            onClose = nil
            handler()
        }
    }
}
