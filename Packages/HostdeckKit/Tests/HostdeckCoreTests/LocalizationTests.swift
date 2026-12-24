import Testing
@testable import HostdeckCore

@Suite(.english)
struct LocalizationTests {
    @Test func forcedEnglishResolvesKey() {
        #expect(RemoteError.tlsRequired.userMessage == "The server requires encryption — choose FTPS.")
    }

    @Test func pluralEnglish() {
        #expect(loc("Uploading \(1) objects to \("www")") == "Uploading 1 object to www")
        #expect(loc("Uploading \(3) objects to \("www")") == "Uploading 3 objects to www")
        #expect(loc("Downloading \(1) objects to \("Downloads")") == "Downloading 1 object to Downloads")
        #expect(loc("Downloading \(2) objects to \("Downloads")") == "Downloading 2 objects to Downloads")
        #expect(loc("Copying \(1) objects to \("www")") == "Copying 1 object to www")
        #expect(loc("Copying \(2) objects to \("www")") == "Copying 2 objects to www")
        #expect(loc("Moving \(1) objects to \("www")") == "Moving 1 object to www")
        #expect(loc("Moving \(2) objects to \("www")") == "Moving 2 objects to www")
    }
}
