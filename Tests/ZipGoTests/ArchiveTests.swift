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
        let sidecar = macMetadata.appendingPathComponent("._" + file.lastPathComponent)
        try check(copyfile(file.path, sidecar.path, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR)) == 0,
                  "Generate macOS AppleDouble metadata")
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

        let userFiles = try directory("用户数据")
        let lower = try put(".ds_store", in: userFiles, value: "user document")
        let lowerFolder = try directory("__macosx", under: userFiles)
        try FileManager.default.copyItem(at: sidecar, to: lowerFolder.appendingPathComponent("._中文"))
        let caseResult = try extract(zip([lower, lowerFolder, file], "大小写"), output)
        try check(Data(contentsOf: caseResult.appendingPathComponent(".ds_store")) == Data(contentsOf: lower),
                  "Keep lowercase .ds_store on a case-insensitive volume")
        try check(Data(contentsOf: caseResult.appendingPathComponent("__macosx/._中文")) == Data(contentsOf: sidecar),
                  "Keep lowercase __macosx even when its contents are AppleDouble")
        let emptyMetadata = try directory("__MACOSX", under: try directory("空树"))
        _ = try directory("空目录", under: emptyMetadata)
        let emptyTree = try extract(zip([emptyMetadata], "空目录"), output)
        try check(FileManager.default.fileExists(atPath: emptyTree.appendingPathComponent("空目录").path),
                  "Empty directories are user data")
        // The old six-byte fixture shares only the magic, not an AppleDouble header.
        let shortHeader = Data([0, 5, 0x16, 7, 0, 0])
        try shortHeader.write(to: macMetadata.appendingPathComponent("._中文"))
        let mixed = try extract(zip([file, macMetadata], "混合内容"), output)
        try check(Data(contentsOf: mixed.appendingPathComponent("__MACOSX/._中文")) == shortHeader,
                  "An incomplete AppleDouble header must not trigger removal")
        try check(Data(contentsOf: mixed.appendingPathComponent("__MACOSX/" + sidecar.lastPathComponent)) ==
                  Data(contentsOf: sidecar), "Preserve the whole mixed metadata directory")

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

        for (index, stem) in [String(repeating: "a", count: 251),
                              String(repeating: "👩‍💻", count: 50) + "文"].enumerated() {
            let longFile = try put(stem + ".txt", in: source, value: "long name")
            let packed = try zip([longFile], stem)
            let duplicate = try zip([longFile], stem)
            let expectedBase = index == 0 ? String(repeating: "a", count: 249) : String(repeating: "👩‍💻", count: 49)
            try check(duplicate.lastPathComponent == expectedBase + " 2.zip", "Safe archive collision suffix")
            let original = try extract(packed, output)
            try Data("keep".utf8).write(to: original)
            let numbered = try extract(packed, output)
            try check(numbered.lastPathComponent == expectedBase + " 2.txt", "Safe file collision suffix")
            try check(Data(contentsOf: numbered) == Data(contentsOf: longFile), "Numbered content")
            try check(Data(contentsOf: original) == Data("keep".utf8), "No overwrite on long names")
        }
        let protected = try put("只读.txt", in: source)
        try check(chmod(protected.path, 0o444) == 0, "Prepare read-only input")
        for format in ArchiveFormat.allCases {
            let packed = try zip([protected], "只读", format: format)
            try check(quarantine.withUnsafeBytes {
                setxattr(packed.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) == 0
            }, "Set quarantine on read-only content archive")
            let recovered = try extract(packed, output)
            var info = stat()
            try check(lstat(recovered.path, &info) == 0 && info.st_mode & 0o7777 == 0o444,
                      "Restore read-only \(format.title) file without privileged bits")
            var marker = Data(count: quarantine.count)
            let length = marker.withUnsafeMutableBytes {
                getxattr(recovered.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0)
            }
            try check(length == quarantine.count && marker == quarantine, "Read-only file remains quarantined")
        }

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

        for (ext, expected) in [("tar", "材料"), ("tar.gz", "材料 2"), ("tgz", "材料 3")] {
            let tar = archives.appendingPathComponent("材料.\(ext)")
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            command.arguments = [ext == "tar" ? "-cf" : "-czf", tar.path, "-C", source.path,
                                 file.lastPathComponent, hidden.lastPathComponent]
            try command.run()
            command.waitUntilExit()
            try check(command.terminationStatus == 0, "Generate \(ext) fixture")
            let result = try extract(tar, output)
            try check(result.lastPathComponent == expected, "\(ext) grouping")
            try check(Data(contentsOf: result.appendingPathComponent(file.lastPathComponent)) == Data(contentsOf: file),
                      "\(ext) contents")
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
        let full = try put("full-engine", in: root, value: """
        #!/bin/sh
        printf '%34000s\\nSystem ERROR:\\nerrno=28 : No space left on device\\n' warn >&2
        exit 2
        """)
        try check(chmod(full.path, 0o700) == 0, "Make full volume fixture executable")
        do {
            _ = try ArchiveService(engine: full).extract(single, to: output, password: nil,
                                                        cancellation: ArchiveCancellation())
            throw CheckFailure(message: "A full disk must not publish a result")
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC) {
            try check(ArchiveService.userMessage(for: error).contains("空间不足"), "Explain full volume")
        }
        try checkListHandling(service: service, root: root, archives: archives, output: output)
        for code in [EROFS, ENOSPC, EACCES, ENOENT, ENAMETOOLONG, EIO] {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                                userInfo: [NSLocalizedDescriptionKey: "/private/.zipgo-sample/stderr"])
            let message = ArchiveService.userMessage(for: error)
            try check(!message.isEmpty && !message.contains(".zipgo-"), "Hide private work paths")
        }
        let wrappedReadOnly = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
                                      userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain,
                                                                              code: Int(EROFS))])
        try check(ArchiveService.userMessage(for: wrappedReadOnly).contains("只读"),
                  "Explain an underlying read-only volume error")
        for destination in [output, archives] {
            let entries = try FileManager.default.contentsOfDirectory(atPath: destination.path)
            try check(!entries.contains(where: { $0.hasPrefix(".zipgo-") }), "Temporary outputs cleaned")
        }
        print("ZipGo checks passed")
    }

    private static func checkListHandling(service: ArchiveService, root: URL, archives: URL, output: URL) throws {
        // Far fewer than 4096 arguments, but their combined byte length requires a list.
        let parent = root.appendingPathComponent(String(repeating: "a", count: 190))
        let folder = parent.appendingPathComponent(String(repeating: "b", count: 190))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var inputs: [URL] = []
        for index in 0..<1_300 {
            let entry = folder.appendingPathComponent("文档-\(index).txt")
            try Data(String(index).utf8).write(to: entry)
            inputs.append(entry)
        }
        let special = folder.appendingPathComponent("@样例\" ?*\n \r.txt")
        try Data("literal".utf8).write(to: special)
        inputs.append(special)
        let archive = try service.compress(inputs, to: archives, name: "清单", format: .sevenZip,
                                           password: "测试", cancellation: ArchiveCancellation())
        let result = try service.extract(archive, to: output, password: "测试", cancellation: ArchiveCancellation())
        try check(FileManager.default.contentsOfDirectory(atPath: result.path).count == inputs.count,
                  "Every selected entry and no list file in encrypted 7z")
        try check(Data(contentsOf: result.appendingPathComponent(special.lastPathComponent)) == Data("literal".utf8),
                  "CR/LF path is passed literally alongside the list")

        let marker = archives.appendingPathComponent("manifest-path")
        let engine = root.appendingPathComponent("list-check")
        let script = """
        #!/bin/sh
        for arg in "$@"; do
          case "$arg" in
            -i@*) list=${arg#-i@} ;;
          esac
        done
        [ -f "$list" ] && [ "$(/usr/bin/stat -f '%Lp' "$list")" = 600 ] || exit 1
        printf '%s' "$list" > ../manifest-path
        exec /bin/sleep 30
        """
        try Data(script.utf8).write(to: engine)
        try check(chmod(engine.path, 0o700) == 0, "Make manifest check executable")
        let token = ArchiveCancellation()
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: marker.path) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            token.cancel()
        }
        try expect(.cancelled) {
            try ArchiveService(engine: engine).compress(inputs, to: archives, name: "取消清单", format: .zip,
                                                         password: nil, cancellation: token)
        }
        let manifest = try String(contentsOf: marker, encoding: .utf8)
        try check(!manifest.isEmpty && !FileManager.default.fileExists(atPath: manifest),
                  "Cancelled process removes its private manifest")
        let renamed = parent.appendingPathComponent("\n" + folder.lastPathComponent)
        try FileManager.default.moveItem(at: folder, to: renamed)
        let literals = inputs.map { renamed.appendingPathComponent($0.lastPathComponent) }
        try expect(.inputListTooLarge) {
            try service.compress(literals, to: archives, name: "换行超限", format: .zip,
                                 password: nil, cancellation: ArchiveCancellation())
        }
        try check(!FileManager.default.fileExists(atPath: archives.appendingPathComponent("换行超限.zip").path),
                  "An unrepresentable list never publishes an incomplete archive")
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
