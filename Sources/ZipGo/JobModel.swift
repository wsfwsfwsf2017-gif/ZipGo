import AppKit
import FinderSync
import SwiftUI
import ZipGoCore
import ZipGoShared

@MainActor
final class JobModel: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case extract = "解压", compress = "压缩"
        var id: String { rawValue }
    }

    enum Dialog: Identifiable {
        case compression, password(String, retry: Bool)
        var id: String {
            switch self {
            case .compression: "compression"
            case .password: "password"
            }
        }
    }

    @Published var mode: Mode = .extract
    @Published private(set) var selection: [URL] = []
    @Published private(set) var fromFinder = false
    @Published var dialog: Dialog? {
        didSet {
            if fromFinder { presentFinderDialog(dialog) }
        }
    }
    @Published private(set) var progress: String?
    @Published private(set) var status: String?
    @Published private(set) var results: [URL] = []
    @Published private(set) var failures: [String] = []
    @Published private(set) var finderEnabled = FIFinderSyncController.isExtensionEnabled

    private var job: ArchiveCancellation?
    private var showingPicker = false
    private var showingFinderAlert = false
    private var passwordReply: CheckedContinuation<String?, Never>?
    private var passwordAnswer: String?
    private var finishBeforeQuit: (() -> Void)?
    private let bringToFront: () -> Void
    private let activateFinderUI: () -> Void
    private let presentFinderDialog: (Dialog?) -> Void
    private let service = ArchiveService(
        engine: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/7zz")
    )

    init(bringToFront: @escaping () -> Void, activateFinderUI: @escaping () -> Void,
         presentFinderDialog: @escaping (Dialog?) -> Void) {
        self.bringToFront = bringToFront
        self.activateFinderUI = activateFinderUI
        self.presentFinderDialog = presentFinderDialog
    }

    var isBusy: Bool { job != nil || showingPicker || dialog != nil || showingFinderAlert }
    var isPresentingFinderUI: Bool { showingFinderAlert || (fromFinder && (showingPicker || dialog != nil)) }

    func refreshFinderStatus() {
        finderEnabled = FIFinderSyncController.isExtensionEnabled
    }

    func changeMode(_ newMode: Mode) {
        guard mode != newMode else { return }
        mode = newMode
        selection = []
        resetResult()
    }

    func chooseInputs() {
        guard !isBusy else { return }
        fromFinder = false
        showingPicker = true
        let panel = NSOpenPanel()
        panel.message = mode == .extract ? "选择要解压的压缩包" : "选择要压缩的文件或文件夹"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = mode == .compress
        panel.canChooseFiles = true
        panel.begin { response in
            self.showingPicker = false
            if response == .OK { self.select(panel.urls, inferMode: false) }
        }
    }

    @discardableResult
    func select(_ urls: [URL], inferMode: Bool) -> Bool {
        guard !isBusy, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        let archives = urls.allSatisfy(Self.isArchive)
        resetResult()
        if inferMode && mode == .extract && !archives { mode = .compress }
        if mode == .extract && !archives {
            selection = []
            status = "所选文件的格式不受支持。请选择 ZIP、7z、RAR、TAR、TAR.GZ 或 TGZ 压缩包。"
            return false
        }
        selection = urls
        return true
    }

    func receive(_ request: FinderRequest) {
        guard !isBusy else {
            if dialog == nil && !showingPicker && !showingFinderAlert {
                showFinderError("ZipGo 正在处理另一个操作", details: "当前操作结束后，可以从访达重新运行。")
            }
            return
        }
        fromFinder = true
        changeMode(request.action.extracts ? .extract : .compress)
        guard select(request.urls, inferMode: false) else {
            showFinderError("无法处理所选项目", details: status ?? "请重新选择项目。")
            return
        }
        switch request.action {
        case .extractHere, .zipHere:
            guard let folder = FinderRequest.commonParent(of: selection) else {
                status = request.action == .extractHere
                    ? "所选项目位于不同文件夹，请在访达中使用「解压到…」。"
                    : "请为不同文件夹的项目选择输出位置。"
                showFinderError("无法处理所选项目", details: status ?? "")
                return
            }
            if request.action == .extractHere {
                extract(to: folder)
            } else {
                compress(to: folder, name: FinderRequest.compressionName(for: selection), format: .zip, password: nil)
            }
        case .extractTo:
            chooseExtractionFolder(fromFinder: true)
        case .compressAs:
            dialog = .compression
        }
    }

    func openCompression() {
        fromFinder = false
        dialog = .compression
    }

    func chooseExtractionFolder(fromFinder: Bool = false) {
        guard !selection.isEmpty, !isBusy else { return }
        self.fromFinder = fromFinder
        showingPicker = true
        if fromFinder { activateFinderUI() }
        Self.chooseFolder(start: selection[0].deletingLastPathComponent(), prompt: "解压") { folder in
            self.showingPicker = false
            if let folder { self.extract(to: folder) }
        }
    }

    static func chooseFolder(start: URL, prompt: String, completion: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.directoryURL = start
        panel.prompt = prompt
        panel.message = "选择输出文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.begin { response in completion(response == .OK ? panel.url : nil) }
    }

    func compress(to folder: URL, name: String, format: ArchiveFormat, password: String?) {
        guard job == nil, !selection.isEmpty else { return }
        dialog = nil
        let inputs = selection
        let service = self.service
        let token = start("正在压缩 \(inputs.count) 项…")
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try service.compress(inputs, to: folder, name: name, format: format,
                                         password: password, cancellation: token)
                }.value
                results = [result]
                finish("已生成「\(result.lastPathComponent)」")
            } catch ArchiveFailure.cancelled {
                finish("压缩已取消")
            } catch {
                fail(error, for: folder.lastPathComponent)
                finish("压缩失败")
            }
        }
    }

    private func extract(to folder: URL) {
        let archives = selection
        let service = self.service
        let token = start("正在解压…")
        Task {
            var skipped = 0
            var cancelled = false
            batch: for (index, archive) in archives.enumerated() {
                if token.isCancelled {
                    cancelled = true
                    break
                }
                progress = "正在解压 \(index + 1)/\(archives.count) · \(archive.lastPathComponent)"
                var password: String?
                while true {
                    let attempt = password
                    do {
                        let result = try await Task.detached(priority: .userInitiated) {
                            try service.extract(archive, to: folder, password: attempt, cancellation: token)
                        }.value
                        results.append(result)
                        break
                    } catch ArchiveFailure.cancelled {
                        cancelled = true
                        break batch
                    } catch ArchiveFailure.passwordRequired {
                        password = await askPassword(for: archive, retry: false)
                    } catch ArchiveFailure.incorrectPassword {
                        password = await askPassword(for: archive, retry: true)
                    } catch {
                        fail(error, for: archive.lastPathComponent)
                        break
                    }
                    if password == nil {
                        skipped += 1
                        if token.isCancelled {
                            cancelled = true
                            break batch
                        }
                        break
                    }
                }
            }
            var summary = cancelled ? "已取消后续解压" : "解压结束"
            summary += " · 成功 \(results.count) 个"
            if skipped > 0 { summary += " · 跳过 \(skipped) 个" }
            if !failures.isEmpty { summary += " · 失败 \(failures.count) 个" }
            finish(summary)
        }
    }

    private func askPassword(for archive: URL, retry: Bool) async -> String? {
        if job?.isCancelled == true { return nil }
        if !fromFinder { bringToFront() }
        return await withCheckedContinuation { reply in
            passwordReply = reply
            dialog = .password(archive.lastPathComponent, retry: retry)
        }
    }

    func answerPassword(_ value: String?) {
        passwordAnswer = value
        dialog = nil
    }

    func dialogDismissed() {
        let reply = passwordReply
        let value = passwordAnswer
        passwordReply = nil
        passwordAnswer = nil
        reply?.resume(returning: value)
    }

    func cancel() {
        guard let job else { return }
        progress = "正在取消…"
        job.cancel()
        if passwordReply != nil {
            answerPassword(nil)
            dialogDismissed()
        }
    }

    func cancelBeforeQuit(_ completion: @escaping () -> Void) -> Bool {
        guard job != nil else { return false }
        finishBeforeQuit = completion
        cancel()
        return true
    }

    func revealResults() {
        guard let first = results.first else { return }
        let urls = FinderRequest.commonParent(of: results) == nil ? [first] : results
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    private func start(_ message: String) -> ArchiveCancellation {
        resetResult()
        let token = ArchiveCancellation()
        job = token
        progress = message
        return token
    }

    private func finish(_ summary: String) {
        job = nil
        progress = nil
        status = summary
        if let quit = finishBeforeQuit {
            finishBeforeQuit = nil
            quit()
        } else if !failures.isEmpty {
            if fromFinder {
                showFinderError(summary, details: failures.joined(separator: "\n"))
            } else {
                bringToFront()
            }
        }
    }

    private func showFinderError(_ title: String, details: String) {
        showingFinderAlert = true
        defer { showingFinderAlert = false }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        activateFinderUI()
        alert.runModal()
    }

    private func fail(_ error: Error, for name: String) {
        failures.append("\(name) · \(error.localizedDescription)")
    }

    private func resetResult() {
        status = nil
        results = []
        failures = []
    }

    private static func isArchive(_ url: URL) -> Bool {
        guard ArchiveKind(url: url) != nil else { return false }
        return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
}
