import Foundation

public enum RemoteAction: Sendable {
    case list, read, write, delete, rename, chmod, mkdir
}

/// How the client tried to log in (for `RemoteError.authMethodNotOffered`).
public enum LoginMethod: Sendable, Equatable {
    case password, publicKey
}

public indirect enum RemoteError: Error, Equatable, Sendable {
    case permissionDenied(action: RemoteAction, path: String, user: String)
    case notFound(path: String)
    case alreadyExists(path: String)
    case connectionLost
    /// Only the connection for the data of a file failed (FTP); the one to the server is in order. `reply`: the
    /// server's text, nil when it did not speak of a failure.
    case dataConnectionFailed(reply: String?)
    /// The server closed or reset the connection (FIN, ECONNRESET, EPIPE) while connecting,
    /// before login succeeded. (`connectionLost` is a drop of an established connection.)
    case connectionReset
    /// The server answered with something other than an SSH greeting (e.g. an HTTP port).
    case notSSH
    /// The server answered with something other than an FTP greeting.
    case notFTP
    /// The server refused `AUTH TLS` (there is no fallback to plain FTP).
    case ftpsNotSupported
    /// A plain FTP login refused because the server takes logins only over TLS.
    case tlsRequired
    case certificateRejected
    case tooManyConnections
    /// A negative FTP reply to a file operation; `reply` is the server's text.
    /// `isTemporary`: said of reading a file only; the same question may be answered later.
    case serverRefused(action: RemoteAction, path: String, reply: String, isTemporary: Bool = false)
    case authFailed
    /// The server does not (or no longer) offer our login method. `offered`: the methods it
    /// lists that the SSH library knows (`publickey`, `password`, `hostbased`,
    /// `keyboard-interactive`; empty when it offers only others, such as GSSAPI).
    case authMethodNotOffered(method: LoginMethod, offered: [String])
    /// The server accepted our login as one of several steps and wants one we do not have.
    /// `offered`: as above.
    case nextStepNotSupported(offered: [String])
    /// The server offers publickey but did not accept this key for this user.
    case keyRejected(path: String, user: String)
    /// No SSH agent answers at the socket `path` (`SSHAgentChoice.systemSocketName` when the
    /// system agent's socket is not known).
    case agentUnavailable(path: String)
    /// "Custom…" is chosen in Settings → SSH, with no socket path.
    case agentPathNotSet
    case agentHasNoKeys
    /// The agent holds keys, but none of a type Hostdeck can sign in with (certificates, DSA).
    case agentHasNoUsableKeys
    /// The key chosen for the server is not in the agent.
    case agentKeyMissing(name: String)
    /// The agent declined to sign (cancelled prompt, locked or refused).
    case agentSignRefused
    /// The server offers publickey but did not accept this agent key for this user.
    case agentKeyRejected(name: String, user: String)
    case passphraseRequired
    case wrongPassphrase
    case unsupportedKeyType(String)
    /// A PEM key encrypted with the legacy `Proc-Type`/`DEK-Info` scheme.
    case legacyEncryptedKey(path: String)
    case keyFileNotReadable(String)
    case hostUnreachable(String)
    case timeout
    case hostKeyRejected
    case hostKeyRevoked(fingerprint: String)
    case shellUnavailable(reason: String)
    /// A jump server of the chain (`name`: its display name) failed with `reason`.
    case jumpFailed(name: String, serverID: UUID, reason: RemoteError)
    /// The jump server saved for `server` (a display name) is no longer in the catalog.
    case jumpServerMissing(server: String)
    /// Following the jump servers leads back to the server `name`.
    case jumpLoop(name: String)
    /// More jump servers in a row than `JumpChain.maxLinks`.
    case jumpChainTooLong
    /// The jump server `name` is an FTP or FTPS server.
    case jumpServerNotSFTP(name: String)
    case stoppedAt(path: String, reason: RemoteError)
    /// A port forward's local port is taken on this Mac.
    case portInUse(Int)
    /// The server refuses port forwarding (`AllowTcpForwarding no`).
    case forwardingRefused
    /// The server did not accept the answer to its question while signing in.
    case answerRefused
    /// The same without any answer to blame: the person was asked nothing.
    case signInRefused
    /// The server closed the connection while it waited for the answer.
    case answerTimedOut
    /// The server asks a question while signing in and nobody may be asked (a background
    /// reconnect, a jump server, a tool that never asks).
    case signInNeedsAnswer
    case cancelled
    case other(String)

    public var userMessage: String {
        switch self {
        case let .permissionDenied(action, path, user): Self.permissionDeniedMessage(action, path, user)
        case let .notFound(path): loc("\(path) not found.")
        case let .alreadyExists(path): loc("\(path) already exists.")
        case .connectionLost: loc("Connection to the server lost.")
        case let .dataConnectionFailed(reply?): loc("The connection for transferring the file failed: \(reply)")
        case .dataConnectionFailed(nil): loc("The connection for the file was cut off, so the file may be incomplete.")
        case .connectionReset: loc("The server closed the connection.")
        case .notSSH: loc("The server did not answer with SSH — check the port.")
        case .notFTP: loc("The server did not answer with FTP — check the port.")
        case .ftpsNotSupported: loc("The server does not support FTPS. If your host offers no encryption, choose FTP.")
        case .tlsRequired: loc("The server requires encryption — choose FTPS.")
        case .certificateRejected: loc("Connection cancelled: the server certificate was not trusted.")
        case .tooManyConnections:
            loc("Too many connections from your address. Close other connections and try again.")
        case let .serverRefused(action, path, reply, _): Self.serverRefusedMessage(action, path, reply)
        case .authFailed: loc("Incorrect user name or password.")
        case let .authMethodNotOffered(method, offered):
            Self.authMethodMessage(method, offered: offered)
        case let .nextStepNotSupported(offered):
            offered.isEmpty ? loc("The server wants one more sign-in step that Hostdeck does not support.")
                : loc("The server wants one more sign-in step that Hostdeck does not support (\(offered.joined(separator: ", "))).")
        case let .keyRejected(path, user): loc("The server did not accept the key \(path) for user \(user).")
        case let .agentUnavailable(path): loc("The SSH agent is not running at \(path). Choose the agent in Settings → SSH.")
        case .agentPathNotSet: loc("No socket path is set for the SSH agent. Enter it in Settings → SSH.")
        case .agentHasNoKeys: loc("The SSH agent has no keys. Add one with ssh-add.")
        case .agentHasNoUsableKeys:
            loc("The SSH agent has no key Hostdeck can use. Add an ed25519, ECDSA or RSA key with ssh-add.")
        case let .agentKeyMissing(name): loc("The key \(name) is not in the SSH agent.")
        case .agentSignRefused: loc("The SSH agent did not sign in (the request was cancelled or refused).")
        case let .agentKeyRejected(name, user):
            loc("The server did not accept the key \(name) for user \(user). Choose another key in the server settings.")
        case .passphraseRequired: loc("The key is encrypted — a passphrase is required.")
        case .wrongPassphrase: loc("Incorrect key passphrase.")
        case let .unsupportedKeyType(name): loc("\(name) keys are not supported. Use ed25519, ECDSA or RSA.")
        case let .legacyEncryptedKey(path): loc("This key file uses an old encrypted format. Convert it with: ssh-keygen -p -f \(path)")
        case let .keyFileNotReadable(path): loc("Could not read the key file \(path).")
        case let .hostUnreachable(host): loc("Could not connect to \(host): the server is unreachable.")
        case .timeout: loc("The server did not respond in time.")
        case .hostKeyRejected: loc("Connection cancelled: the server key was not trusted.")
        case let .hostKeyRevoked(fp): loc("The server key was revoked (\(fp)). Connection blocked.")
        case let .shellUnavailable(reason): loc("The server did not allow opening a terminal: \(reason). Files remain available.")
        case let .jumpFailed(name, _, reason): loc("Couldn't connect to the jump server “\(name)”: \(reason.userMessage)")
        case let .jumpServerMissing(server):
            loc("The jump server of “\(server)” no longer exists. Choose another one in the server settings.")
        case let .jumpLoop(name):
            loc("The jump servers of “\(name)” lead back to it. Choose another jump server in the server settings.")
        case .jumpChainTooLong:
            loc("Too many jump servers in a row (at most \(String(JumpChain.maxLinks))). Choose another jump server in the server settings.")
        case let .jumpServerNotSFTP(name):
            loc("The jump server “\(name)” is not an SFTP server. Choose another one in the server settings.")
        case let .stoppedAt(path, reason): loc("Deletion stopped at \(path).") + " " + reason.userMessage
        case let .portInUse(port): loc("Port \(String(port)) is in use.")  // "16379", never "16,379"
        case .forwardingRefused: loc("The server does not allow port forwarding (AllowTcpForwarding).")
        case .answerRefused: loc("The server did not accept the answer.")
        case .signInRefused: loc("The server refused the sign-in.")
        case .answerTimedOut: loc("The server closed the connection while waiting for the answer.")
        case .signInNeedsAnswer: loc("Signing in needs your answer.")
        case .cancelled: loc("Cancelled.")
        case let .other(text): text
        }
    }

    private static func permissionDeniedMessage(_ action: RemoteAction, _ path: String, _ user: String) -> String {
        switch action {
        case .list: loc("No permission to view \(path) as \(user). Sign in as another user or do it in the terminal with sudo.")
        case .read: loc("No permission to read \(path) as \(user). Sign in as another user or do it in the terminal with sudo.")
        case .write: loc("No permission to write to \(path) as \(user). Sign in as another user or do it in the terminal with sudo.")
        case .delete: loc("No permission to delete \(path) as \(user). Sign in as another user or do it in the terminal with sudo.")
        case .rename: loc("No permission to rename \(path) as \(user). Sign in as another user or do it in the terminal with sudo.")
        case .chmod: loc("No permission to change permissions of \(path) as \(user). Sign in as another user or do it in the terminal with sudo.")
        case .mkdir: loc("No permission to create a folder in \(path) as \(user). Sign in as another user or do it in the terminal with sudo.")
        }
    }

    private static func serverRefusedMessage(_ action: RemoteAction, _ path: String, _ reply: String) -> String {
        switch action {
        case .list: loc("The server refused to view \(path): \(reply)")
        case .read: loc("The server refused to read \(path): \(reply)")
        case .write: loc("The server refused to write to \(path): \(reply)")
        case .delete: loc("The server refused to delete \(path): \(reply)")
        case .rename: loc("The server refused to rename \(path): \(reply)")
        case .chmod: loc("The server refused to change permissions of \(path): \(reply)")
        case .mkdir: loc("The server refused to create a folder in \(path): \(reply)")
        }
    }

    private static func authMethodMessage(_ method: LoginMethod, offered: [String]) -> String {
        let list = offered.isEmpty ? loc("only methods Hostdeck does not support yet, such as GSSAPI")
            : offered.joined(separator: ", ")
        switch method {
        case .password: return loc("The server does not accept password login (it offers: \(list)).")
        case .publicKey: return loc("The server does not accept key login (it offers: \(list)).")
        }
    }
}

