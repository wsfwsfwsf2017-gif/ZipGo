import Darwin
import Foundation
import ZipGoShared

public enum ArchiveFailure: LocalizedError {
    case cancelled, passwordRequired, incorrectPassword, invalidPassword, invalidName
    case unsupportedArchive, emptyArchive, unsupportedItem(String), duplicateName(String)
    case outputInsideInput, engineMissing, engineFailed

    public var errorDescription: String? {
        switch self {
        case .cancelled: "操作已取消"
        case .passwordRequired: "这个压缩包需要密码"
        case .incorrectPassword: "密码不正确，或压缩包的加密数据已损坏"
        case .invalidPassword: "密码不能为空或包含换行。ZIP 密码须为 1–99 个可打印 ASCII 字符。"
        case .invalidName: "请输入有效的压缩包名称"
        case .unsupportedArchive: "无法识别这个压缩包，或其格式不受支持"
        case .emptyArchive: "压缩包内没有可解出的文件"
        case .unsupportedItem(let name): "无法处理「\(name)」中的链接或特殊文件"
        case .duplicateName(let name): "所选项目含有同名的「\(name)」，请分别压缩"
        case .outputInsideInput: "请选择所选文件夹之外的输出位置"
        case .engineMissing: "找不到 ZipGo 的压缩引擎，请重新安装应用"
        case .engineFailed: "压缩或解压失败。请检查文件是否损坏、可读，以及目标位置的权限和剩余空间。"
        }
    }
}

public final class ArchiveCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var processes: [Process] = []

    public init() {}

    public func cancel() {
        lock.lock()
        cancelled = true
        for process in processes where process.isRunning { process.terminate() }
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func check() throws {
        if isCancelled { throw ArchiveFailure.cancelled }
    }

    func start(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw ArchiveFailure.cancelled }
        try process.run()
        processes.append(process)
    }

    func remove(_ process: Process) {
        lock.lock()
        processes.removeAll { $0 === process }
        lock.unlock()
    }
}

public struct ArchiveService: Sendable {
    let engine: URL
    private var fm: FileManager { .default }

    public init(engine: URL) { self.engine = engine }

    public static func isValidPassword(_ password: String, creating format: ArchiveFormat? = nil) -> Bool {
        guard !password.isEmpty, !password.utf8.contains(where: { [0, 10, 13].contains($0) }) else { return false }
        if format == .zip {
            return password.utf8.count <= 99 && password.utf8.allSatisfy { (32...126).contains($0) }
        }
        return true
    }

    public static func isValidArchiveName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") &&
            !name.contains(":") && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public func compress(_ inputs: [URL], to destination: URL, name: String, format: ArchiveFormat,
                         password: String?, cancellation: ArchiveCancellation) throws -> URL {
        guard !inputs.isEmpty else { throw ArchiveFailure.engineFailed }
        guard Self.isValidArchiveName(name) else { throw ArchiveFailure.invalidName }
        if let password, !Self.isValidPassword(password, creating: format) {
            throw ArchiveFailure.invalidPassword
        }
        let output = destination.resolvingSymlinksInPath().standardizedFileURL
        var names = Set<String>()
        for input in inputs {
            let key = input.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
            guard names.insert(key).inserted else { throw ArchiveFailure.duplicateName(input.lastPathComponent) }
            try walk(input, cancellation: cancellation) { url, info in
                guard isDirectory(info) || isRegular(info) else {
                    throw ArchiveFailure.unsupportedItem(url.lastPathComponent)
                }
                if url == input && isDirectory(info) {
                    let source = url.resolvingSymlinksInPath().standardizedFileURL.path
                    if source == "/" || output.path == source || output.path.hasPrefix(source + "/") {
                        throw ArchiveFailure.outputInsideInput
                    }
                }
            }
        }

        return try withStage(in: output) { stage in
            let archive = stage.appendingPathComponent("output.\(format.rawValue)")
            var options = ["a", "-t\(format.rawValue)", "-mx=3", "-snl", "-spd"]
            if password != nil {
                options += ["-p", format == .zip ? "-mem=AES256" : "-mhe=on"]
            }
            try run(options + ["--", archive.path] + inputs.map(\.path), in: stage,
                    password: password, mayNeedPassword: false, cancellation: cancellation)
            return try publish(archive, in: output, name: name + "." + format.rawValue,
                               cancellation: cancellation)
        }
    }

