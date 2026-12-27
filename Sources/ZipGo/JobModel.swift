import AppKit
import FinderSync
import SwiftUI
import ZipGoCore
import ZipGoShared

@MainActor
final class JobModel: NSObject, ObservableObject, NSOpenSavePanelDelegate {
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

    // Store the request, never a password or the state of an open form.
    struct Pending: Identifiable {
        let id = UUID()
        let request: FinderRequest?
        let title: String
        let detail: String

        init(_ request: FinderRequest) {
            self.request = request
            let first = request.urls.first?.lastPathComponent ?? ""
            let suffix = request.urls.count > 1 ? " 等 \(request.urls.count) 项" : ""
            title = "\(request.action.title) · \(first)\(suffix)"
            detail = request.urls.first?.deletingLastPathComponent().path ?? ""
        }

        init(error: String) {
            request = nil
            title = "无法处理访达请求"
            detail = error
        }
    }

    // The main window owns its selection and last result, even during a Finder job.
    @Published private(set) var mode: Mode = .extract
    @Published private(set) var selection: [URL] = []
    @Published private(set) var mixedSelection = false
    @Published private(set) var status: String?
    @Published private(set) var results: [URL] = []
    @Published private(set) var failures: [String] = []
    @Published private(set) var finderEnabled = FIFinderSyncController.isExtensionEnabled

    @Published private(set) var waiting: [Pending] = []
    @Published private var active: Pending?
    @Published private var showingPicker = false
    @Published private var dismissing = false
    @Published private(set) var progress: String?
    @Published private(set) var passwordPath: String?
    @Published var dialog: Dialog? {
        didSet {
            guard oldValue != nil || dialog != nil else { return }
            if dialog == nil { dismissing = true }
            if fromFinder { presentFinderDialog(dialog) }
        }
    }

    private var job: ArchiveCancellation?
    private var showingFinderAlert = false
    private var paused = false
    private var draining = false
    private var passwordReply: CheckedContinuation<String?, Never>?
    private var passwordAnswer: String?
    private var finishBeforeQuit: (() -> Void)?
    private var pendingError: (title: String, detail: String)?
    private let bringToFront: () -> Void
    private let presentFinderDialog: (Dialog?) -> Void
    private let presentError: (String, String) -> Void
    private let endFinderUI: () -> Void
    typealias ShowPicker = @MainActor (NSOpenPanel, @escaping (NSApplication.ModalResponse) -> Void) -> Void
    private let showPicker: ShowPicker
    private let service: ArchiveService

    init(bringToFront: @escaping () -> Void,
         presentFinderDialog: @escaping (Dialog?) -> Void,
         presentError: @escaping (String, String) -> Void,
         endFinderUI: @escaping () -> Void,
         service: ArchiveService = ArchiveService(
            engine: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/7zz")),
         showPicker: @escaping ShowPicker) {
        self.bringToFront = bringToFront
        self.presentFinderDialog = presentFinderDialog
        self.presentError = presentError
        self.endFinderUI = endFinderUI
        self.service = service
        self.showPicker = showPicker
    }

    var fromFinder: Bool { active != nil }
    var activeTitle: String? { active?.title }
    var inputs: [URL] { active?.request?.urls ?? selection }
    var cancelTitle: String { inputs.count > 1 && (active?.request?.action.extracts ?? (mode == .extract)) ? "取消本批" : "取消" }
    private var occupied: Bool {
        job != nil || showingPicker || dialog != nil || dismissing || showingFinderAlert
    }
    var isBusy: Bool { occupied || fromFinder || !waiting.isEmpty }
    var isPresentingFinderUI: Bool { showingFinderAlert || (fromFinder && (showingPicker || dialog != nil)) }

    func refreshFinderStatus() {
        finderEnabled = FIFinderSyncController.isExtensionEnabled
    }

    func changeMode(_ newMode: Mode) {
        guard !isBusy, mode != newMode else { return }
        mode = newMode
        selection = []
        mixedSelection = false
        resetResult()
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        mode == .compress || url.hasDirectoryPath || Self.isArchive(url)
    }

    func chooseInputs() {
        guard !isBusy else { return }
        showingPicker = true
        let panel = NSOpenPanel()
        panel.message = mode == .extract ? "选择要解压的压缩包" : "选择要压缩的文件或文件夹"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = mode == .compress
        panel.canChooseFiles = true
        panel.delegate = self
        showPicker(panel) { response in
            self.showingPicker = false
            if response == .OK { self.applySelection(panel.urls, inferMode: false) }
            self.scheduleNext()
        }
    }

    func select(_ urls: [URL], inferMode: Bool) -> Bool {
        guard !isBusy else { return false }
        return applySelection(urls, inferMode: inferMode)
    }

    @discardableResult
    private func applySelection(_ urls: [URL], inferMode: Bool) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        let archives = urls.filter(Self.isArchive).count
        if mode == .extract && archives < urls.count {
            guard inferMode else { return false }
            mode = .compress
        }
        resetResult()
        selection = urls
        mixedSelection = archives > 0 && archives < urls.count
        return true
    }