extension RemoteError {
    /// `openRead`/`openWrite` refused a directory, FIFO, device or socket.
    public static func notRegularFile(_ path: String) -> RemoteError {
        .other(loc("\(path) is not a regular file: Hostdeck opens regular files only."))
    }

    /// `openWrite(_:continuingAt:)` found a file whose size does not allow going on from there.
    public static func unexpectedSize(_ path: String) -> RemoteError {
        .other(loc("The file \(path) has changed: its size is not the expected one."))
    }

    /// The server refused to run a command (`exec`): the account may not run commands, or the
    /// server forbids them.
    public static var commandRefused: RemoteError { .other(loc("The server refused to run the command.")) }
}

/// How `RemoteFileSystem.openWrite` treats an existing file.
public enum WriteMode: Sendable {
    /// Create the file; `.alreadyExists` if there already is one.
    case createNew
    /// Create the file, or open an existing one truncated to zero length: its permissions and
    /// owner are kept (never delete + create).
    case overwrite
}

/// A remote file open for reading. Reads come in file order.
///
/// Close it when done (also after an error). One that is dropped without `close()` still closes
/// its server handle in the background, but later than an explicit `close()`.
public protocol RemoteFileReader: AnyObject, Sendable {
    /// The file size when it was opened (nil if the server did not say).
    var size: UInt64? { get }
    /// Up to `maxLength` bytes (more than 0) that follow the previous read; empty at the end of
    /// the file. Cancelling the calling task closes the reader and throws `.cancelled`. After an
    /// error every further read throws the same error.
    func read(maxLength: Int) async throws(RemoteError) -> Data
    func close() async
}

