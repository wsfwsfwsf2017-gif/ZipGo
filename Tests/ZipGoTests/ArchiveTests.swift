import Darwin
import Foundation
import ZipGoCore
import ZipGoShared

private struct CheckFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main
enum ArchiveChecks {
    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func run() throws {
        guard CommandLine.arguments.count == 2 else {
            throw CheckFailure(message: "Usage: ZipGoChecks /absolute/path/to/7zz")
        }
        let service = ArchiveService(engine: URL(fileURLWithPath: CommandLine.arguments[1]))
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let base = ProcessInfo.processInfo.environment["ZIPGO_CHECK_VOLUME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("ZipGoChecks-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        func directory(_ name: String, under parent: URL = root) throws -> URL {
            let url = parent.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        func put(_ name: String, in directory: URL, value: String = "ZipGo") throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data(value.utf8).write(to: url)
            return url
        }
        func zip(_ inputs: [URL], _ name: String, format: ArchiveFormat = .zip,
                 password: String? = nil) throws -> URL {
            try service.compress(inputs, to: archives, name: name, format: format, password: password,
                                 cancellation: ArchiveCancellation())
        }
        func extract(_ file: URL, _ destination: URL, password: String? = nil) throws -> URL {
            try service.extract(file, to: destination, password: password, cancellation: ArchiveCancellation())
        }

        let source = try directory("材料")
        let archives = try directory("archives")
        let output = try directory("output")
        let file = try put("中文 [资料].txt", in: source)
        let hidden = try put(".env", in: source, value: "test-only")
        let macMetadata = try directory("__MACOSX", under: source)
        try Data([0, 5, 0x16, 7, 0, 0]).write(to: macMetadata.appendingPathComponent("._中文"))
        let store = try put(".DS_Store", in: source)
        try check(FinderRequest.compressionName(for: [file]) == "中文 [资料]", "Single file naming")
        try check(FinderRequest.compressionName(for: [hidden]) == ".env", "Hidden file naming")
        let dottedFolder = try directory("项目.v2", under: source)
        try check(FinderRequest.compressionName(for: [dottedFolder]) == "项目.v2", "Directory naming")
        try check(FinderRequest.compressionName(for: [file, hidden]) == "材料", "Multiple item naming")
        try check(FinderAction.available(for: [file, archives], allArchives: false) == [.compressAs],
                  "Cross-directory actions")
        try check(FinderAction.available(for: [file], allArchives: true).count == 4, "Archive menu actions")

        let single = try zip([file, macMetadata, store], "单文件")
        let quarantine = Data("0081;00000000;ZipGoCheck;".utf8)
        try check(quarantine.withUnsafeBytes {
            setxattr(single.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) == 0
        }, "Set test quarantine")
        let first = try extract(single, output)
        try check(first.lastPathComponent == file.lastPathComponent, "Single file extracted directly")
        try check(Data(contentsOf: first) == Data(contentsOf: file), "Single file content")
        try check(getxattr(first.path, "com.apple.quarantine", nil, 0, 0, 0) == quarantine.count,
                  "Quarantine propagated")
        let collision = try extract(single, output)
        try check(collision.lastPathComponent == "中文 [资料] 2.txt", "Collision numbered")

        let nested = try directory("原始文件夹", under: source)
        _ = try put("文档", in: nested)
        let loneFolder = try extract(zip([nested], "单文件夹"), output)
        try check(loneFolder.lastPathComponent == "原始文件夹", "Single folder extracted directly")
        let multiple = try extract(zip([file, hidden], "多文件", format: .sevenZip), output)
        try check(multiple.lastPathComponent == "多文件", "Multiple items grouped")
        try check(FileManager.default.fileExists(atPath: multiple.appendingPathComponent(".env").path),
                  "User dotfile preserved")
        try check(Data(contentsOf: multiple.appendingPathComponent(file.lastPathComponent)) == Data(contentsOf: file),
                  "7z content")

        for (format, password) in [(ArchiveFormat.zip, "test only 123"), (.sevenZip, "本地测试 密码")] {
            let encrypted = try zip([file], "encrypted", format: format, password: password)
            try expect(.passwordRequired) { try extract(encrypted, output) }
            try expect(.incorrectPassword) { try extract(encrypted, output, password: "incorrect") }
            let result = try extract(encrypted, output, password: password)
            try check(Data(contentsOf: result) == Data(contentsOf: file), "Encrypted \(format.title) content")
        }
        try check(!ArchiveService.isValidPassword("中文", creating: .zip), "ZIP password validation")
        for version in [4, 5] {
            let rar = fixtures.appendingPathComponent("encrypted-rar\(version).rar")
            try expect(.passwordRequired) { try extract(rar, output) }
            try expect(.incorrectPassword) { try extract(rar, output, password: "incorrect") }
            let result = try extract(rar, output, password: "password")
            let text = try String(contentsOf: result.appendingPathComponent("a.txt"), encoding: .utf8)
            try check(text.trimmingCharacters(in: .whitespacesAndNewlines) == "This is from a.txt", "RAR\(version) content")
        }

        for ext in ["tar", "tar.gz"] {
            let tar = archives.appendingPathComponent("材料.\(ext)")
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            command.arguments = [ext == "tar" ? "-cf" : "-czf", tar.path, "-C", source.path,
                                 file.lastPathComponent, hidden.lastPathComponent]
            try command.run()
            command.waitUntilExit()
            try check(command.terminationStatus == 0, "Generate \(ext) fixture")
            let result = try extract(tar, output)
            try check(result.lastPathComponent == (ext == "tar" ? "材料" : "材料 2"), "\(ext) grouping")
        }

        let corrupt = try put("corrupt.zip", in: archives)
        try expect(.engineFailed) { try extract(corrupt, output) }
        let traversal = fixtures.appendingPathComponent("traversal.zip")
        let guarded = try put("zipgo-outside.txt", in: root, value: "unchanged")
        let extracted = try extract(traversal, output)
        try check(String(contentsOf: guarded, encoding: .utf8) == "unchanged", "No overwrite outside staging")
        try check(!FileManager.default.fileExists(atPath: output.appendingPathComponent("zipgo-outside.txt").path),
                  "No traversal output outside result")
        let link = extracted.appendingPathComponent("link")
        try check(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
                  "Archive link is not restored")

        try expect(.outputInsideInput) {
            try service.compress([source], to: nested, name: "recursive", format: .zip, password: nil,
                                 cancellation: ArchiveCancellation())
        }
        let fake = try put("slow-engine", in: root, value: "#!/bin/sh\nexec /bin/sleep 30\n")
        try check(chmod(fake.path, 0o700) == 0, "Make cancellation fixture executable")
        let token = ArchiveCancellation()
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(150)) { token.cancel() }
        let start = Date()
        try expect(.cancelled) {
            try ArchiveService(engine: fake).extract(single, to: output, password: nil, cancellation: token)
        }
        try check(Date().timeIntervalSince(start) < 5, "A running process is cancelled promptly")
        for destination in [output, archives] {
            let entries = try FileManager.default.contentsOfDirectory(atPath: destination.path)
            try check(!entries.contains(where: { $0.hasPrefix(".zipgo-") }), "Temporary outputs cleaned")
        }
        print("ZipGo checks passed")
    }

    private static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw CheckFailure(message: message) }
    }

    private static func expect(_ error: ArchiveFailure, _ work: () throws -> URL) throws {
        do {
            _ = try work()
            throw CheckFailure(message: "Expected \(error)")
        } catch let actual as ArchiveFailure {
            try check(actual.localizedDescription == error.localizedDescription,
                      "Expected \(error), received \(actual)")
        }
    }
}
