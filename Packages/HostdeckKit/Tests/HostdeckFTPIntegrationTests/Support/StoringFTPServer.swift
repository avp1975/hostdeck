import Darwin
import Foundation
import Synchronization

/// An FTP server on 127.0.0.1 that keeps its files in memory and cuts transfers off where a test wants it to. The
/// connection for the commands always stays in order. One thread for each of these connections.
final class StoringFTPServer: Sendable {
    /// How one transfer fails.
    struct Cut: Sendable {
        enum Ending: Sendable {
            /// A TCP reset.
            case reset
            /// The way a complete transfer ends.
            case close
        }

        /// The file.
        var path: String
        /// So many bytes are sent or stored before; nil: all of them.
        var after: Int?
        var ending = Ending.reset
        /// The final reply.
        var reply: String
        /// The reply comes instead of `150`, and nothing is transferred.
        var isRefused = false
        /// Every transfer of the file fails so, not just one.
        var isLasting = false
        /// What becomes of the file right after.
        var change: (@Sendable (Data) -> Data)?
    }

    /// What becomes of a question about one file (`MLST`).
    enum Names { case told, refused, unknown }

    /// What else the server does not do.
    struct Refusals: Sendable {
        var deleting = false
        var reading = false
        /// After so many `STOR` it ends every connection at the next command.
        var commandsAfterStores: Int?
        var names = Names.told
        /// It says that it knows neither `MLST` nor `MLSD`, and lists with `LIST`.
        var hasFacts = true
        /// Listings tell a fraction of a second, unlike the answer about one file.
        var listsFractions = false
        /// This file is deleted, and the connection ends without an answer.
        var lostDeletion: String?
        /// One connection too many is refused.
        var connectionsAtOnce = Int.max
        /// Files whose size it gives wrong; nil: not at all.
        var sizes: [String: Int?] = [:]
    }

    /// Links to folders. The server says where they lead once it is in one of them, but the folder it starts in is told as
    /// it is given here.
    struct FolderLinks: Sendable {
        var home = "/"
        var targets: [String: String] = [:]
    }

    private struct State {
        var files: [String: Data]
        var dates: [String: Date] = [:]
        var links: Set<String> = []
        /// Files whose uploads are not confirmed yet.
        var held: Set<String> = []
        /// Files whose uploads are only stored up to a size for now.
        var stalled: [String: Int] = [:]
        var onCommand: (@Sendable (String) -> Void)?
        var folders: Set<String>
        var cuts: [Cut]
        var received: [String] = []
        var isStopped = false
        var connections = 0
    }

    private let state: Mutex<State>
    private let refusals: Refusals
    /// The server tells dates and sets them.
    private let hasDates: Bool
    private let folderLinks: FolderLinks
    /// The lines that `MLSD` gives for a folder, instead of those of its files.
    private let listings: [String: [String]]
    private let listener: Int32
    let port: Int

    init(files: [String: Data], folders: Set<String>, cuts: [Cut] = [], refusals: Refusals = Refusals(), hasDates: Bool = false,
         listings: [String: [String]] = [:], folderLinks: FolderLinks = FolderLinks()) throws {
        self.folderLinks = folderLinks
        self.refusals = refusals
        self.hasDates = hasDates
        self.listings = listings
        (listener, port) = try Self.listen()
        state = Mutex(State(files: files, folders: folders, cuts: cuts))
        Thread.detachNewThread { [self] in
            while waitToRead(listener) {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { continue }
                Thread.detachNewThread { [self] in serve(client) }
            }
            close(listener)
        }
    }

    /// Somebody else saves the file.
    func put(_ path: String, _ text: String, at date: Date) {
        state.withLock {
            $0.files[path] = Data(text.utf8)
            $0.dates[path] = date
        }
    }

    /// Somebody puts a link in the place of the file, to one that is just the same.
    func makeLink(_ path: String) { state.withLock { _ = $0.links.insert(path) } }

    func text(_ path: String) -> String? { files[path].map { String(decoding: $0, as: UTF8.self) } }
    func date(_ path: String) -> Date? { state.withLock { $0.dates[path] } }

    /// Uploads of `path` are stored but not confirmed until `release`.
    func hold(_ path: String) { state.withLock { _ = $0.held.insert(path) } }
    func release(_ path: String) { state.withLock { _ = $0.held.remove(path) } }

    /// An upload of `path` is stored up to `size` bytes; the rest that has arrived only after `goOn`.
    func stall(_ path: String, at size: Int) { state.withLock { $0.stalled[path] = size } }
    func goOn(_ path: String) { state.withLock { _ = $0.stalled.removeValue(forKey: path) } }
    private func isStalled(_ path: String) -> Bool {
        state.withLock { s in s.stalled[path].map { (s.files[path]?.count ?? 0) >= $0 && !s.isStopped } ?? false }
    }