/// A remote file open for writing; `write` appends.
///
/// `write` may return before the server has confirmed the data: an error from the server is
/// thrown by a later `write` or by `close()`, and from then on every call throws that same
/// error. Cancelling the calling task stops the writer, closes the file and throws `.cancelled`.
/// Always call `close()`: only its success means every byte was written.
public protocol RemoteFileWriter: AnyObject, Sendable {
    func write(_ data: Data) async throws(RemoteError)
    /// Every byte before this position was confirmed by the server, without a gap (counted from the
    /// start of the file); also readable after an error. nil: the server confirms nothing on the way.
    ///
    /// Bytes past it may be in the file too, with or without gaps. It is final once `close()` has
    /// returned or thrown: until then it may grow, or fall back to where the writer started when the
    /// server refuses to close the file.
    var confirmedOffset: UInt64? { get async }
    /// Waits for every outstanding write to be confirmed, then closes the file.
    func close() async throws(RemoteError)
    /// `close()`, and then the file gets this date, before the connection does anything for anybody else. A server that
    /// does not set it is no error.
    func close(dated date: Date) async throws(RemoteError)
}

/// What a server said is in a folder.
public struct RemoteListing: Sendable {
    public var items: [RemoteItem]
    /// The answer had more in it than `items`: something in the folder is not known.
    public var isIncomplete: Bool
    /// Names that begin with a dot may be missing in the answer, and nothing in it says so.
    public var mayHideDotNames: Bool

