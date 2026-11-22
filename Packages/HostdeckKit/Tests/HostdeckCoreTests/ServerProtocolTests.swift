import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct ServerProtocolTests {
    @Test func defaultPorts() {
        #expect(ServerProtocol.sftp.defaultPort == 22)
        #expect(ServerProtocol.ftp.defaultPort == 21)
        #expect(ServerProtocol.ftps.defaultPort == 21)
    }

    @Test func portFollowsProtocolOnlyFromDefault() {
        #expect(ServerProtocol.port(afterSwitchingFrom: .sftp, to: .ftp, current: 22) == 21)
        #expect(ServerProtocol.port(afterSwitchingFrom: .sftp, to: .ftp, current: 2222) == 2222)
        #expect(ServerProtocol.port(afterSwitchingFrom: .ftp, to: .ftps, current: 21) == 21)
    }

    @Test func capabilitiesAndNames() {
        #expect(ServerProtocol.allCases.filter(\.supportsTerminal) == [.sftp])
        #expect(ServerProtocol.allCases.filter(\.supportsKeyAuth) == [.sftp])
        #expect(ServerProtocol.allCases.map(\.displayName) == ["SFTP", "FTP", "FTPS"])
        #expect(NameEncoding.allCases.map(\.displayName) == ["Auto", "UTF-8", "Windows-1251"])
    }

    @Test func oldServersJSONDecodes() throws {
        let json = """
        {"id":"11111111-1111-1111-1111-111111111111","name":"n","proto":"sftp","host":"h","port":22,"user":"u","auth":{"password":{}}}
        """
        let s = try JSONDecoder().decode(Server.self, from: Data(json.utf8))
        #expect(s.nameEncoding == nil)
        #expect(s.proto == .sftp)
    }

    @Test func ftpServerRoundTrips() throws {
        let s = Server(name: "f", proto: .ftps, host: "h", port: 21, user: "u", nameEncoding: .windows1251)
        let back = try JSONDecoder().decode(Server.self, from: JSONEncoder().encode(s))
        #expect(back == s)
        #expect(back.nameEncoding == .windows1251)
    }
}
