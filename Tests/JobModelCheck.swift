import AppKit
import ZipGoCore
import ZipGoShared

@main
@MainActor
enum JobModelCheck {
    static func wait(_ label: String, until ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !ready() {
            precondition(Date() < deadline, "等待超时：\(label)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let out = root.appendingPathComponent("输出", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let service = ArchiveService(engine: URL(fileURLWithPath: CommandLine.arguments[1]))
        let input = root.appendingPathComponent("报告.v2.txt")
        let another = root.appendingPathComponent("再来一次.txt")
        let broken = root.appendingPathComponent("损坏.zip")
        let moved = root.appendingPathComponent("待移动.txt")
        for source in [input, another, broken, moved] {
            try Data(source.lastPathComponent.utf8).write(to: source)
        }
        let locked = try service.compress([input], to: root, name: "加密", format: .zip,
                                          password: "test", cancellation: ArchiveCancellation())
        let plain = try service.compress([another], to: root, name: "普通", format: .zip,
                                         password: nil, cancellation: ArchiveCancellation())

        var errors = [String]()
        var picker: ((NSApplication.ModalResponse) -> Void)?
        var onAlert: (() -> Void)?
        var model: JobModel!
        model = JobModel(bringToFront: {}, presentFinderDialog: { dialog in
            if dialog == nil { model.dialogDismissed() }
        }, presentError: { _, detail in
            errors.append(detail)
            onAlert?()
        }, endFinderUI: {}, service: service, showPicker: { _, reply in
            precondition(picker == nil)
            picker = reply
        })
        func closePicker() {
            let callback = picker!
            picker = nil
            callback(.cancel)
        }
        func exists(_ name: String) -> Bool { fm.fileExists(atPath: root.appendingPathComponent(name).path) }
        let direct = FinderRequest(action: .zipHere, urls: [input])
        let batch = FinderRequest(action: .extractHere, urls: [locked, plain])
        let settings = FinderRequest(action: .compressAs, urls: [another])
        precondition(model.select([plain], inferMode: false))
        precondition(!model.select([input], inferMode: false) && model.selection == [plain])
        precondition(!model.panel(model!, shouldEnable: input) && model.panel(model!, shouldEnable: plain))
        model.chooseInputs()
        precondition(model.isBusy && picker != nil)
        closePicker()
        precondition(!model.isBusy && model.selection == [plain])
        model.chooseExtractionFolder()
        model.receive(settings)
        precondition(model.dialog == nil && model.waiting.count == 1)
        closePicker()
        try await wait("选择器关闭后继续") { model.dialog != nil }
        precondition(model.inputs == [another] && model.selection == [plain])
        model.dialog = nil
        try await wait("关闭访达设置窗") { !model.isBusy }

        // A form that has been dismissed in SwiftUI still owns the sheet until onDismiss.
        precondition(model.select([input, plain], inferMode: true) && model.mixedSelection)
        precondition(model.mode == .compress && model.select([input], inferMode: false))
        model.openCompression()
        model.receive(direct)
        model.receive(settings)
        model.receive(direct)
        model.removeWaiting(model.waiting[1].id)
        model.compress(to: out, name: "手动", format: .sevenZip, password: nil)
        try await wait("主窗口完成") { model.progress == nil }
        precondition(model.waiting.count == 2 && !exists("报告.v2.zip") && !model.fromFinder)
        let lastResults = model.results
        precondition(lastResults.first?.lastPathComponent == "手动.7z")
        model.dialogDismissed()
        try await wait("重复操作") { !model.isBusy }
        precondition(exists("报告.v2.zip") && exists("报告.v2 2.zip") && !exists("报告.v2 3.zip"))
        precondition(model.selection == [input] && model.results == lastResults && errors.isEmpty)

        // A wrong password, a skip, a broken archive and a moved source must not lose later requests.
        model.receive(batch)
        model.receive(FinderRequest(action: .compressAs, urls: [moved]))
        model.receive(FinderRequest(action: .extractHere, urls: [broken, plain]))
        model.receive(FinderRequest(action: .extractTo, urls: [plain]))
        try await wait("输入密码") { model.passwordPath == locked.path }
        precondition(model.cancelTitle == "取消本批" && model.waiting.count == 3 && picker == nil)
        try fm.removeItem(at: moved)
        model.answerPassword("wrong")
        try await wait("密码重试") {
            if case .password(_, true) = model.dialog { return true }
            return false
        }
        if ProcessInfo.processInfo.environment["ZIPGO_LONG_QUEUE_CHECK"] == "1" {
            try await Task.sleep(for: .seconds(62))
        }
        onAlert = {
            onAlert = nil
            model.receive(settings)
        }
        model.answerPassword(nil)
        try await wait("轮到选目录") { picker != nil }
        precondition(errors.count == 2 && errors[0].contains(moved.path) && errors[1].contains(broken.path))
        precondition(exists("再来一次 2.txt") && exists("再来一次 3.txt") && !exists("报告.v2 2.txt"))
        precondition(model.waiting.count == 1)
        closePicker()
        try await wait("错误窗期间收到的操作") { model.dialog != nil }
        precondition(model.inputs == [another])
        model.dialog = nil
        try await wait("恢复主窗口") { !model.isBusy }
        precondition(model.results == lastResults && model.selection == [input])

        model.changeMode(.extract)
        precondition(model.select([plain, locked, plain], inferMode: false))
        model.extract(to: out)
        model.receive(direct)
        try await wait("主窗口密码") { model.dialog != nil }
        model.cancel()
        model.dialogDismissed()
        try await wait("仅取消本批") { !model.isBusy }
        precondition(model.status == "已取消 · 完成 1/3" && model.results.count == 1)
        precondition(exists("报告.v2 3.zip") && fm.fileExists(atPath: model.results[0].path))
        model.extract(to: out)
        try await wait("主窗口跳过") { model.dialog != nil }
        model.answerPassword(nil)
        model.dialogDismissed()
        try await wait("下一包") { !model.isBusy }
        precondition(model.status == "解压结束 · 成功 2 个 · 跳过 1 个" && model.results.count == 2)

        model.receive(batch)
        model.receive(direct)
        try await wait("停止确认") { model.passwordPath != nil }
        model.stopAll { count in precondition(count == 1); return false }
        precondition(model.dialog != nil && model.waiting.count == 1)
        model.stopAll { _ in true }
        try await wait("停止全部") { !model.isBusy }
        precondition(!exists("报告.v2 4.zip") && !exists("再来一次 4.txt"))

        model.receive(FinderRequest(action: .extractHere, urls: [locked]))
        model.receive(direct)
        try await wait("单项密码") { model.passwordPath != nil }
        precondition(model.cancelTitle == "取消")
        model.answerPassword("test")
        model.pauseForQuit()
        try await wait("退出提示期间完成") { model.progress == nil }
        precondition(exists("报告.v2 2.txt") && !exists("报告.v2 4.zip") && model.waiting.count == 1)
        model.resumeScheduling()
        try await wait("放弃退出") { !model.isBusy }
        precondition(exists("报告.v2 4.zip"))
        model.receive(batch)
        model.receive(direct)
        try await wait("确认退出") { model.dialog != nil }
        var quit = false
        precondition(model.cancelBeforeQuit { quit = true })
        try await wait("取消清理") { quit }
        precondition(model.waiting.isEmpty && !exists("报告.v2 5.zip"))
        for folder in [root, out] {
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            precondition(!names.contains { $0.hasPrefix(".zipgo-") })
        }
        print("ZipGo job and queue checks passed")
    }
}