    func receive(_ request: FinderRequest) {
        guard !request.urls.isEmpty, request.urls.allSatisfy(\.isFileURL) else {
            receiveError("请重新选择本机文件或文件夹。")
            return
        }
        enqueue(Pending(request))
    }

    func receiveError(_ message: String) {
        enqueue(Pending(error: message))
    }

    private func enqueue(_ item: Pending) {
        guard finishBeforeQuit == nil else { return }
        waiting.append(item)
        scheduleNext()
    }

    func removeWaiting(_ id: UUID) {
        waiting.removeAll { $0.id == id }
    }

    // Defer until AppKit has unwound its panel callback. A sheet gets its own
    // onDismiss barrier, including when a fast job has already finished.
    private func scheduleNext() {
        guard !draining, !paused, !occupied else { return }
        draining = true
        DispatchQueue.main.async {
            self.draining = false
            self.advance()
        }
    }

    private func advance() {
        guard !paused, !occupied else { return }
        if let pendingError {
            self.pendingError = nil
            showingFinderAlert = true
            presentError(pendingError.title, pendingError.detail)
            showingFinderAlert = false
            scheduleNext()
            return
        }
        if fromFinder {
            active = nil
            endFinderUI()
        }
        guard !waiting.isEmpty else { return }
        let next = waiting.removeFirst()
        active = next
        guard let request = next.request else {
            failRequest(next.detail)
            return
        }
        let urls = request.urls
        // Direct operations check each source in the service. Don't ask for settings
        // if the entire extraction or any required compression input disappeared.
        if !request.action.isDirect {
            let missing = urls.filter { !FileManager.default.fileExists(atPath: $0.path) }
            if let first = missing.first, !request.action.extracts || missing.count == urls.count {
                failRequest("找不到「\(first.path)」。请确认项目未被移动、磁盘仍已连接。")
                return
            }
        }
        if request.action.extracts && urls.contains(where: { $0.hasDirectoryPath || ArchiveKind(url: $0) == nil }) {
            failRequest("所选文件的格式不受支持。请选择 ZIP、7z、RAR、TAR、TAR.GZ 或 TGZ 压缩包。")
            return
        }
        switch request.action {
        case .extractHere, .zipHere:
            guard let folder = FinderRequest.commonParent(of: urls) else {
                failRequest(request.action.extracts
                    ? "所选项目位于不同文件夹，请在访达中使用「解压到…」。"
                    : "请为不同文件夹的项目选择输出位置。")
                return
            }
            if request.action.extracts {
                extract(to: folder)
            } else {
                compress(to: folder, name: FinderRequest.compressionName(for: urls), format: .zip, password: nil)
            }
        case .extractTo:
            pickExtractionFolder()
        case .compressAs:
            dialog = .compression
        }
    }

    private func failRequest(_ message: String) {
        pendingError = ("无法处理所选项目", message)
        scheduleNext()
    }

    func openCompression() {
        guard !isBusy, !selection.isEmpty else { return }
        dialog = .compression
    }

    func chooseExtractionFolder() {
        guard !isBusy, !selection.isEmpty else { return }
        pickExtractionFolder()
    }

    private func pickExtractionFolder() {
        let panel = Self.folderPanel(start: inputs[0].deletingLastPathComponent(), prompt: "解压")
        showingPicker = true
        showPicker(panel) { response in
            self.showingPicker = false
            if response == .OK, let folder = panel.url { self.extract(to: folder) }
            self.scheduleNext()
        }
    }

    private static func folderPanel(start: URL, prompt: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.directoryURL = start
        panel.prompt = prompt
        panel.message = "选择输出文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        return panel
    }

    static func chooseFolder(start: URL, prompt: String, completion: @escaping (URL?) -> Void) {
        let panel = folderPanel(start: start, prompt: prompt)
        panel.begin { response in completion(response == .OK ? panel.url : nil) }
    }