    public init(items: [RemoteItem], isIncomplete: Bool = false, mayHideDotNames: Bool = false) {
        self.items = items
        self.isIncomplete = isIncomplete
        self.mayHideDotNames = mayHideDotNames
    }

    /// Without items whose name is a path or no name at all (`RemotePath.isEntryName`): it would lead to something else,
    /// also outside of the folder. What is meant is not known, so the listing is incomplete then.
    var withNamesOnly: RemoteListing {
        guard !items.allSatisfy({ RemotePath.isEntryName($0.name) }) else { return self }
        return RemoteListing(items: items.filter { RemotePath.isEntryName($0.name) }, isIncomplete: true, mayHideDotNames: mayHideDotNames)
    }
}

/// Whether a server can be asked for one item by name, with an answer that says as much as a listing does.
public enum RemoteNameQuestion: Sendable {
    case none
    /// Of a link the answer is about what it leads to, and does not say that there is a link.
    case followsLinks
    case exact
}

public enum RemoteNamedItem: Sendable {
    case item(RemoteItem)
    /// Nothing is there, or the server does not say.
    case unclear
    /// The server does not know the question after all.
    case notUnderstood
}

/// What can be looked at on a server.
public protocol RemoteLooks: AnyObject, Sendable {
    /// Of a connection that is held: it was not there at once, so what was seen before may be out of date.
    var hadToWait: Bool { get }
    /// What `named` can do. `none` unless the file system says otherwise.
    var nameQuestion: RemoteNameQuestion { get async }
    /// The item called `path`, asked for with one request.
    func named(_ path: String) async throws(RemoteError) -> RemoteNamedItem
    /// What is in a folder, for those who conclude something from what is not there. A file system that can leave something
    /// out of a listing says so here.
    func contents(of path: String) async throws(RemoteError) -> RemoteListing
    /// The item at `path`. Of a link to a file, a file system may tell neither size nor date.
    func stat(_ path: String) async throws(RemoteError) -> RemoteItem
    /// What a path leads to, through a link if it is one: size and date are those of the file there.
    func file(behind path: String) async throws(RemoteError) -> RemoteItem
}

extension RemoteLooks {
    public var hadToWait: Bool { false }
    public var nameQuestion: RemoteNameQuestion { get async { .none } }
    public func named(_ path: String) async throws(RemoteError) -> RemoteNamedItem { .notUnderstood }
}

