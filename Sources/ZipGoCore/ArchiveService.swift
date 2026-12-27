import Darwin
import Foundation
import ZipGoShared

public enum ArchiveFailure: LocalizedError {
    case cancelled, passwordRequired, incorrectPassword, invalidPassword, invalidName
    case unsupportedArchive, emptyArchive, unsupportedItem(String), duplicateName(String)
    case outputInsideInput, inputListTooLarge, engineMissing, engineFailed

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
        case .inputListTooLarge: "含换行符的路径太多，无法安全压缩。请分批选择，或选择它们所在的文件夹。"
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

    public static func userMessage(for error: Error) -> String {
        if let failure = error as? ArchiveFailure { return failure.localizedDescription }
        // Avoid exposing the engine's private work directory in AppKit or CLI errors.
        var cause = error as NSError
        if let io = cause.userInfo[NSUnderlyingErrorKey] as? NSError, io.domain == NSPOSIXErrorDomain {
            cause = io
        }
        switch (cause.domain, cause.code) {
        case (NSPOSIXErrorDomain, Int(EROFS)), (NSCocoaErrorDomain, NSFileWriteVolumeReadOnlyError):
            return "目标位置只读，请选择其他可写的文件夹。"
        case (NSPOSIXErrorDomain, Int(ENOSPC)), (NSPOSIXErrorDomain, Int(EDQUOT)),
             (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError):
            return "可用空间不足，请腾出空间或选择其他磁盘。"
        case (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)),
             (NSCocoaErrorDomain, NSFileReadNoPermissionError), (NSCocoaErrorDomain, NSFileWriteNoPermissionError):
            return "没有访问权限，请检查源文件的读取权限和目标文件夹的写入权限。"
        case (NSPOSIXErrorDomain, Int(ENOENT)), (NSPOSIXErrorDomain, Int(ENOTDIR)),
             (NSCocoaErrorDomain, NSFileNoSuchFileError), (NSCocoaErrorDomain, NSFileReadNoSuchFileError):
            return "找不到文件或文件夹，请确认项目未被移动、磁盘仍已连接。"
        case (NSPOSIXErrorDomain, Int(ENAMETOOLONG)), (NSCocoaErrorDomain, NSFileWriteInvalidFileNameError):
            return "文件名或路径过长，请缩短名称或选择层级更浅的文件夹。"
        default:
            return "无法读写文件，请检查磁盘连接、文件权限和可用空间。"
        }
    }

    public static func isValidPassword(_ password: String, creating format: ArchiveFormat? = nil) -> Bool {
        guard !password.isEmpty, !password.utf8.contains(where: { [0, 10, 13].contains($0) }) else { return false }
        if format == .zip {
            return password.utf8.count <= 99 && password.utf8.allSatisfy { (32...126).contains($0) }
        }
        return true
    }

    public static func isValidArchiveName(_ name: String) -> Bool {
        // CharacterSet.controlCharacters includes the joiner in emoji such as 👩‍💻.
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") &&
            !name.contains(":") && !name.unicodeScalars.contains {
                $0.value != 0x200D && CharacterSet.controlCharacters.contains($0)
            }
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
            try addFiles(inputs, to: archive, options: options, in: stage, password: password,
                         cancellation: cancellation)
            return try publish(archive, in: output, name: name + "." + format.rawValue,
                               cancellation: cancellation)
        }
    }

    private func addFiles(_ inputs: [URL], to archive: URL, options: [String], in stage: URL,
                          password: String?, cancellation: ArchiveCancellation) throws {
        // Foundation raises an Objective-C exception above 4096 arguments. Leave room
        // for switches, argv pointers, executable path, environment and system overhead.
        let argMax = sysconf(_SC_ARG_MAX)
        let byteLimit = argMax > 0 ? min(argMax / 2, 512 * 1024) : 64 * 1024
        func fits(_ paths: [String]) -> Bool {
            paths.count <= 4_000 && paths.reduce(0) { $0 + $1.utf8.count + 1 } <= byteLimit
        }
        let paths = inputs.map(\.path)
        if fits(paths) {
            try run(options + ["--", archive.path] + paths, in: stage, password: password,
                    mayNeedPassword: false, cancellation: cancellation)
            return
        }

        // 7-Zip trims whitespace then removes one pair of quotes per line.
        // CR/LF cannot be escaped in a list file, so pass those paths literally.
        var list = Data()
        var literals: [String] = []
        for path in paths {
            try cancellation.check()
            if path.utf8.contains(10) || path.utf8.contains(13) {
                literals.append(path)
            } else {
                list.append(contentsOf: "\"\(path)\"\n".utf8)
            }
        }
        guard !list.isEmpty, fits(literals) else { throw ArchiveFailure.inputListTooLarge }
        // The destination may be a removable volume without private file permissions.
        let manifest = fm.temporaryDirectory.appendingPathComponent("ZipGo-\(UUID().uuidString).list")
        let fd = open(manifest.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError(manifest) }
        defer { unlink(manifest.path) }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try writer.write(contentsOf: list)
        try writer.close()
        // A bare @list after -- would be treated as a literal file name.
        let arguments = options + ["-scsUTF-8", "-i@\(manifest.path)", "--", archive.path] + literals
        try run(arguments, in: stage, password: password, mayNeedPassword: false, cancellation: cancellation)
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
                // Keep owner read-only state, never restore privileged or shared write bits.
                let usable: mode_t = isDirectory(info) ? 0o500 : 0o400
                try makeAccessible(url, permissions: (info.st_mode & 0o755) | usable)
            }
            try removeRootMetadata(from: payload, cancellation: cancellation)
            let entries = try directoryEntries(payload, cancellation: cancellation)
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

    private func removeRootMetadata(from folder: URL, cancellation: ArchiveCancellation) throws {
        // A lookup by a synthesized name also matches user files such as .ds_store on APFS.
        for item in try directoryEntries(folder, cancellation: cancellation) {
            try cancellation.check()
            switch item.lastPathComponent {
            case ".DS_Store":
                if isRegular(try fileStat(item)) { try fm.removeItem(at: item) }
            case "__MACOSX":
                if isDirectory(try fileStat(item)), try onlyAppleDouble(in: item, cancellation: cancellation) {
                    try walk(item, cancellation: cancellation) { url, info in
                        if isDirectory(info) { try makeAccessible(url, permissions: 0o700) }
                    }
                    try fm.removeItem(at: item)
                }
            default: break
            }
        }
    }

    private func onlyAppleDouble(in folder: URL, cancellation: ArchiveCancellation) throws -> Bool {
        let entries = try directoryEntries(folder, cancellation: cancellation)
        guard !entries.isEmpty else { return false }
        for entry in entries {
            try cancellation.check()
            let info = try fileStat(entry)
            if isDirectory(info) {
                if try !onlyAppleDouble(in: entry, cancellation: cancellation) { return false }
            } else {
                guard isRegular(info), entry.lastPathComponent.hasPrefix("._"),
                      try isAppleDouble(entry, size: info.st_size) else { return false }
            }
        }
        return true
    }

    private func isAppleDouble(_ url: URL, size: off_t) throws -> Bool {
        // Recognize the macOS AppleDouble v2 records (Finder info and resource fork).
        // Keep unknown layouts, truncated headers, and unrelated files that share the magic.
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 50) ?? Data()
        guard data.count >= 26, data.starts(with: [0, 5, 0x16, 7, 0, 2, 0, 0]) else { return false }
        let count = Int(data[24]) * 256 + Int(data[25])
        let tableEnd = 26 + count * 12
        guard (1...2).contains(count), data.count >= tableEnd else { return false }
        func number(_ offset: Int) -> Int {
            data[offset..<(offset + 4)].reduce(0) { $0 * 256 + Int($1) }
        }
        var seen = Set<Int>()
        var end = tableEnd
        for i in 0..<count {
            let base = 26 + i * 12
            let id = number(base), offset = number(base + 4), length = number(base + 8)
            guard (id == 2 || (id == 9 && length >= 32)), seen.insert(id).inserted,
                  offset == end, offset + length <= size else { return false }
            end = offset + length
        }
        return end > tableEnd && end == size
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
            // The system error follows any per-file diagnostics. Read the tail so a
            // long batch cannot hide the actual reason, without loading the whole log.
            let length = try errors.seekToEnd()
            try errors.seek(toOffset: length > 32_768 ? length - 32_768 : 0)
            let message = String(decoding: try errors.read(upToCount: 32_768) ?? Data(), as: UTF8.self)
            let lines = message.split(whereSeparator: \.isNewline)
            if lines.count >= 2, lines[lines.count - 2] == "System ERROR:",
               let last = lines.last {
                for code in [ENOSPC, EDQUOT, EROFS] where last.hasPrefix("errno=\(code) : ") {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
            }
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
        let ext = isDirectory(info) ? "" : (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let nameMax = pathconf(directory.path, _PC_NAME_MAX)
        let limit = nameMax > 0 ? nameMax : 255
        var byteLimit = false
        var suffix = 1
        var canRename = (try? directory.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey])
            .volumeSupportsExclusiveRenaming) != false
        if canRename, let quarantine {
            try walk(source, cancellation: cancellation) { url, info in
                // macOS requires owner write permission to set a quarantine attribute.
                let mode = info.st_mode & 0o777
                let readOnly = mode & 0o200 == 0
                if readOnly { try makeAccessible(url, permissions: mode | 0o200) }
                try setQuarantine(quarantine, on: url)
                if readOnly { try makeAccessible(url, permissions: mode) }
            }
        }
        while true {
            try cancellation.check()
            let tail = (suffix == 1 ? "" : " \(suffix)") + (ext.isEmpty ? "" : "." + ext)
            let candidate = try resultName(stem: stem, tail: tail, limit: limit, bytes: byteLimit)
            let target = directory.appendingPathComponent(candidate)
            do {
                if canRename {
                    if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
                    switch errno {
                    case EEXIST, ENOTEMPTY: break
                    case ENOTSUP: canRename = false; continue
                    default: throw systemError(target)
                    }
                } else if try copyExclusive(source, to: target, quarantine: quarantine, cancellation: cancellation) {
                    return target
                }
                suffix += 1
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain &&
                    error.code == Int(ENAMETOOLONG) && !byteLimit && candidate.utf8.count > limit {
                // Some non-Apple volumes count UTF-8 bytes rather than UTF-16 units.
                byteLimit = true
            }
        }
    }

    private func resultName(stem: String, tail: String, limit: Int, bytes: Bool) throws -> String {
        func length(_ text: String) -> Int { bytes ? text.utf8.count : text.utf16.count }
        var available = limit - length(tail)
        if length(stem) <= available { return stem + tail }
        // Truncate only the base name, never split a composed character or its modifiers.
        var prefix = ""
        for character in stem {
            available -= length(String(character))
            if available < 0 { break }
            prefix.append(character)
        }
        guard !prefix.isEmpty else { throw ArchiveFailure.invalidName }
        return prefix + tail
    }

    private func copyExclusive(_ source: URL, to target: URL, quarantine: Data?,
                               cancellation: ArchiveCancellation) throws -> Bool {
        var created: [(URL, stat)] = []
        do {
            return try copyNode(source, to: target, quarantine: quarantine, cancellation: cancellation, created: &created)
        } catch {
            for (url, original) in created where isDirectory(original) {
                guard let current = try? fileStat(url), current.st_ino == original.st_ino,
                      current.st_dev == original.st_dev else { continue }
                try? makeAccessible(url, permissions: 0o700)
            }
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
            for entry in try directoryEntries(source, cancellation: cancellation) {
                let child = target.appendingPathComponent(entry.lastPathComponent)
                guard try copyNode(entry, to: child, quarantine: quarantine,
                                   cancellation: cancellation, created: &created) else {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: child])
                }
            }
            if info.st_mode & 0o200 == 0 { try makeAccessible(target, permissions: 0o500) }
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

