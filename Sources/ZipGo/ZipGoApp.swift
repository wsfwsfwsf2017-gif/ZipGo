import AppKit
import FinderSync
import SwiftUI
import ZipGoCore
import ZipGoShared

// Use the property wrapper when the Command Line Tools lack the SwiftUI macro plugin.
private typealias ViewState<Value> = SwiftUI.State<Value>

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
        activateFinderUI: { [weak self] in self?.activateFinderUI() },
        presentFinderDialog: { [weak self] in self?.showFinderDialog($0) }
    )
    private var inbox: FinderInbox?
    private var mainWindow: NSWindow?
    private var finderPanel: NSPanel?
    private var finishedLaunching = false
    private var pendingOpenURLs: [URL] = []
    private var openMainAtLaunch = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        inbox = FinderInbox { [weak self] in self?.model.receive($0) }
        finishedLaunching = true
        if !pendingOpenURLs.isEmpty {
            let urls = pendingOpenURLs
            pendingOpenURLs.removeAll()
            application(NSApp, open: urls)
        } else if openMainAtLaunch, !model.fromFinder {
            showMainWindow()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshFinderStatus()
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard finishedLaunching else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        model.receive(FinderRequest(action: .extractHere, urls: urls))
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        guard pendingOpenURLs.isEmpty, !model.fromFinder else { return false }
        if finishedLaunching { showMainWindow() }
        else { openMainAtLaunch = true }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.isBusy {
            let alert = NSAlert()
            alert.messageText = "退出 ZipGo？"
            alert.informativeText = "正在处理的任务将取消，未提交的设置将丢失。"
            alert.addButton(withTitle: "继续使用")
            alert.addButton(withTitle: "退出")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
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
            content = AnyView(CompressionView(inputs: model.selection, model: model) { [weak panel] start, completion in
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
        panel.contentViewController = host
        panel.setContentSize(host.view.fittingSize)
        panel.center()
        finderPanel = panel
        activateFinderUI()
        panel.makeKeyAndOrderFront(nil)
    }

    private func activateFinderUI() {
        mainWindow?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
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

struct MainView: View {
    @ObservedObject var model: JobModel
    @ViewState private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("ZipGo", systemImage: "archivebox")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button(model.finderEnabled ? "访达菜单已启用" : "启用访达菜单…") {
                    FIFinderSyncController.showExtensionManagementInterface()
                }
                .controlSize(.small)
            }
            Picker("操作", selection: Binding(get: { model.mode }, set: { model.changeMode($0) })) {
                ForEach(JobModel.Mode.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(model.isBusy)

            VStack(spacing: 8) {
                if model.selection.isEmpty {
                    Image(systemName: model.mode == .extract ? "archivebox" : "doc.on.doc")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(model.mode == .extract ? "拖入压缩包" : "拖入文件或文件夹")
                        .font(.headline)
                    Text(model.mode == .extract ? "ZIP、7z、RAR、TAR、TAR.GZ" : "可同时选择多个项目")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("已选中 \(model.selection.count) 项").font(.headline)
                    ForEach(Array(model.selection.prefix(3).enumerated()), id: \.offset) { _, item in
                        Text(item.lastPathComponent)
                            .font(.subheadline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if model.selection.count > 3 {
                        Text("另有 \(model.selection.count - 3) 项").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button(model.selection.isEmpty ? "选择项目…" : "重新选择…", action: model.chooseInputs)
                    .disabled(model.isBusy)
            }
            .frame(maxWidth: .infinity, minHeight: 146)
            .padding(.horizontal, 12)
            .background(targeted ? Color.accentColor.opacity(0.11) : Color.secondary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12).strokeBorder(
                    targeted ? Color.accentColor : Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                )
            }
            .dropDestination(for: URL.self) { urls, _ in model.select(urls, inferMode: true) } isTargeted: {
                targeted = $0 && !model.isBusy
            }

            if let progress = model.progress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress).lineLimit(2)
                    Spacer()
                    Button("取消", action: model.cancel).disabled(progress == "正在取消…")
                }
            } else {
                HStack {
                    if let status = model.status {
                        Text(status).lineLimit(2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !model.results.isEmpty {
                        Button("在访达中显示", action: model.revealResults)
                    }
                    Button(model.mode == .extract ? "解压到…" : "压缩为…") {
                        if model.mode == .extract { model.chooseExtractionFolder() }
                        else { model.openCompression() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.selection.isEmpty || model.isBusy)
                }
            }
            if !model.failures.isEmpty {
                ScrollView {
                    Text(model.failures.joined(separator: "\n"))
                        .font(.caption)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 75)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(minWidth: 450, minHeight: 315)
        .sheet(item: Binding(get: { model.fromFinder ? nil : model.dialog }, set: { model.dialog = $0 }),
               onDismiss: model.dialogDismissed) { dialog in
            switch dialog {
            case .compression:
                CompressionView(inputs: model.selection, model: model)
            case .password(let name, let retry):
                PasswordView(name: name, retry: retry, model: model)
            }
        }
    }
}

struct CompressionView: View {
    let model: JobModel
    let chooseDestination: @MainActor (URL, @escaping (URL?) -> Void) -> Void
    @ViewState private var name: String
    @ViewState private var destination: URL
    @ViewState private var format: ArchiveFormat = .zip
    @ViewState private var encrypted = false
    @ViewState private var password = ""
    @ViewState private var confirmation = ""

    init(inputs: [URL], model: JobModel,
         chooseDestination: @escaping @MainActor (URL, @escaping (URL?) -> Void) -> Void = { start, completion in
             JobModel.chooseFolder(start: start, prompt: "选择", completion: completion)
         }) {
        self.model = model
        self.chooseDestination = chooseDestination
        _name = State(initialValue: FinderRequest.compressionName(for: inputs))
        _destination = State(initialValue: inputs.first?.deletingLastPathComponent() ?? .homeDirectory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("压缩为…").font(.title3.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("格式").foregroundStyle(.secondary)
                    Picker("格式", selection: $format) {
                        ForEach(ArchiveFormat.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 142)
                }
                GridRow {
                    Text("名称").foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("压缩包名称", text: $name)
                        Text("." + format.rawValue).foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    Text("位置").foregroundStyle(.secondary)
                    HStack {
                        Text(destination.path(percentEncoded: false))
                            .lineLimit(1).truncationMode(.middle).help(destination.path)
                        Spacer(minLength: 4)
                        Button("更改…") {
                            chooseDestination(destination) { folder in
                                if let folder { destination = folder }
                            }
                        }
                    }
                }
            }
            Toggle("使用密码加密", isOn: $encrypted)
            if encrypted {
                SecureField("密码", text: $password)
                SecureField("确认密码", text: $confirmation)
                Text(format == .zip ? "ZIP 使用 AES-256，密码可用 1–99 个可打印 ASCII 字符。"
                     : "7z 支持中文密码，并会同时加密包内文件名。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { model.dialog = nil }.keyboardShortcut(.cancelAction)
                Button("压缩") {
                    model.compress(to: destination, name: name.trimmingCharacters(in: .whitespaces),
                                   format: format, password: encrypted ? password : nil)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty ||
                          (encrypted && (password != confirmation ||
                                        !ArchiveService.isValidPassword(password, creating: format))))
            }
        }
        .padding(20)
        .frame(width: 450)
    }
}

struct PasswordView: View {
    let name: String
    let retry: Bool
    let model: JobModel
    @ViewState private var password = ""
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("输入解压密码").font(.title3.weight(.semibold))
            Text(name).lineLimit(2)
            if retry {
                Text("密码不正确，或加密数据已损坏。可以重试或跳过此包。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SecureField("密码", text: $password).focused($passwordFocused)
            HStack {
                Button("取消全部", action: model.cancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button("跳过此包") { model.answerPassword(nil) }
                Button("解压") { model.answerPassword(password) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ArchiveService.isValidPassword(password))
            }
        }
        .padding(20)
        .frame(width: 390)
        .onAppear { passwordFocused = true }
        .interactiveDismissDisabled()
    }
}