    func compress(to folder: URL, name: String, format: ArchiveFormat, password: String?) {
        guard job == nil, !inputs.isEmpty else { return }
        let files = inputs
        let service = self.service
        let token = start("正在压缩 \(files.count) 项 · \(name).\(format.rawValue)")
        dialog = nil
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try service.compress(files, to: folder, name: name, format: format,
                                         password: password, cancellation: token)
                }.value
                finish("已生成「\(result.lastPathComponent)」", results: [result])
            } catch ArchiveFailure.cancelled {
                finish("压缩已取消")
            } catch {
                finish("压缩失败", failures: ["\(folder.path) · \(ArchiveService.userMessage(for: error))"])
            }
        }
    }

    func extract(to folder: URL) {
        guard job == nil, !inputs.isEmpty else { return }
        let archives = inputs
        let service = self.service
        let token = start("正在解压…")
        Task {
            var completed = [URL]()
            var errors = [String]()
            var skipped = 0
            batch: for (index, archive) in archives.enumerated() {
                if token.isCancelled { break }
                progress = "正在解压 \(index + 1)/\(archives.count) · \(archive.lastPathComponent)"
                var password: String?
                while true {
                    let attempt = password
                    do {
                        let result = try await Task.detached(priority: .userInitiated) {
                            try service.extract(archive, to: folder, password: attempt, cancellation: token)
                        }.value
                        completed.append(result)
                        break
                    } catch ArchiveFailure.cancelled {
                        break batch
                    } catch ArchiveFailure.passwordRequired {
                        password = await askPassword(for: archive, retry: false)
                    } catch ArchiveFailure.incorrectPassword {
                        password = await askPassword(for: archive, retry: true)
                    } catch {
                        errors.append("\(archive.path) · \(ArchiveService.userMessage(for: error))")
                        break
                    }
                    if token.isCancelled { break batch }
                    if password == nil {
                        skipped += 1
                        break
                    }
                }
            }
            var summary = token.isCancelled ? "已取消 · 完成 \(completed.count)/\(archives.count)" : "解压结束 · 成功 \(completed.count) 个"
            if skipped > 0 { summary += " · 跳过 \(skipped) 个" }
            if !errors.isEmpty { summary += " · 失败 \(errors.count) 个" }
            finish(summary, results: completed, failures: errors)
        }
    }

    private func askPassword(for archive: URL, retry: Bool) async -> String? {
        guard job?.isCancelled == false else { return nil }
        if !fromFinder { bringToFront() }
        return await withCheckedContinuation { reply in
            passwordReply = reply
            passwordPath = archive.path
            dialog = .password(archive.lastPathComponent, retry: retry)
        }
    }

    func answerPassword(_ value: String?) {
        guard passwordReply != nil, dialog != nil else { return }
        passwordAnswer = value
        dialog = nil
    }

    func dialogDismissed() {
        guard dismissing else { return }
        dismissing = false
        let reply = passwordReply
        let value = passwordAnswer
        passwordReply = nil
        passwordAnswer = nil
        passwordPath = nil
        reply?.resume(returning: value)
        scheduleNext()
    }

    func cancel() {
        guard let job else { return }
        progress = "正在取消…"
        job.cancel()
        if passwordReply != nil { answerPassword(nil) }
    }

    func stopAll() { stopAll(confirm: Self.confirmStop) }

    func stopAll(confirm: (Int) -> Bool) {
        guard !paused else { return }
        let waitingIDs = Set(waiting.map(\.id))
        paused = true
        if confirm(waitingIDs.count) {
            waiting.removeAll { waitingIDs.contains($0.id) }
            if job != nil { cancel() }
            else if dialog != nil { dialog = nil }
        }
        resumeScheduling()
    }

    @MainActor private static func confirmStop(_ count: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = "停止全部任务？"
        alert.informativeText = "将停止当前操作并移除 \(count) 项等待任务。已完成的文件会保留。"
        alert.addButton(withTitle: "继续处理")
        alert.addButton(withTitle: "停止全部").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func pauseForQuit() { paused = true }

    func resumeScheduling() {
        paused = false
        scheduleNext()
    }

    func cancelBeforeQuit(_ completion: @escaping () -> Void) -> Bool {
        paused = true
        waiting = []
        guard job != nil else { return false }
        finishBeforeQuit = completion
        cancel()
        // AppKit may not send another sheet callback after termination begins.
        if passwordReply != nil { dialogDismissed() }
        return true
    }

    func revealResults() {
        guard let first = results.first else { return }
        let urls = FinderRequest.commonParent(of: results) == nil ? [first] : results
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    private func start(_ message: String) -> ArchiveCancellation {
        if !fromFinder { resetResult() }
        let token = ArchiveCancellation()
        job = token
        progress = message
        return token
    }

    private func finish(_ summary: String, results: [URL] = [], failures: [String] = []) {
        job = nil
        progress = nil
        if let quit = finishBeforeQuit {
            finishBeforeQuit = nil
            quit()
            return
        }
        if fromFinder {
            if !failures.isEmpty { pendingError = (summary, failures.joined(separator: "\n")) }
        } else {
            self.status = summary
            self.results = results
            self.failures = failures
            if !failures.isEmpty { bringToFront() }
        }
        scheduleNext()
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
