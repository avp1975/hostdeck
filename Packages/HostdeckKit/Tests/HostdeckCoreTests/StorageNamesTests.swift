import Testing
@testable import HostdeckCore

@Suite(.english) struct StorageNamesTests {
    @Test func storageFolderNames() {
        #expect(StorageNames.folderName == "Hostdeck")
        #expect(StorageNames.legacyFolderName == "Harbor")
        #expect(StorageNames.keychainService == "io.github.avp1975.hostdeck")
        #expect(ServerStore.defaultFileURL.path.hasSuffix("/Hostdeck/servers.json"))
    }
}
