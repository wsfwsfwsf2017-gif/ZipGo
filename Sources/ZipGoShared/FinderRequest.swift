import Foundation

public enum ArchiveFormat: String, CaseIterable, Identifiable, Sendable {
    case zip, sevenZip = "7z"

    public var id: String { rawValue }
    public var title: String { self == .zip ? "ZIP" : "7z" }
}

public enum ArchiveKind: String, Sendable {
    case zip, sevenZip, rar, tar, gzipTar

    public init?(url: URL) {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".tar.gz") {
            self = .gzipTar
            return
        }
        switch url.pathExtension.lowercased() {
        case "zip": self = .zip
        case "7z": self = .sevenZip
        case "rar": self = .rar
        case "tar": self = .tar
        case "tgz": self = .gzipTar
        default: return nil
        }
    }

    public var acceptsPassword: Bool { self == .zip || self == .sevenZip || self == .rar }

    public static func stem(of url: URL) -> String {
        let name = url.lastPathComponent
        let stem = name.lowercased().hasSuffix(".tar.gz")
            ? String(name.dropLast(7))
            : url.deletingPathExtension().lastPathComponent
        return stem.isEmpty || stem == "." || stem == ".." ? "解压结果" : stem
    }
}

public enum FinderAction: String, Codable, CaseIterable, Sendable {
    case extractHere, extractTo, zipHere, compressAs

    public var title: String {
        switch self {
        case .extractHere: "解压到此处"
        case .extractTo: "解压到…"
        case .zipHere: "在此压缩为 ZIP"
        case .compressAs: "压缩为…"
        }
    }

    public var extracts: Bool { self == .extractHere || self == .extractTo }
    public var isDirect: Bool { self == .extractHere || self == .zipHere }

    public static func available(for urls: [URL], allArchives: Bool) -> [Self] {
        guard !urls.isEmpty else { return [] }
        let sameFolder = FinderRequest.commonParent(of: urls) != nil
        return allCases.filter { (!$0.extracts || allArchives) && (!$0.isDirect || sameFolder) }
    }
}

public struct FinderRequest: Codable, Sendable {
    public static let byteLimit = 2_000_000
    public static let maxAge: TimeInterval = 60

    public enum DeliveryError: LocalizedError {
        case tooLarge, invalidRequest, unavailable

        public var errorDescription: String? {
            switch self {
            case .tooLarge: "所选项目的路径清单过大。请减少选中项目，分批操作。"
            case .invalidRequest: "无法读取访达请求。请在访达中重新选择项目。"
            case .unavailable: "无法访问 ZipGo 的访达请求目录。请检查目录权限或使用主窗口。"
            }
        }
    }

    public let action: FinderAction
    public let urls: [URL]
    public let createdAt: Date

    public init(action: FinderAction, urls: [URL]) {
        self.action = action
        self.urls = urls
        createdAt = .now
    }

    private enum CodingKeys: String, CodingKey {
        case action, createdAt, parent, names, paths, urls, tooLarge
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(action, forKey: .action)
        try values.encode(createdAt, forKey: .createdAt)
        if let parent = Self.commonParent(of: urls), !urls.contains(where: { $0.path == "/" }) {
            try values.encode(parent.path, forKey: .parent)
            try values.encode(urls.map { $0.lastPathComponent + ($0.hasDirectoryPath ? "/" : "") }, forKey: .names)
        } else {
            try values.encode(urls.map { $0.path + ($0.hasDirectoryPath && $0.path != "/" ? "/" : "") },
                              forKey: .paths)
        }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.contains(.tooLarge) { throw DeliveryError.tooLarge }
        action = try values.decode(FinderAction.self, forKey: .action)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        if values.contains(.parent) {
            let path = try values.decode(String.self, forKey: .parent)
            guard Self.isAbsolute(path) else { throw DeliveryError.invalidRequest }
            let parent = URL(fileURLWithPath: path, isDirectory: true)
            urls = try values.decode([String].self, forKey: .names).map { item in
                let isFolder = item.hasSuffix("/")
                let name = isFolder ? String(item.dropLast()) : item
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0)
                else { throw DeliveryError.invalidRequest }
                return parent.appendingPathComponent(name, isDirectory: isFolder)
            }
        } else if values.contains(.paths) {
            urls = try values.decode([String].self, forKey: .paths).map { path in
                guard Self.isAbsolute(path) else { throw DeliveryError.invalidRequest }
                return URL(fileURLWithPath: path, isDirectory: path.hasSuffix("/"))
            }
        } else {
            // Requests already sent by an older running Finder extension.
            urls = try values.decode([URL].self, forKey: .urls)
            guard urls.allSatisfy({ $0.isFileURL && Self.isAbsolute($0.path) }) else {
                throw DeliveryError.invalidRequest
            }
        }
        guard !urls.isEmpty else { throw DeliveryError.invalidRequest }
    }

    private static func isAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0)
    }

    public func deliveryData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(self)
        // Report oversized selections through the app, including on a cold launch.
        return data.count <= Self.byteLimit ? data : Data(#"{"tooLarge":true}"#.utf8)
    }

    public static func prepareDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw DeliveryError.unavailable }
    }

    public static var directory: URL? {
        guard let record = getpwuid(getuid()), let home = record.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Application Support/ZipGo/FinderRequests", isDirectory: true)
    }

    public static func commonParent(of urls: [URL]) -> URL? {
        guard let first = urls.first else { return nil }
        let parent = first.deletingLastPathComponent().standardizedFileURL
        return urls.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL.path == parent.path }
            ? parent : nil
    }

    public static func compressionName(for urls: [URL]) -> String {
        if urls.count == 1, let first = urls.first {
            let name = first.lastPathComponent
            let isFolder = first.hasDirectoryPath ||
                (try? first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            return isFolder || name.hasPrefix(".") ? name : first.deletingPathExtension().lastPathComponent
        }
        guard let name = commonParent(of: urls)?.lastPathComponent, !name.isEmpty, name != "/" else {
            return "归档"
        }
        return name
    }
}
