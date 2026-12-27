import Darwin
import Dispatch
import Foundation
import MachO
import ZipGoCore
import ZipGoShared

private let usage = """
Usage:
  zipgo extract [--to DIR] [--password-stdin] [--] ARCHIVE...
  zipgo compress [--to DIR] [--format zip|7z] [--name NAME] [--password-stdin] ([--] INPUT... | --files-from FILE)
  zipgo --help

  --to DIR          Existing output directory. Defaults to the common source folder.
                    Required when the inputs are in different folders.
  --format          Output format for compress. Defaults to zip.
  --name NAME       Archive name before the format extension. Defaults to the Finder name.
  --files-from FILE Read a UTF-8 JSON array of input paths instead of positional inputs.
                    All relative paths use the caller's working directory.
  --password-stdin  Read one UTF-8 password line from redirected standard input.
                    For extract, use with a single archive.
  --                Treat the remaining arguments as paths.

Extract formats: ZIP, 7z, RAR, TAR, TAR.GZ, TGZ.
Operations return one JSON object on stdout with schema_version, ok and results.
Each result has inputs and either output (absolute path) or error (code and message).
A command-level failure includes a top-level error.
Exit codes: 0 all succeeded, 1 failure (including partial success or cancellation), 2 invalid arguments.
"""

private struct Command {
    enum Action: String { case extract, compress }

    let action: Action
    let inputs: [URL]
    let destination: URL
    let format: ArchiveFormat
    let name: String?
    let readsPassword: Bool

    init(_ arguments: ArraySlice<String>) throws {
        var arguments = arguments
        guard let verb = arguments.popFirst(), let action = Action(rawValue: verb) else {
            throw CLIError.usage("Specify extract or compress. See zipgo --help.")
        }
        self.action = action
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        var destination: URL?
        var format: ArchiveFormat?
        var name: String?
        var list: URL?
        var readsPassword = false
        var paths: [String] = []
        while let argument = arguments.popFirst() {
            switch argument {
            case "--":
                paths.append(contentsOf: arguments)
                arguments = []
            case "--to" where destination == nil:
                destination = URL(fileURLWithPath: try Self.value(from: &arguments, for: "--to"),
                                  relativeTo: cwd).standardizedFileURL
            case "--format" where action == .compress && format == nil:
                let value = try Self.value(from: &arguments, for: "--format")
                guard let selected = ArchiveFormat(rawValue: value) else {
                    throw CLIError.usage("Choose zip or 7z for --format.")
                }
                format = selected
            case "--name" where action == .compress && name == nil:
                let value = try Self.value(from: &arguments, for: "--name")
                guard ArchiveService.isValidArchiveName(value) else {
                    throw CLIError.usage("Provide a valid archive name for --name.")
                }
                name = value
            case "--files-from" where action == .compress && list == nil:
                let value = try Self.value(from: &arguments, for: "--files-from")
                list = URL(fileURLWithPath: value, relativeTo: cwd).standardizedFileURL
            case "--password-stdin" where !readsPassword:
                readsPassword = true
            case _ where argument.hasPrefix("-"):
                throw CLIError.usage("Unknown or repeated option. See zipgo --help.")
            default:
                paths.append(argument)
            }
        }

        if let list {
            guard paths.isEmpty else {
                throw CLIError.usage("Use either --files-from or positional input paths.")
            }
            paths = try Self.readPaths(from: list)
        }
        guard !paths.isEmpty, paths.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }) else {
            throw CLIError.usage("Provide at least one path. Paths cannot be empty or contain NUL.")
        }
        if readsPassword && action == .extract && paths.count != 1 {
            throw CLIError.usage("Use --password-stdin with one archive per extract command.")
        }
        inputs = paths.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL }
        guard let output = (destination ?? FinderRequest.commonParent(of: inputs))?.resolvingSymlinksInPath() else {
            throw CLIError.usage("Specify --to for inputs in different folders.")
        }
        let outputIsDirectory: Bool
        do {
            outputIsDirectory = try output.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        } catch {
            let failure = CLIError.from(error)
            if failure.code != "path_not_found" { throw failure }
            throw CLIError.usage("The output directory must exist.")
        }
        guard outputIsDirectory else {
            throw CLIError.usage("The output path must be an existing directory.")
        }
        self.destination = output
        self.format = format ?? .zip
        self.name = name
        self.readsPassword = readsPassword
    }

    private static func readPaths(from file: URL) throws -> [String] {
        // Keep stdin exclusively for passwords and avoid waiting for a pipe writer.
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw CLIError.usage("--files-from requires a regular file.")
        }
        guard let data = try handle.readToEnd(), !data.contains(0),
              String(data: data, encoding: .utf8) != nil,
              let paths = try? JSONDecoder().decode([String].self, from: data) else {
            throw CLIError.usage("--files-from requires a UTF-8 JSON array of path strings.")
        }
        return paths
    }

    private static func value(from arguments: inout ArraySlice<String>, for option: String) throws -> String {
        guard let value = arguments.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
            throw CLIError.usage("Provide a value for \(option).")
        }
        return value
    }
}

private struct CLIError: Error, Encodable {
    let code: String
    let message: String

    static func usage(_ message: String) -> Self { Self(code: "invalid_arguments", message: message) }

