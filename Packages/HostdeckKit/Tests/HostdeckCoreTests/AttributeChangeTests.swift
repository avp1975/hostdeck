import Testing
@testable import HostdeckCore

@Suite(.english)
struct AttributeChangeTests {
    @Test func mixedBitsStayMixedUntilTouched() {
        let edit = PermissionsEdit(originals: [Permissions(octal: "644"), Permissions(octal: "600")])
        #expect(edit.state(.group, .read) == .mixed)
        #expect(edit.state(.owner, .read) == .on)
        #expect(edit.state(.owner, .execute) == .off)
        #expect(edit.applied(to: Permissions(octal: "600")!).mode == 0o600)
        #expect(!edit.isChanged)
        #expect(edit.commonOctalString == nil)
    }

    @Test func touchedBitChangesOnlyThatBit() {
        var edit = PermissionsEdit(originals: [Permissions(octal: "644"), Permissions(octal: "600")])
        edit.set(.others, .read, on: true)
        #expect(edit.applied(to: Permissions(octal: "644")!).mode == 0o644)
        #expect(edit.applied(to: Permissions(octal: "600")!).mode == 0o604)
        #expect(edit.isChanged)
        #expect(edit.state(.others, .read) == .on)
    }

    @Test func octalReplacesWholeModeKeepingSpecialBits() {
        var edit = PermissionsEdit(originals: [Permissions(octal: "4644")])
        edit.setOctalText("755")
        #expect(edit.applied(to: Permissions(octal: "4644")!).mode == 0o4755)
        edit.setOctalText("0755")
        #expect(edit.applied(to: Permissions(octal: "4644")!).mode == 0o755)
        edit.setOctalText("9")
        #expect(edit.octal == nil)
    }

    @Test func stateFollowsTypedOctal() {
        var edit = PermissionsEdit(originals: [Permissions(octal: "644"), Permissions(octal: "600")])
        edit.set(.others, .write, on: true)
        edit.setOctalText("751")
        #expect(edit.state(.owner, .execute) == .on)
        #expect(edit.state(.group, .read) == .on)
        #expect(edit.state(.group, .write) == .off)
        #expect(edit.state(.others, .read) == .off)
        #expect(edit.state(.others, .write) == .off)
        #expect(edit.state(.others, .execute) == .on)
        // Invalid text drops the typed value: back to the items' own bits.
        edit.setOctalText("75")
        #expect(edit.state(.group, .read) == .mixed)
        #expect(edit.state(.owner, .execute) == .off)
    }

    @Test func commonOctalForEqualItems() {
        let edit = PermissionsEdit(originals: [Permissions(octal: "644"), Permissions(octal: "644")])
        #expect(edit.commonOctalString == "0644")
    }

    @Test func ownerNameValidation() {
        for ok in ["www-data", "deploy", "1000", "user$", "_x", "a.b"] { #expect(OwnerName.isValid(ok), "\(ok)") }
        for bad in ["-R", "a b", "$(id)", "x;rm", "'a'", "", "a/b", "a:b", String(repeating: "a", count: 33)] {
            #expect(!OwnerName.isValid(bad), "\(bad)")
        }
    }
}