    /// Called with every command before it is answered.
    func onCommand(_ body: @escaping @Sendable (String) -> Void) { state.withLock { $0.onCommand = body } }

    func stop() { state.withLock { $0.isStopped = true } }

    var files: [String: Data] { state.withLock { $0.files } }
    /// The commands so far, from all connections.
    var received: [String] { state.withLock { $0.received } }

    func count(_ verb: String) -> Int { received.count { $0.hasPrefix(verb + " ") } }

    // MARK: Commands

    private func serve(_ client: Int32) {
        let isTooMany = state.withLock { s in
            s.connections += 1
            return s.connections > refusals.connectionsAtOnce
        }
        defer {
            state.withLock { $0.connections -= 1 }
            close(client)
        }
        if isTooMany { return Self.sendAll(client, Data("421 Too many connections from your address\r\n".utf8)) }
        var listening: Int32?
        defer { if let listening { close(listening) } }
        var offset = 0, renamed = "", current = folderLinks.home, pending = Data()
        func say(_ text: String) { Self.sendAll(client, Data((text + "\r\n").utf8)) }
        say("220 Hi")
        while waitToRead(client), let bytes = Self.receive(client, 4096) {
            pending.append(bytes)
            while let end = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[pending.startIndex..<end], as: UTF8.self).trimmingCharacters(in: .newlines)
                pending = Data(pending[(end + 1)...])
                let verb = String(line.prefix { $0 != " " }), argument = String(line.dropFirst(verb.count + 1))
                if let most = refusals.commandsAfterStores, count("STOR") >= most { return }
                let onCommand = state.withLock { s in
                    s.received.append(line)
                    return s.onCommand
                }
                onCommand?(line)
                switch verb {
                case "USER": say("331 Password")
                case "PASS": say("230 Logged in")
                case "FEAT": say("211-Features:\r\n EPSV\r\n\(refusals.hasFacts ? " MLST type*;size*;\r\n" : "") REST STREAM\r\n\(hasDates ? " MFMT\r\n" : "")211 End")
                case "TYPE", "NOOP", "OPTS", "SITE": say("200 OK")
                case "ABOR": say("226 Nothing to abort")
                case "PWD": say("257 \"\(current)\" is the current directory")
                case "CWD":
                    let folder = folderLinks.targets[argument] ?? argument, isThere = isFolder(folder)
                    if isThere { current = folder }
                    say(isThere ? "250 OK" : "550 No such folder")
                case "SIZE": say(size(argument).map { "213 \($0)" } ?? "550 No such file")
                case "MLST" where refusals.names == .refused: say("550 \(argument): Permission denied")
                case "MLST" where refusals.names == .unknown || !refusals.hasFacts: say("500 ?")
                case "MLSD" where !refusals.hasFacts: say("500 ?")
                case "MLST": say(facts(argument).map { "250-Here\r\n \($0) \(argument)\r\n250 End" } ?? "550 Not there")
                case "REST":
                    offset = Int(argument) ?? 0
                    say("350 Go on")
                case "DELE" where argument == refusals.lostDeletion && files[argument] != nil:
                    state.withLock { _ = $0.files.removeValue(forKey: argument) }
                    return
                case "DELE" where refusals.deleting, "RETR" where refusals.reading: say("550 Not allowed")
                case "DELE": say(state.withLock { $0.files.removeValue(forKey: argument) } == nil ? "550 No such file" : "250 OK")
                case "MFMT" where hasDates:
                    let path = String(argument.drop { $0 != " " }.dropFirst())
                    guard files[path] != nil, let date = Self.dates.date(from: String(argument.prefix { $0 != " " })) else {
                        say("550 No such file")
                        continue
                    }
                    state.withLock { $0.dates[path] = date }
                    say("213 OK")
                case "RNFR":
                    renamed = argument
                    say("350 And now?")
                case "RNTO":
                    let from = renamed
                    state.withLock { $0.files[argument] = $0.files.removeValue(forKey: from) }
                    say("250 OK")
                case "EPSV":
                    if let listening { close(listening) }
                    listening = nil
                    guard let (socket, port) = try? Self.listen() else {
                        say("425 No port")
                        continue
                    }
                    listening = socket
                    say("229 Entering Extended Passive Mode (|||\(port)|)")
                case "MLSD", "LIST", "RETR", "STOR", "APPE":
                    guard let socket = listening else {
                        say("425 No data connection")
                        continue
                    }
                    listening = nil
                    transfer(verb, verb == "LIST" ? current : folderLinks.targets[argument] ?? argument, from: offset, over: socket, say)
                    offset = 0
                case "QUIT":
                    say("221 Bye")
                    return
                default: say("500 ?")
                }
            }
        }
    }

    private func isFolder(_ path: String) -> Bool { state.withLock { path == "/" || $0.folders.contains(path) } }

    /// As `ls -l` has it, without the time of day.
    private func line(_ path: String) -> String {
        let isFolder = isFolder(path)
        let day = (date(path) ?? Date(timeIntervalSince1970: 0)).formatted(Self.day)
        return "\(isFolder ? "d" : "-")rw-r--r-- 1 u g \(size(path) ?? 0) \(day)"
    }

    private static let day = Date.VerbatimFormatStyle(
        format: "\(month: .abbreviated) \(day: .twoDigits) \(year: .defaultDigits)", locale: Locale(identifier: "en_US_POSIX"),
        timeZone: .gmt, calendar: Calendar(identifier: .gregorian))

    private func facts(_ path: String, isListed: Bool = false) -> String? {
        if isFolder(path) { return "type=dir;" }
        guard files[path] != nil else { return nil }
        let modified = hasDates ? date(path).map { "modify=\(Self.dates.string(from: $0))\(isListed && refusals.listsFractions ? ".750" : "");" } : nil
        return (state.withLock { $0.links.contains(path) } ? "type=OS.unix=slink:/elsewhere;" : "type=file;") + (size(path).map { "size=\($0);" } ?? "") + (modified ?? "")
    }

    private static let dates: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMddHHmmss"
        return format
    }()

    private func size(_ path: String) -> Int? {
        if let said = refusals.sizes[path] { return said }
        return files[path]?.count
    }

    // MARK: Data

    private func transfer(_ verb: String, _ path: String, from offset: Int, over listening: Int32, _ say: (String) -> Void) {
        defer { close(listening) }
        let cut = verb == "MLSD" || verb == "LIST" ? nil : state.withLock { s -> Cut? in
            guard let index = s.cuts.firstIndex(where: { $0.path == path }) else { return nil }
            return s.cuts[index].isLasting ? s.cuts[index] : s.cuts.remove(at: index)
        }
        if let cut, cut.isRefused {
            if let change = cut.change { state.withLock { $0.files[path] = change($0.files[path] ?? Data()) } }
            return say(cut.reply)
        }
        guard waitToRead(listening) else { return }
        let data = accept(listening, nil, nil)
        say("150 Go")
        switch verb {
        case "MLSD", "LIST":
            let names = state.withLock { s in Array(s.files.keys) + s.folders }
                .filter { ($0 as NSString).deletingLastPathComponent == path && $0 != "/" }
            let lines = listings[path]?.map { $0 + "\r\n" } ?? names.map {
                (verb == "MLSD" ? facts($0, isListed: true) ?? "" : line($0)) + " \(($0 as NSString).lastPathComponent)\r\n"
            }
            Self.sendAll(data, Data(lines.joined().utf8))
        case "RETR":
            let rest = (files[path] ?? Data()).dropFirst(offset)
            Self.sendAll(data, Data(rest.prefix(cut?.after ?? rest.count)))
        default:
            if verb == "STOR" { state.withLock { $0.files[path] = Data(); $0.dates[path] = Date() } }
            var left = cut?.after ?? .max
            while left > 0, waitToRead(data), let bytes = Self.receive(data, min(left, 65_536)) {
                state.withLock { $0.files[path, default: Data()].append(bytes) }
                left -= bytes.count
                while isStalled(path) { usleep(2000) }
            }
        }
        if let cut, cut.ending == .reset {
            var option = linger(l_onoff: 1, l_linger: 0)
            setsockopt(data, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
        }
        close(data)
        if verb == "STOR" || verb == "APPE" { state.withLock { $0.dates[path] = Date() } }
        if let change = cut?.change { state.withLock { $0.files[path] = change($0.files[path] ?? Data()) } }
        while state.withLock({ $0.held.contains(path) && !$0.isStopped }) { usleep(2000) }
        say(cut?.reply ?? "226 Done")
    }

    // MARK: Sockets

    /// false when the server stops.
    private func waitToRead(_ socket: Int32) -> Bool {
        while !state.withLock({ $0.isStopped }) {
            var wait = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            if poll(&wait, 1, 50) > 0 { return true }
        }
        return false
    }

    private static func listen() throws -> (Int32, Int) {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && Darwin.listen(socket, 16) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard isListening else {
            close(socket)
            throw StandError("no port to listen on")
        }
        return (socket, Int(UInt16(bigEndian: address.sin_port)))
    }

    /// nil at the end.
    private static func receive(_ socket: Int32, _ count: Int) -> Data? {
        var bytes = [UInt8](repeating: 0, count: count)
        let received = recv(socket, &bytes, count, 0)
        return received > 0 ? Data(bytes.prefix(received)) : nil
    }

    private static func sendAll(_ socket: Int32, _ data: Data) {
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = send(socket, bytes.baseAddress! + sent, bytes.count - sent, 0)
                guard count > 0 else { return }
                sent += count
            }
        }
    }
}
