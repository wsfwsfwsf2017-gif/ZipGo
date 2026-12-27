import AppKit
import SwiftUI
import ZipGoShared

@main
@MainActor
enum ZipGoApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private lazy var model = JobModel(
        bringToFront: { [weak self] in self?.showMainWindow() },
        presentFinderDialog: { [weak self] in self?.showFinderDialog($0) },
        presentError: { [weak self] title, detail in self?.showError(title, detail: detail) },
        endFinderUI: { [weak self] in self?.endFinderUI() },
        showPicker: { [weak self] panel, reply in
            self?.showPicker(panel, reply: reply)
        }
    )
    private var inbox: FinderInbox?
    private var mainWindow: NSWindow?
    private var finderPanel: NSPanel?
    private var finishedLaunching = false
    private var restoreMainWindow = false
    private var pendingOpenURLs: [[URL]] = []
    private var openMainAtLaunch = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        finishedLaunching = true
        for urls in pendingOpenURLs { application(NSApp, open: urls) }
        pendingOpenURLs.removeAll()
        inbox = FinderInbox(onError: { [weak self] in self?.model.receiveError($0) }) {
            [weak self] in self?.model.receive($0)
        }
        if openMainAtLaunch, !model.isBusy { showMainWindow() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshFinderStatus()
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard finishedLaunching else {
            pendingOpenURLs.append(urls)
            return
        }
        model.receive(FinderRequest(action: .extractHere, urls: urls))
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        guard pendingOpenURLs.isEmpty, !model.isBusy else { return false }
        if finishedLaunching { showMainWindow() }
        else { openMainAtLaunch = true }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.isBusy {
            model.pauseForQuit()
            let alert = NSAlert()
            alert.messageText = "退出 ZipGo？"
            alert.informativeText = "退出将取消当前操作和 \(model.waiting.count) 项等待任务，丢弃未提交的设置。已完成的文件会保留。"
            alert.addButton(withTitle: "继续使用")
            alert.addButton(withTitle: "退出")
            guard alert.runModal() == .alertSecondButtonReturn else {
                model.resumeScheduling()
                return .terminateCancel
            }
        }
        return model.cancelBeforeQuit { sender.reply(toApplicationShouldTerminate: true) }
            ? .terminateLater : .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, sender.isActive, !model.isPresentingFinderUI { showMainWindow() }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    private func showFinderDialog(_ dialog: JobModel.Dialog?) {
        if let finderPanel {
            finderPanel.orderOut(nil)
            self.finderPanel = nil
            model.dialogDismissed()
        }
        guard let dialog else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "ZipGo"
        panel.hidesOnDeactivate = false
        let content: AnyView
        switch dialog {
        case .compression:
            content = AnyView(CompressionView(inputs: model.inputs, model: model) { [weak panel] start, completion in
                panel?.orderOut(nil)
                JobModel.chooseFolder(start: start, prompt: "选择") { folder in
                    completion(folder)
                    panel?.makeKeyAndOrderFront(nil)
                }
            })
        case .password(let name, let retry):
            content = AnyView(PasswordView(name: name, retry: retry, model: model))
        }
        let host = NSHostingController(rootView: content)
        host.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        panel.contentViewController = host
        panel.setContentSize(host.view.fittingSize)
        panel.center()
        finderPanel = panel
        activateFinderUI()
        panel.makeKeyAndOrderFront(nil)
    }

    private func activateFinderUI() {
        if mainWindow?.isVisible == true {
            restoreMainWindow = true
            mainWindow?.orderOut(nil)
        }
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showPicker(_ panel: NSOpenPanel, reply: @escaping (NSApplication.ModalResponse) -> Void) {
        if model.fromFinder { activateFinderUI() }
        panel.begin(completionHandler: reply)
    }

    private func endFinderUI() {
        guard restoreMainWindow else { return }
        restoreMainWindow = false
        NSApp.setActivationPolicy(.regular)
        mainWindow?.orderFront(nil)
    }

    private func showError(_ title: String, detail: String) {
        activateFinderUI()
        let alert = NSAlert()
        alert.messageText = title
        if detail.count < 170 && !detail.contains("\n") {
            alert.informativeText = detail
        } else {
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = NSRect(x: 0, y: 0, width: 350, height: 140)
            if let text = scroll.documentView as? NSTextView {
                text.isEditable = false
                text.isSelectable = true
                text.font = .systemFont(ofSize: NSFont.systemFontSize)
                text.string = detail
            }
            alert.accessoryView = scroll
        }
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        if mainWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 350),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = "ZipGo"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentViewController = NSHostingController(rootView: MainView(model: model))
            window.setContentSize(NSSize(width: 520, height: 350))
            window.center()
            mainWindow = window
        }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    private func installMenu() {
        let menu = NSMenu()
        let application = NSMenu(title: "ZipGo")
        application.addItem(withTitle: "关于 ZipGo", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        application.addItem(.separator())
        application.addItem(withTitle: "隐藏 ZipGo", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        application.addItem(withTitle: "退出 ZipGo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(NSMenuItem())
        menu.items[0].submenu = application

        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        menu.addItem(editItem)

        let windows = NSMenu(title: "窗口")
        windows.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let windowItem = NSMenuItem()
        windowItem.submenu = windows
        menu.addItem(windowItem)
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windows
    }
}