/// What `RemoteFileSystem.holding` lends: each call is made at once, without waiting for a connection.
public protocol RemoteHold: RemoteLooks {
    /// Removes one file or symlink (not a directory), e.g. a partial upload.
    func remove(_ path: String) async throws(RemoteError)
    /// Removes a folder with nothing in it; the server refuses any other.
    func removeEmptyFolder(_ path: String) async throws(RemoteError)
    /// Sets the date of a regular file, in whole seconds. false: the server has no way to do it.
    func setModified(_ path: String, _ date: Date) async throws(RemoteError) -> Bool
}

/// The part of a file system that shows folders and makes them.
public protocol RemoteFolders: RemoteLooks {
    /// `openWrite(.createNew)` never writes over a file, even one that appears at that moment.
    /// true unless the file system says otherwise.
    var createsExclusively: Bool { get }
    /// Whether the dates in the listings read so far are exact (to the second, in a known time zone). true unless the
    /// file system says otherwise.
    var listsExactDates: Bool { get }
    func list(_ path: String) async throws(RemoteError) -> [RemoteItem]
    func mkdir(_ path: String) async throws(RemoteError)
}

extension RemoteFolders {
    /// Says that nothing is missing. One that only passes on what another file system lists has to implement this itself
    /// and pass on what that one says, or files that are there would be taken for missing.
    public func contents(of path: String) async throws(RemoteError) -> RemoteListing { RemoteListing(items: try await list(path)) }
    public func file(behind path: String) async throws(RemoteError) -> RemoteItem { try await stat(path) }
}

/// Every path argument is absolute; an implementation refuses other paths (it never resolves
/// them against its own working directory).
public protocol RemoteFileSystem: RemoteFolders, RemoteHold {
    var user: String { get }
    /// Many files can be open at once at no cost (their requests share one connection), so
    /// transfers open small files many at a time. false unless the file system says otherwise.
    var opensManySmallFiles: Bool { get }
    /// How many files can be open at once before the next one has to wait for a connection; it may change. nil, unless the
    /// file system says otherwise: they do not wait for one.
    var filesAtOnce: Int? { get async }
    /// `openWrite(_:continuingAt:)` only adds to the end of the file, and a writer confirms nothing on the way.
    /// The server may go on storing what it had received after a connection is lost, so the end can still move.
    /// false unless the file system says otherwise.
    var onlyAppends: Bool { get }
    func home() async throws(RemoteError) -> String
    /// The canonical form of an absolute path (symlinks resolved); `.notFound` if it is missing.
    func realpath(_ path: String) async throws(RemoteError) -> String
    /// `rename` itself looks at the new name first and refuses one that is taken, also by a link that leads nowhere,
    /// so that nobody else has to. false unless the file system says otherwise.
    var renameRefusesTaken: Bool { get }
    /// `.cancelled` is thrown only before the server was asked to rename; from then on its answer is
    /// waited for.
    func rename(_ from: String, to: String) async throws(RemoteError)
    /// Directories are removed recursively; a symlink is removed as a link.
    func delete(_ item: RemoteItem) async throws(RemoteError)
    func chmod(_ path: String, _ p: Permissions) async throws(RemoteError)
    /// Opens a regular file (or a symlink to one) for reading; anything else is refused.
    func openRead(_ path: String) async throws(RemoteError) -> RemoteFileReader
    /// Reads from byte `offset`; `size` of the reader stays the size of the whole file. From its end
    /// on there is nothing to read: the first `read` returns no bytes.
    func openRead(_ path: String, from offset: UInt64) async throws(RemoteError) -> RemoteFileReader
    /// Opens `path` for writing from its start. `permissions` apply only when the file is
    /// created (the server's umask still applies). Over an existing file `.overwrite` truncates
    /// it in place (see `WriteMode`).
    ///
    /// `.cancelled` is thrown only before the server was asked to open the file: nothing was
    /// created or truncated. A cancel that arrives once the open is under way is not reported
    /// here; the returned writer throws `.cancelled` on its first `write`/`close`. Other errors
    /// (`.connectionLost` included) leave it unknown whether the server opened the file.
    func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?) async throws(RemoteError) -> RemoteFileWriter
    /// The same, with a look first that decides whether the file may be opened: nothing is waited for between `check` and
    /// the request to open the file, however long a connection was waited for before. What `check` throws is thrown, and
    /// then the server was not asked. `check` gets by with what it is given: another connection may never come free.
    /// When its last question was for the file at `path`, the file is not asked for again.
    func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?,
                   after check: @escaping @Sendable (any RemoteLooks) async throws(RemoteError) -> Void) async throws(RemoteError) -> RemoteFileWriter
    /// Does `body` with a connection that is held meanwhile, so that nothing is waited for between a look and what is
    /// done because of it. `body` gets by with what it is given: another connection may never come free.
    func holding<T: Sendable>(
        _ body: @escaping @Sendable (any RemoteHold) async throws(RemoteError) -> T) async throws(RemoteError) -> T
    /// Opens an existing regular file without truncating it; the first `write` goes to `offset`.
    /// Throws when the file is missing or shorter than `offset`; a file system that can only append
    /// also when it is longer. Its permissions are kept. `.cancelled` is as for `openWrite` above.
    func openWrite(_ path: String, continuingAt offset: UInt64) async throws(RemoteError) -> RemoteFileWriter
    /// Opens `source` for reading and `copy`, a new file, for writing, to copy one into the other.
    /// For file systems whose open files each take a connection of a limited number: this waits
    /// only as long as the two can be had, and throws `.tooManyConnections` when they never can.
    /// After an error neither is open. At most one call at a time on a connection.
    func openToCopy(_ source: String, to copy: String,
                    permissions: Permissions?) async throws(RemoteError) -> (RemoteFileReader, RemoteFileWriter)
    /// true only when it is certain that nothing is at `path`, also no link that leads nowhere: for those who delete
    /// something elsewhere because it is not here. false when there is something and when the server's answer leaves
    /// room for doubt, which `stat` may take for `.notFound`. An error says nothing either way.
    /// `parent`: what is in the folder of `path`, if that was just listed; else it is listed when that is needed.
    func isMissing(_ path: String, parent: RemoteListing?) async throws(RemoteError) -> Bool
}

