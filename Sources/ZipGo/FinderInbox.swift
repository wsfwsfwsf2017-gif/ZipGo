import Darwin
import Foundation
import ZipGoShared

@MainActor
final class FinderInbox {
    private let directory: URL
    private let onRequest: (FinderRequest) -> Void
    private let onError: (String) -> Void
    private let watcher: DispatchSourceFileSystemObject

    init?(directory: URL? = FinderRequest.directory, onError: @escaping (String) -> Void,
          onRequest: @escaping (FinderRequest) -> Void) {
        guard let directory, (try? FinderRequest.prepareDirectory(directory)) != nil else {
            onError(FinderRequest.DeliveryError.unavailable.localizedDescription)
            return nil
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            onError(FinderRequest.DeliveryError.unavailable.localizedDescription)
            return nil
        }
        self.directory = directory
        self.onRequest = onRequest
        self.onError = onError
        watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        watcher.setCancelHandler { close(fd) }
        watcher.setEventHandler { [weak self] in self?.drain() }
        watcher.resume()
        drain()
    }

    deinit { watcher.cancel() }

    private func drain() {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory,
                    includingPropertiesForKeys: [.contentModificationDateKey]) else {
            onError(FinderRequest.DeliveryError.unavailable.localizedDescription)
            return
        }
        let dated = urls.compactMap { url -> (URL, Date)? in
            guard ["json", "pending"].contains(url.pathExtension),
                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
            else { return nil }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            guard let date else { return nil }
            if url.pathExtension == "pending", date.timeIntervalSinceNow > -FinderRequest.maxAge { return nil }
            return (url, date)
        }
        for (url, _) in dated.sorted(by: { ($0.1, $0.0.lastPathComponent) < ($1.1, $1.0.lastPathComponent) }) {
            do {
                if let request = try take(url) { onRequest(request) }
            } catch {
                onError(error.localizedDescription)
            }
        }
    }

    private func take(_ url: URL) throws -> FinderRequest? {
        let directoryFD = watcher.handle
        let name = url.lastPathComponent
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1 else { return nil }
        // Claim even oversized or malformed private requests so they cannot accumulate.
        guard unlinkat(directoryFD, name, 0) == 0, url.pathExtension == "json" else { return nil }
        guard info.st_size <= FinderRequest.byteLimit else { throw FinderRequest.DeliveryError.tooLarge }
        guard let data = try file.read(upToCount: FinderRequest.byteLimit + 1),
              data.count == info.st_size else { throw FinderRequest.DeliveryError.invalidRequest }
        let request: FinderRequest
        do {
            request = try JSONDecoder().decode(FinderRequest.self, from: data)
        } catch let error as FinderRequest.DeliveryError {
            throw error
        } catch {
            throw FinderRequest.DeliveryError.invalidRequest
        }
        guard abs(request.createdAt.timeIntervalSinceNow) <= FinderRequest.maxAge else { return nil }
        return request
    }
}