    public func extract(_ archive: URL, to destination: URL, password: String?,
                        cancellation: ArchiveCancellation) throws -> URL {
        guard let kind = ArchiveKind(url: archive), isRegular(try fileStat(archive)) else {
            throw ArchiveFailure.unsupportedArchive
        }
        if let password, !Self.isValidPassword(password) { throw ArchiveFailure.invalidPassword }
        let output = destination.resolvingSymlinksInPath().standardizedFileURL
        let quarantine = try quarantineData(at: archive)
        return try withStage(in: output) { stage in
            let payload = stage.appendingPathComponent("payload", isDirectory: true)
            try fm.createDirectory(at: payload, withIntermediateDirectories: false)
            let options = ["x", "-y", "-aou", "-spod", "-snl-", "-snh-", "-o\(payload.path)"]
            if kind == .gzipTar {
                try run(options + ["-ttar", "-si"], in: stage, password: nil, mayNeedPassword: false,
                        gzipSource: archive, cancellation: cancellation)
            } else {
                let format = try extractionSwitch(for: kind, archive: archive)
                try run(options + [format, "--", archive.path], in: stage, password: password,
                        mayNeedPassword: kind.acceptsPassword, cancellation: cancellation)
            }

            try walk(payload, cancellation: cancellation) { url, info in
                guard isDirectory(info) || (isRegular(info) && info.st_nlink == 1) else {
                    throw ArchiveFailure.unsupportedItem(url.lastPathComponent)
                }
                let usable: mode_t = isDirectory(info) ? 0o700 : 0o600
                try makeAccessible(url, permissions: (info.st_mode & 0o777) | usable)
            }
            try removeRootMetadata(from: payload)
            let entries = try fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
            guard let first = entries.first else { throw ArchiveFailure.emptyArchive }
            let result = entries.count == 1 ? first : payload
            let name = entries.count == 1 ? first.lastPathComponent : ArchiveKind.stem(of: archive)
            return try publish(result, in: output, name: name, quarantine: quarantine, cancellation: cancellation)
        }
    }

