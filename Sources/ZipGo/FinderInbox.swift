import AppKit
import Darwin
import ZipGoShared

@MainActor
final class FinderInbox {
    private let directory: URL
    private let onRequest: (FinderRequest) -> Void
    private let watcher: DispatchSourceFileSystemObject

    init?(onRequest: @escaping (FinderRequest) -> Void) {
        guard let directory = FinderRequest.directory else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_EVTONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        self.directory = directory
        self.onRequest = onRequest
        watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        watcher.setCancelHandler { close(fd) }
        watcher.setEventHandler { [weak self] in self?.drain() }
        watcher.resume()
        drain()
    }

    deinit { watcher.cancel() }

    private func drain() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory,
                    includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let dated = urls.compactMap { url -> (URL, Date)? in
            guard url.pathExtension == "json", UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
            else { return nil }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            return (url, date ?? .distantPast)
        }
        for (url, _) in dated.sorted(by: { $0.1 < $1.1 }) {
            if let request = take(url) { onRequest(request) }
        }
    }

    private func take(_ url: URL) -> FinderRequest? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_size <= 2_000_000 else { return nil }
        guard unlink(url.path) == 0,
              let data = try? file.read(upToCount: 2_000_000),
              let request = try? JSONDecoder().decode(FinderRequest.self, from: data),
              abs(request.createdAt.timeIntervalSinceNow) <= 60,
              !request.urls.isEmpty, request.urls.allSatisfy({ $0.isFileURL && $0.path.hasPrefix("/") })
        else { return nil }
        return request
    }
}
