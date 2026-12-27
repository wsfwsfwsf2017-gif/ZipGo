import Foundation
import ZipGoShared

@main
enum FinderInboxCheck {
    private struct Legacy: Encodable {
        let action: FinderAction
        let urls: [URL]
        let createdAt: Date
    }

    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FinderRequest.prepareDirectory(root)
        defer { try? fm.removeItem(at: root) }
        let now = Date()
        let nested = root.appendingPathComponent(String(repeating: "资料", count: 40), isDirectory: true)
        let urls = (0..<5000).map { nested.appendingPathComponent("报告 \($0).txt", isDirectory: false) }
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let old = try encoder.encode(Legacy(action: .zipHere, urls: urls, createdAt: now))
        let compact = try FinderRequest(action: .zipHere, urls: urls).deliveryData()
        precondition(old.count > FinderRequest.byteLimit && compact.count < FinderRequest.byteLimit)
        let decoded = try decoder.decode(FinderRequest.self, from: compact)
        precondition(decoded.urls == urls)

        let unusual = ["@列表", "有#号?和%20", "换\n行", "组合👩‍💻"].map {
            nested.appendingPathComponent($0, isDirectory: false)
        } + [nested.appendingPathComponent("文件夹", isDirectory: true)]
        let same = try FinderRequest(action: .zipHere, urls: unusual).deliveryData()
        let mixed = try FinderRequest(action: .compressAs, urls: unusual + [root]).deliveryData()
        let legacy = try encoder.encode(Legacy(action: .extractHere, urls: [urls[0]], createdAt: now))
        let expired = try encoder.encode(Legacy(action: .extractHere, urls: [urls[1]],
                                                createdAt: now.addingTimeInterval(-120)))
        let oversized = try FinderRequest(action: .zipHere, urls: Array(repeating:
            nested.appendingPathComponent(String(repeating: "a", count: 240), isDirectory: false),
            count: 9000)).deliveryData()
        precondition(oversized.count < 100)

        @discardableResult
        func put(_ data: Data, age: TimeInterval, suffix: String = "json", mode: Int = 0o600) throws -> URL {
            let file = root.appendingPathComponent(UUID().uuidString + "." + suffix)
            try data.write(to: file)
            try fm.setAttributes([.posixPermissions: mode, .modificationDate: now.addingTimeInterval(-age)],
                                 ofItemAtPath: file.path)
            return file
        }
        try put(same, age: 1)
        try put(mixed, age: 2)
        try put(legacy, age: 3)
        try put(expired, age: 4)
        try put(oversized, age: 5)
        try put(old, age: 6)
        try put(Data("invalid".utf8), age: 7)
        try put(legacy, age: 120, suffix: "pending")
        let active = try put(legacy, age: 0, suffix: "pending")
        let nonPrivate = try put(legacy, age: 0, mode: 0o644)
        let unrelated = root.appendingPathComponent("notes.json")
        try legacy.write(to: unrelated)
        let link = root.appendingPathComponent(UUID().uuidString + ".json")
        try fm.createSymbolicLink(at: link, withDestinationURL: unrelated)

        var received = [FinderRequest]()
        var errors = [String]()
        let inbox = FinderInbox(directory: root, onError: { errors.append($0) }) { received.append($0) }
        precondition(inbox != nil)
        precondition(received.map(\.action) == [.extractHere, .compressAs, .zipHere])
        precondition(received[0].urls == [urls[0]] && received[1].urls == unusual + [root])
        precondition(received[2].urls == unusual)
        precondition(errors == [FinderRequest.DeliveryError.invalidRequest.localizedDescription,
                                FinderRequest.DeliveryError.tooLarge.localizedDescription,
                                FinderRequest.DeliveryError.tooLarge.localizedDescription])
        let kept = try fm.contentsOfDirectory(atPath: root.path)
        precondition(Set(kept) == Set([nonPrivate, active, unrelated, link].map(\.lastPathComponent)))
        try fm.moveItem(at: active, to: active.deletingPathExtension().appendingPathExtension("json"))
        for _ in 0..<100 where received.count < 4 { try await Task.sleep(for: .milliseconds(20)) }
        withExtendedLifetime(inbox) {
            precondition(received.count == 4 && received.last?.urls == [urls[0]] && errors.count == 3)
        }
        print("ZipGo Finder inbox checks passed")
    }
}