    private func extractionSwitch(for kind: ArchiveKind, archive: URL) throws -> String {
        switch kind {
        case .zip: return "-tzip"
        case .sevenZip: return "-t7z"
        case .tar, .gzipTar: return "-ttar"
        case .rar:
            let file = try FileHandle(forReadingFrom: archive)
            defer { try? file.close() }
            let signature = try file.read(upToCount: 8) ?? Data()
            if signature.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]) { return "-trar5" }
            if signature.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]) { return "-trar" }
            throw ArchiveFailure.unsupportedArchive
        }
    }

    private func removeRootMetadata(from folder: URL) throws {
        let metadata = folder.appendingPathComponent(".DS_Store")
        if fm.fileExists(atPath: metadata.path), isRegular(try fileStat(metadata)) {
            try fm.removeItem(at: metadata)
        }
        let macOS = folder.appendingPathComponent("__MACOSX")
        if fm.fileExists(atPath: macOS.path), isDirectory(try fileStat(macOS)), try onlyAppleDouble(in: macOS) {
            try fm.removeItem(at: macOS)
        }
    }

    private func onlyAppleDouble(in folder: URL) throws -> Bool {
        for entry in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) {
            if try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                if try !onlyAppleDouble(in: entry) { return false }
            } else {
                guard entry.lastPathComponent.hasPrefix("._") else { return false }
                let file = try FileHandle(forReadingFrom: entry)
                defer { try? file.close() }
                guard try file.read(upToCount: 4) == Data([0, 5, 0x16, 7]) else { return false }
            }
        }
        return true
    }

    private func withStage(in destination: URL, perform: (URL) throws -> URL) throws -> URL {
        let stage = destination.appendingPathComponent(".zipgo-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            if (try? fm.removeItem(at: stage)) == nil {
                try? walk(stage, cancellation: ArchiveCancellation()) { url, info in
                    if isDirectory(info) { try makeAccessible(url, permissions: 0o700) }
                }
                try? fm.removeItem(at: stage)
            }
        }
        return try perform(stage)
    }

    private func run(_ arguments: [String], in stage: URL, password: String?, mayNeedPassword: Bool,
                     gzipSource: URL? = nil, cancellation: ArchiveCancellation) throws {
        guard fm.isExecutableFile(atPath: engine.path) else { throw ArchiveFailure.engineMissing }
        let diagnostic = stage.appendingPathComponent("stderr")
        guard fm.createFile(atPath: diagnostic.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw ArchiveFailure.engineFailed }
        let errors = try FileHandle(forUpdating: diagnostic)
        defer { try? errors.close() }

        let input = Pipe()
        let flags = ["-bso0", "-bsp0", "-bse2"]
        let process = child([arguments[0]] + flags + arguments.dropFirst(), in: stage, errors: errors)
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        var gzip: Process?
        defer {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            cancellation.remove(process)
            if let gzip {
                if gzip.isRunning { gzip.terminate(); gzip.waitUntilExit() }
                cancellation.remove(gzip)
            }
        }
        try cancellation.start(process)
        if let gzipSource {
            let producer = child(["x", "-tgzip", "-so", "-bsp0", "-bse2", "--", gzipSource.path],
                                 in: stage, errors: errors)
            gzip = producer
            producer.standardInput = FileHandle.nullDevice
            producer.standardOutput = input
            try cancellation.start(producer)
        } else {
            let writer = input.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            defer { try? writer.close() }
            if let password { try? writer.write(contentsOf: Data((password + "\n").utf8)) }
            try writer.close()
        }

        process.waitUntilExit()
        gzip?.waitUntilExit()
        try cancellation.check()
        guard process.terminationStatus == 0, (gzip?.terminationStatus ?? 0) == 0 else {
            try errors.seek(toOffset: 0)
            let message = String(decoding: try errors.read(upToCount: 32_768) ?? Data(), as: UTF8.self)
            if mayNeedPassword {
                if password == nil, process.terminationStatus == 255, message.contains("Break signaled") {
                    throw ArchiveFailure.passwordRequired
                }
                if password != nil, message.localizedCaseInsensitiveContains("wrong password") {
                    throw ArchiveFailure.incorrectPassword
                }
            }
            throw ArchiveFailure.engineFailed
        }
    }

    private func child(_ arguments: [String], in stage: URL, errors: FileHandle) -> Process {
        let process = Process()
        process.executableURL = engine
        process.arguments = arguments
        process.environment = ["LC_ALL": "en_US.UTF-8"]
        process.currentDirectoryURL = stage
        process.standardError = errors
        return process
    }

    private func publish(_ source: URL, in directory: URL, name: String, quarantine: Data? = nil,
                         cancellation: ArchiveCancellation) throws -> URL {
        let info = try fileStat(source)
        let nameURL = URL(fileURLWithPath: name)
        let ext = isDirectory(info) ? "" : nameURL.pathExtension
        let stem = ext.isEmpty ? name : nameURL.deletingPathExtension().lastPathComponent
        var suffix = 1
        var canRename = (try? directory.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey])
            .volumeSupportsExclusiveRenaming) != false
        if canRename, let quarantine {
            try walk(source, cancellation: cancellation) { url, _ in
                try setQuarantine(quarantine, on: url)
            }
        }
        while true {
            try cancellation.check()
            let candidate = suffix == 1 ? name : "\(stem) \(suffix)" + (ext.isEmpty ? "" : "." + ext)
            let target = directory.appendingPathComponent(candidate)
            if canRename {
                if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
                switch errno {
                case EEXIST, ENOTEMPTY: suffix += 1
                case ENOTSUP: canRename = false
                default: throw systemError(target)
                }
            } else {
                if try copyExclusive(source, to: target, quarantine: quarantine, cancellation: cancellation) {
                    return target
                }
                suffix += 1
            }
        }
    }

    private func copyExclusive(_ source: URL, to target: URL, quarantine: Data?,
                               cancellation: ArchiveCancellation) throws -> Bool {
        var created: [(URL, stat)] = []
        do {
            return try copyNode(source, to: target, quarantine: quarantine, cancellation: cancellation, created: &created)
        } catch {
            for (url, original) in created.reversed() {
                guard let current = try? fileStat(url),
                      current.st_ino == original.st_ino, current.st_dev == original.st_dev else { continue }
                if isDirectory(original) { rmdir(url.path) } else { unlink(url.path) }
            }
            throw error
        }
    }

    private func copyNode(_ source: URL, to target: URL, quarantine: Data?, cancellation: ArchiveCancellation,
                          created: inout [(URL, stat)]) throws -> Bool {
        try cancellation.check()
        let info = try fileStat(source)
        if isDirectory(info) {
            if mkdir(target.path, 0o700) != 0 {
                if errno == EEXIST { return false }
                throw systemError(target)
            }
            created.append((target, try fileStat(target)))
            if let quarantine { try setQuarantine(quarantine, on: target) }
            for entry in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                let child = target.appendingPathComponent(entry.lastPathComponent)
                guard try copyNode(entry, to: child, quarantine: quarantine,
                                   cancellation: cancellation, created: &created) else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: child])
                }
            }
            return true
        }

        let reader = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard reader >= 0 else { throw systemError(source) }
        defer { close(reader) }
        let writer = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if writer < 0 {
            if errno == EEXIST { return false }
            throw systemError(target)
        }
        defer { close(writer) }
        var written = stat()
        guard fstat(writer, &written) == 0 else { throw systemError(target) }
        created.append((target, written))
        // On exFAT the quarantine attribute lives in an AppleDouble sidecar.
        if let quarantine { try setQuarantine(quarantine, on: target) }
        let input = FileHandle(fileDescriptor: reader, closeOnDealloc: false)
        let output = FileHandle(fileDescriptor: writer, closeOnDealloc: false)
        while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty {
            try cancellation.check()
            try output.write(contentsOf: chunk)
        }
        if fcopyfile(reader, writer, nil, copyfile_flags_t(COPYFILE_STAT)) != 0 { throw systemError(target) }
        try cancellation.check()
        return true
    }
}