    static func from(_ error: Error) -> Self {
        if let error = error as? Self { return error }
        let code: String
        if let failure = error as? ArchiveFailure {
            switch failure {
            case .cancelled: code = "cancelled"
            case .passwordRequired: code = "password_required"
            case .incorrectPassword: code = "incorrect_password"
            case .invalidPassword: code = "invalid_password"
            case .invalidName: code = "invalid_name"
            case .unsupportedArchive: code = "unsupported_archive"
            case .emptyArchive: code = "empty_archive"
            case .unsupportedItem: code = "unsupported_item"
            case .duplicateName: code = "duplicate_name"
            case .outputInsideInput: code = "output_inside_input"
            case .inputListTooLarge: code = "input_list_too_large"
            case .engineMissing: code = "engine_missing"
            case .engineFailed: code = "archive_failed"
            }
        } else {
            let systemError = error as NSError
            switch (systemError.domain, systemError.code) {
            case (NSPOSIXErrorDomain, Int(ENOENT)), (NSPOSIXErrorDomain, Int(ENOTDIR)),
                 (NSCocoaErrorDomain, NSFileNoSuchFileError), (NSCocoaErrorDomain, NSFileReadNoSuchFileError):
                code = "path_not_found"
            case (NSPOSIXErrorDomain, Int(EPERM)), (NSPOSIXErrorDomain, Int(EACCES)),
                 (NSPOSIXErrorDomain, Int(EROFS)), (NSCocoaErrorDomain, NSFileReadNoPermissionError),
                 (NSCocoaErrorDomain, NSFileWriteNoPermissionError), (NSCocoaErrorDomain, NSFileWriteVolumeReadOnlyError):
                code = "permission_denied"
            case (NSPOSIXErrorDomain, Int(ENOSPC)), (NSPOSIXErrorDomain, Int(EDQUOT)),
                 (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError):
                code = "disk_full"
            default:
                code = "io_error"
            }
        }
        return Self(code: code, message: ArchiveService.userMessage(for: error))
    }
}

private struct ResultItem: Encodable {
    let inputs: [String]
    var output: String?
    var error: CLIError?
}

private struct Response: Encodable {
    let schemaVersion = 1
    var results: [ResultItem] = []
    var error: CLIError?
    var ok: Bool { error == nil && results.allSatisfy { $0.error == nil } }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case ok, results, error
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(ok, forKey: .ok)
        try container.encode(results, forKey: .results)
        try container.encodeIfPresent(error, forKey: .error)
    }
}

@main
enum ZipGoCLI {
    static func main() throws {
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.count == 1 && arguments.first == "--help" {
            print(usage)
            return
        }

        let cancellation = ArchiveCancellation()
        let sources = [SIGINT, SIGTERM].map { sig in
            // A caught signal returns to its default behavior in the engine after exec.
            signal(sig, { _ in })
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { cancellation.cancel() }
            source.resume()
            return source
        }
        let response = withExtendedLifetime(sources) { run(arguments, cancellation: cancellation) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var data = try encoder.encode(response)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
        exit(response.error?.code == "invalid_arguments" ? 2 : (response.ok ? 0 : 1))
    }

    private static func run(_ arguments: ArraySlice<String>, cancellation: ArchiveCancellation) -> Response {
        var response = Response()
        do {
            let command = try Command(arguments)
            let password = command.readsPassword ? try readPassword(for: command, cancellation: cancellation) : nil
            guard let engine = bundledEngine() else { throw ArchiveFailure.engineMissing }
            let service = ArchiveService(engine: engine)
            let jobs = command.action == .extract ? command.inputs.map { [$0] } : [command.inputs]
            for inputs in jobs {
                if cancellation.isCancelled { break }
                var item = ResultItem(inputs: inputs.map(\.path))
                do {
                    let output: URL
                    switch command.action {
                    case .extract:
                        output = try service.extract(inputs[0], to: command.destination, password: password,
                                                     cancellation: cancellation)
                    case .compress:
                        output = try service.compress(inputs, to: command.destination,
                                                      name: command.name ?? FinderRequest.compressionName(for: inputs),
                                                      format: command.format, password: password, cancellation: cancellation)
                    }
                    item.output = output.path
                } catch {
                    item.error = CLIError.from(error)
                }
                response.results.append(item)
            }
        } catch {
            response.error = CLIError.from(error)
        }
        if cancellation.isCancelled {
            response.error = CLIError.from(ArchiveFailure.cancelled)
        }
        return response
    }

    private static func bundledEngine() -> URL? {
        var length: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &length)
        guard length > 0 else { return nil }
        var path = [CChar](repeating: 0, count: Int(length))
        guard _NSGetExecutablePath(&path, &length) == 0 else { return nil }
        let engine = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("7zz")
        return FileManager.default.isExecutableFile(atPath: engine.path) ? engine : nil
    }

    private static func readPassword(for command: Command, cancellation: ArchiveCancellation) throws -> String {
        guard isatty(STDIN_FILENO) == 0 else {
            throw CLIError.usage("--password-stdin requires redirected input.")
        }
        let limit = 4096
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        var source = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while true {
            if cancellation.isCancelled { throw ArchiveFailure.cancelled }
            let ready = poll(&source, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            if ready < 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let count = buffer.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            if count < 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            if count == 0 { break }
            let chunk = buffer.prefix(count)
            let newline = chunk.firstIndex(of: 10)
            data.append(contentsOf: chunk.prefix(upTo: newline ?? chunk.endIndex))
            guard data.count <= limit + 1 else { throw ArchiveFailure.invalidPassword }
            if newline != nil {
                if data.last == 13 { data.removeLast() }
                break
            }
        }

        guard data.count <= limit, let password = String(data: data, encoding: .utf8),
              ArchiveService.isValidPassword(password, creating: command.action == .compress ? command.format : nil)
        else { throw ArchiveFailure.invalidPassword }
        return password
    }
}
