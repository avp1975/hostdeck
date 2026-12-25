import Testing
@testable import HostdeckCore

@Suite(.english)
struct RemoteErrorTests {
    @Test func errorMessages() {
        #expect(RemoteError.permissionDenied(action: .write, path: "/etc/nginx/nginx.conf", user: "deploy").userMessage
            == "No permission to write to /etc/nginx/nginx.conf as deploy. Sign in as another user or do it in the terminal with sudo.")
        let inner = RemoteError.permissionDenied(action: .delete, path: "/a/b", user: "u")
        #expect(RemoteError.stoppedAt(path: "/a/b", reason: inner).userMessage
            == "Deletion stopped at /a/b. " + inner.userMessage)
        #expect(RemoteError.shellUnavailable(reason: "denied").userMessage
            == "The server did not allow opening a terminal: denied. Files remain available.")
        #expect(RemoteError.hostKeyRevoked(fingerprint: "SHA256:abc").userMessage
            == "The server key was revoked (SHA256:abc). Connection blocked.")
    }

    @Test func actionWords() {
        let words: [(RemoteAction, String)] = [
            (.list, "view"), (.read, "read"), (.write, "write to"), (.delete, "delete"),
            (.rename, "rename"), (.chmod, "change permissions of"), (.mkdir, "create a folder in"),
        ]
        for (a, w) in words {
            #expect(RemoteError.permissionDenied(action: a, path: "/p", user: "u").userMessage.hasPrefix("No permission to \(w) /p as u."))
        }
    }

    @Test func otherMessages() {
        #expect(RemoteError.notFound(path: "/x").userMessage == "/x not found.")
        #expect(RemoteError.alreadyExists(path: "/x").userMessage == "/x already exists.")
        #expect(RemoteError.connectionLost.userMessage == "Connection to the server lost.")
        #expect(RemoteError.authFailed.userMessage == "Incorrect user name or password.")
        #expect(RemoteError.passphraseRequired.userMessage == "The key is encrypted — a passphrase is required.")
        #expect(RemoteError.wrongPassphrase.userMessage == "Incorrect key passphrase.")
        #expect(RemoteError.unsupportedKeyType("dsa").userMessage == "dsa keys are not supported. Use ed25519, ECDSA or RSA.")
        #expect(RemoteError.keyFileNotReadable("/k").userMessage == "Could not read the key file /k.")
        #expect(RemoteError.hostUnreachable("h").userMessage == "Could not connect to h: the server is unreachable.")
        #expect(RemoteError.timeout.userMessage == "The server did not respond in time.")
        #expect(RemoteError.hostKeyRejected.userMessage == "Connection cancelled: the server key was not trusted.")
        #expect(RemoteError.cancelled.userMessage == "Cancelled.")
        #expect(RemoteError.other("text").userMessage == "text")
    }

    @Test func loginAndConnectionMessages() {
        #expect(RemoteError.authMethodNotOffered(method: .password, offered: ["publickey"]).userMessage
            == "The server does not accept password login (it offers: publickey).")
        #expect(RemoteError.authMethodNotOffered(method: .publicKey, offered: ["password", "hostbased"]).userMessage
            == "The server does not accept key login (it offers: password, hostbased).")
        #expect(RemoteError.authMethodNotOffered(method: .password, offered: []).userMessage
            == "The server does not accept password login (it offers: only methods Hostdeck does not support yet, such as GSSAPI).")
        #expect(RemoteError.nextStepNotSupported(offered: ["publickey", "hostbased"]).userMessage
            == "The server wants one more sign-in step that Hostdeck does not support (publickey, hostbased).")
        #expect(RemoteError.nextStepNotSupported(offered: []).userMessage
            == "The server wants one more sign-in step that Hostdeck does not support.")
        #expect(RemoteError.keyRejected(path: "~/.ssh/id_ed25519", user: "deploy").userMessage
            == "The server did not accept the key ~/.ssh/id_ed25519 for user deploy.")
        #expect(RemoteError.connectionReset.userMessage == "The server closed the connection.")
        #expect(RemoteError.notSSH.userMessage == "The server did not answer with SSH — check the port.")
    }

    @Test func ftpMessages() {
        #expect(RemoteError.notFTP.userMessage == "The server did not answer with FTP — check the port.")
        #expect(RemoteError.ftpsNotSupported.userMessage == "The server does not support FTPS. If your host offers no encryption, choose FTP.")
        #expect(RemoteError.tlsRequired.userMessage == "The server requires encryption — choose FTPS.")
        #expect(RemoteError.certificateRejected.userMessage == "Connection cancelled: the server certificate was not trusted.")
        #expect(RemoteError.tooManyConnections.userMessage
            == "Too many connections from your address. Close other connections and try again.")
        #expect(RemoteError.dataConnectionFailed(reply: "Cannot open data connection").userMessage
            == "The connection for transferring the file failed: Cannot open data connection")
        #expect(RemoteError.dataConnectionFailed(reply: nil).userMessage
            == "The connection for the file was cut off, so the file may be incomplete.")
        #expect(RemoteError.serverRefused(action: .write, path: "/a/b", reply: "550 Permission denied").userMessage
            == "The server refused to write to /a/b: 550 Permission denied")
    }

    @Test func signInQuestionMessages() {
        #expect(RemoteError.answerRefused.userMessage == "The server did not accept the answer.")
        #expect(RemoteError.signInRefused.userMessage == "The server refused the sign-in.")
        #expect(RemoteError.answerTimedOut.userMessage == "The server closed the connection while waiting for the answer.")
        #expect(RemoteError.signInNeedsAnswer.userMessage == "Signing in needs your answer.")
    }

    @Test func itemBasics() {
        let item = RemoteItem(path: "/a/.env", name: ".env", kind: .file)
        #expect(item.isHidden)
        #expect(item.id == ExactText("/a/.env"))
    }
}
