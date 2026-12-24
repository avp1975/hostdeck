import Foundation
import HostdeckCore
import Testing

/// In the empty folder `dir`: a file and a folder with composed names are downloaded to `temp` by
/// `TransferManager` and uploaded again with "Replace". The server must end with the same names and
/// the Mac's contents; a typed decomposed path must find the folder.
@MainActor public func checkRoundTripOfComposedNames(_ fs: RemoteFileSystem, dir: String, temp: URL) async throws {
    let file = "\u{439}.txt", folder = "\u{439}"
    func write(_ path: String, _ text: String) async throws {
        let writer = try await fs.openWrite(path, mode: .createNew, permissions: nil)
        try await writer.write(Data(text.utf8))
        try await writer.close()
    }
    func read(_ path: String) async throws -> String {
        let reader = try await fs.openRead(path)
        let data = try await reader.read(maxLength: 1000)
        await reader.close()
        return String(decoding: data, as: UTF8.self)
    }
    func finish(_ job: TransferJob) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while job.isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty, "\(job.failures)")
    }
    func names(_ path: String) async throws -> Set<ExactText> { Set(try await fs.list(path).map { ExactText($0.name) }) }

    try await write("\(dir)/\(file)", "server")
    try await fs.mkdir("\(dir)/\(folder)")
    try await write("\(dir)/\(folder)/\(file)", "server")

    let manager = TransferManager(fileSystem: { () async throws(RemoteError) -> RemoteFileSystem in fs },
                                  local: RealLocalFileSystem())
    var questions = 0
    manager.askConflict = { _ in
        questions += 1
        return (.replace, false)
    }
    try await finish(manager.download(try await fs.list(dir), to: temp))
    let sources = [file, folder].map { temp.appending(path: $0) }
    #expect(ExactText(sources[0].lastPathComponent) == ExactText("\u{438}\u{306}.txt"))
    try Data("mac".utf8).write(to: sources[0])
    try Data("mac".utf8).write(to: sources[1].appending(path: file))
    try await finish(manager.upload(sources, to: dir))

    #expect(questions == 2)
    #expect(try await names(dir) == [ExactText(file), ExactText(folder)])
    #expect(try await names("\(dir)/\(folder)") == [ExactText(file)])
    #expect(try await read("\(dir)/\(file)") == "mac")
    #expect(try await read("\(dir)/\(folder)/\(file)") == "mac")
    #expect(try await fs.storedSpelling(of: "\(dir)/\u{438}\u{306}").map(ExactText.init) == ExactText("\(dir)/\(folder)"))
}