private func fileStat(_ url: URL) throws -> stat {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw systemError(url) }
    return info
}

private func isDirectory(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFDIR }
private func isRegular(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFREG }

private func walk(_ url: URL, cancellation: ArchiveCancellation, visit: (URL, stat) throws -> Void) throws {
    try cancellation.check()
    let info = try fileStat(url)
    try visit(url, info)
    if isDirectory(info) {
        for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
            try walk(child, cancellation: cancellation, visit: visit)
        }
    }
}

private func makeAccessible(_ url: URL, permissions: mode_t) throws {
    guard chmod(url.path, permissions) == 0 else { throw systemError(url) }
}

private let quarantineAttribute = "com.apple.quarantine"

private func quarantineData(at url: URL) throws -> Data? {
    let length = getxattr(url.path, quarantineAttribute, nil, 0, 0, XATTR_NOFOLLOW)
    if length < 0 {
        if errno == ENOATTR || errno == ENOTSUP { return nil }
        throw systemError(url)
    }
    var data = Data(count: length)
    let read = data.withUnsafeMutableBytes {
        getxattr(url.path, quarantineAttribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    guard read >= 0 else { throw systemError(url) }
    return data.prefix(read)
}

private func setQuarantine(_ data: Data, on url: URL) throws {
    let result = data.withUnsafeBytes {
        setxattr(url.path, quarantineAttribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    guard result == 0 else { throw systemError(url) }
}

private func systemError(_ url: URL) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: url])
}