extension RemoteFileSystem {
    public var opensManySmallFiles: Bool { false }
    public var filesAtOnce: Int? { get async { nil } }
    public var createsExclusively: Bool { true }
    public var listsExactDates: Bool { true }
    public var renameRefusesTaken: Bool { false }
    public var onlyAppends: Bool { false }
    /// For a file system whose calls never wait for a connection. Any other has to implement it itself.
    public func openWrite(_ path: String, mode: WriteMode, permissions: Permissions?,
                          after check: @escaping @Sendable (any RemoteLooks) async throws(RemoteError) -> Void) async throws(RemoteError) -> RemoteFileWriter {
        try await check(self)
        return try await openWrite(path, mode: mode, permissions: permissions)
    }
    /// As above.
    public func holding<T: Sendable>(
        _ body: @escaping @Sendable (any RemoteHold) async throws(RemoteError) -> T) async throws(RemoteError) -> T {
        try await body(self)
    }

    /// Never certain, unless the file system says otherwise.
    public func isMissing(_ path: String, parent: RemoteListing?) async throws(RemoteError) -> Bool { false }

    public func openToCopy(_ source: String, to copy: String,
                           permissions: Permissions?) async throws(RemoteError) -> (RemoteFileReader, RemoteFileWriter) {
        let reader = try await openRead(source)
        do throws(RemoteError) {
            return (reader, try await openWrite(copy, mode: .createNew, permissions: permissions))
        } catch {
            await reader.close()
            throw error
        }
    }

    /// The folder at `path` as the server spells it, when a name in the path was typed in another
    /// spelling (composed, decomposed). nil: there is none, or not exactly one.
    public func storedSpelling(of path: String) async throws(RemoteError) -> String? {
        guard path != "/" else { return path }
        let typedParent = RemotePath.parent(path)
        var parent = typedParent
        var items: [RemoteItem]
        do throws(RemoteError) {
            items = try await list(parent)
        } catch .notFound {
            guard let stored = try await storedSpelling(of: typedParent),
                  ExactText(stored) != ExactText(typedParent) else { return nil }
            parent = stored
            items = try await list(parent)
        }
        let name = RemotePath.lastName(path)
        if items.contains(where: { ExactText($0.name) == ExactText(name) }) { return RemotePath.join(parent, name) }
        items.removeAll { $0.name != name }
        return items.count == 1 ? items[0].path : nil
    }
}
