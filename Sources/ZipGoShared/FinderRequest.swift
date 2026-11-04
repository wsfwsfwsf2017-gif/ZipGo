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
    public let action: FinderAction
    public let urls: [URL]
    public let createdAt: Date

    public init(action: FinderAction, urls: [URL]) {
        self.action = action
        self.urls = urls
        createdAt = .now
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
