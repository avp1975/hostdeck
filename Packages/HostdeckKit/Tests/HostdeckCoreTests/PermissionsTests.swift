import Testing
@testable import HostdeckCore

@Suite(.english)
struct PermissionsTests {
    @Test func permissionsOctalAndSymbolic() {
        var p = Permissions(octal: "755")!
        #expect(p.symbolic == "rwxr-xr-x")
        #expect(p.octalString == "0755")
        p[.group, .write] = true
        #expect(p.octalString == "0775")
        #expect(p[.group, .write])
        p[.group, .write] = false
        #expect(p.octalString == "0755")
        #expect(Permissions(octal: "4755")!.octalString == "4755")
        #expect(Permissions(octal: "1777")!.mode == 0o1777)
        #expect(Permissions(octal: "0644")!.mode == 0o644)
        var q = Permissions(octal: "4755")!
        q[.owner, .execute] = false
        #expect(q.octalString == "4655")
    }

    @Test func rejectsInvalid() {
        #expect(Permissions(octal: "9") == nil)
        #expect(Permissions(octal: "") == nil)
        #expect(Permissions(octal: "75") == nil)
        #expect(Permissions(octal: "77777") == nil)
        #expect(Permissions(octal: "rwx") == nil)
    }
}