// Foundation may omit ._ files (including ordinary data). Validate, count and copy
// the same on-disk entries the engine sees, even inside a mixed __MACOSX folder.
private func directoryEntries(_ folder: URL, cancellation: ArchiveCancellation) throws -> [URL] {
    guard let directory = opendir(folder.path) else { throw systemError(folder) }
    defer { closedir(directory) }
    var result: [URL] = []
    while true {
        if result.count.isMultiple(of: 128) { try cancellation.check() }
        errno = 0
        guard let entry = readdir(directory) else {
            if errno != 0 { throw systemError(folder) }
            return result
        }
        let length = Int(entry.pointee.d_namlen)
        let name = withUnsafeBytes(of: &entry.pointee.d_name) {
            String(bytes: $0.prefix(length), encoding: .utf8)
        }
        guard let name else { throw ArchiveFailure.engineFailed }
        if name != "." && name != ".." { result.append(folder.appendingPathComponent(name, isDirectory: false)) }
    }
}

private func walk(_ url: URL, cancellation: ArchiveCancellation, visit: (URL, stat) throws -> Void) throws {
    try cancellation.check()
    let info = try fileStat(url)
    try visit(url, info)
    if isDirectory(info) {
        for child in try directoryEntries(url, cancellation: cancellation) {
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
