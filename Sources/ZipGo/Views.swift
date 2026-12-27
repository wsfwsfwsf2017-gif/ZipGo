import AppKit
import FinderSync
import SwiftUI
import ZipGoCore
import ZipGoShared

// Command Line Tools can provide the property wrapper without the SwiftUI macro plugin.
private typealias ViewState<Value> = SwiftUI.State<Value>

struct MainView: View {
    @ObservedObject var model: JobModel
    @ViewState private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(model.finderEnabled ? "访达菜单已启用" : "访达菜单未启用",
                      systemImage: model.finderEnabled ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(.secondary)
                Spacer()
                WaitingButton(model: model)
                Button(model.finderEnabled ? "管理访达菜单…" : "启用访达菜单…") {
                    FIFinderSyncController.showExtensionManagementInterface()
                }
                .help("在系统设置中管理访达扩展")
                .controlSize(.small)
            }
            Picker("操作", selection: Binding(get: { model.mode }, set: { model.changeMode($0) })) {
                ForEach(JobModel.Mode.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(model.isBusy)

            dropArea
            footer.layoutPriority(1)
        }
        .padding(18)
        .frame(minWidth: 450, minHeight: 311)
        .sheet(item: Binding(get: { model.fromFinder ? nil : model.dialog },
                            set: { if !model.fromFinder { model.dialog = $0 } }),
               onDismiss: model.dialogDismissed) { dialog in
            switch dialog {
            case .compression:
                CompressionView(inputs: model.selection, model: model)
            case .password(let name, let retry):
                PasswordView(name: name, retry: retry, model: model)
            }
        }
    }

    private var dropArea: some View {
        VStack(spacing: 6) {
            if model.selection.isEmpty {
                Image(systemName: model.mode == .extract ? "archivebox" : "doc.on.doc")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(model.mode == .extract ? "拖入压缩包" : "拖入文件或文件夹")
                    .font(.headline)
                Text(model.mode == .extract ? "ZIP、7z、RAR、TAR、TAR.GZ、TGZ" : "可同时选择多个项目")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("已选中 \(model.selection.count) 项").font(.headline)
                    DetailsButton(paths: model.selection)
                }
                VStack(spacing: 2) {
                    ForEach(Array(model.selection.prefix(3).enumerated()), id: \.offset) { _, item in
                        Text(item.lastPathComponent)
                            .font(.subheadline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(item.path(percentEncoded: false))
                            .textSelection(.enabled)
                    }
                }
                if model.mode == .compress && model.mixedSelection {
                    Label("包含压缩包和其他项目，将全部一起压缩。", systemImage: "info.circle")
                        .font(.subheadline)
                }
            }
            Button(model.selection.isEmpty ? "选择项目…" : "重新选择…", action: model.chooseInputs)
                .keyboardShortcut("o")
                .disabled(model.isBusy)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(targeted ? Color.accentColor.opacity(0.11) : Color.secondary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(
                targeted ? Color.accentColor : Color.secondary.opacity(0.35),
                style: StrokeStyle(lineWidth: 1, dash: [5, 4])
            )
            .allowsHitTesting(false)
        }
        .dropDestination(for: URL.self) { urls, _ in model.select(urls, inferMode: true) } isTargeted: {
            targeted = $0 && !model.isBusy
        }
    }

    @ViewBuilder private var footer: some View {
        if let progress = model.progress {
            HStack {
                ProgressView().controlSize(.small).accessibilityLabel("正在处理")
                VStack(alignment: .leading, spacing: 3) {
                    if let title = model.activeTitle, title != progress {
                        Text(title).font(.headline).lineLimit(1).truncationMode(.middle).help(title)
                    }
                    Text(progress).lineLimit(2).truncationMode(.middle).help(progress)
                }
                Spacer()
                Button(model.cancelTitle, action: model.cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(progress == "正在取消…" || model.dialog != nil)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if let status = model.status {
                    Text(status)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.secondary)
                        .help(status)
                        .textSelection(.enabled)
                }
                HStack {
                    if !model.failures.isEmpty {
                        DetailsButton(failures: model.failures)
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
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selection.isEmpty || model.isBusy)
                }
            }
        }
    }
}

private struct CopyButton: View {
    let text: String
    let title: String
    var iconOnly = true
    @ViewState private var copied = false

    var body: some View {
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            copied = pasteboard.setString(text, forType: .string)
        } label: {
            if iconOnly {
                Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 16)
            } else {
                Text(copied ? "已复制" : title)
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(copied ? "已复制" : title)
        .help(copied ? "已复制" : title)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}

// Keep the main window's controls accessible even with a long selection or a batch of failures.
private struct DetailsButton: View {
    private struct Snapshot: Identifiable {
        let id = UUID()
        let items: [String]
    }

    let title: String
    let label: String
    let makeItems: () -> [String]
    @ViewState private var snapshot: Snapshot?

    init(paths: [URL]) {
        title = "所选项目"
        label = paths.count > 3 ? "查看全部 \(paths.count) 项" : "查看路径"
        makeItems = { paths.map { $0.path(percentEncoded: false) } }
    }

    init(failures: [String]) {
        title = "失败详情"
        label = "失败详情（\(failures.count)）"
        makeItems = { failures }
    }

    var body: some View {
        Button(label) { snapshot = Snapshot(items: makeItems()) }
            .buttonStyle(.link)
            .popover(item: $snapshot) { snapshot in
                let items = snapshot.items
                VStack(spacing: 10) {
                    HStack {
                        Text("\(title)（\(items.count)）").font(.headline)
                        Spacer()
                        CopyButton(text: items.joined(separator: "\n"), title: "复制全部", iconOnly: false)
                    }
                    Divider()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(items.indices, id: \.self) { index in
                                HStack(alignment: .top) {
                                    Text(items[index])
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    CopyButton(text: items[index], title: "复制第 \(index + 1) 项")
                                }
                            }
                        }
                    }
                    .frame(height: min(240, 24 + CGFloat(items.count) * 42))
                    .scrollBounceBehavior(.basedOnSize)
                }
                .padding(16)
                .frame(width: 390)
            }
    }
}

private struct WaitingButton: View {
    @ObservedObject var model: JobModel
    @ViewState private var showing = false

    var body: some View {
        if !model.waiting.isEmpty {
            Button("等待 \(model.waiting.count) 项") { showing = true }
                .controlSize(.small)
                .popover(isPresented: $showing) {
                    VStack(spacing: 12) {
                        HStack {
                            Text("等待中的任务（\(model.waiting.count)）").font(.headline)
                            Spacer()
                            Button("停止全部", role: .destructive) {
                                showing = false
                                model.stopAll()
                            }
                        }
                        Divider()
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                ForEach(model.waiting) { request in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(request.title).font(.headline)
                                            Text(request.detail).foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                                .textSelection(.enabled)
                                        }
                                        Spacer()
                                        Button("移除") { model.removeWaiting(request.id) }
                                            .accessibilityLabel("移除\(request.title)")
                                    }
                                }
                            }
                        }
                        .frame(height: min(240, 20 + CGFloat(model.waiting.count) * 58))
                        .scrollBounceBehavior(.basedOnSize)
                    }
                    .padding(16)
                    .frame(width: 370)
                }
                .onDisappear { showing = false }
        }
    }
}

struct CompressionView: View {
    @ObservedObject var model: JobModel
    let chooseDestination: @MainActor (URL, @escaping (URL?) -> Void) -> Void
    @ViewState private var name: String
    @ViewState private var destination: URL
    @ViewState private var format: ArchiveFormat = .zip
    @ViewState private var encrypted = false
    @ViewState private var password = ""
    @ViewState private var confirmation = ""
    @ViewState private var checkedConfirmation = false
    private enum Field { case name, password, confirmation }
    @FocusState private var focus: Field?

    init(inputs: [URL], model: JobModel,
         chooseDestination: @escaping @MainActor (URL, @escaping (URL?) -> Void) -> Void = { start, completion in
             JobModel.chooseFolder(start: start, prompt: "选择", completion: completion)
         }) {
        self.model = model
        self.chooseDestination = chooseDestination
        _name = State(initialValue: FinderRequest.compressionName(for: inputs))
        _destination = State(initialValue: inputs.first?.deletingLastPathComponent() ?? .homeDirectory)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    private var nameError: String? {
        if trimmedName.isEmpty { return "请输入压缩包名称。" }
        if !ArchiveService.isValidArchiveName(trimmedName) {
            return "不能使用 /、: 或控制字符，也不能只填 . 或 ..。"
        }
        return nil
    }

    private var passwordValid: Bool { ArchiveService.isValidPassword(password, creating: format) }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("压缩为…").font(.title3.weight(.semibold))
                Spacer()
                WaitingButton(model: model)
            }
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
                        TextField("压缩包名称", text: $name).focused($focus, equals: .name)
                        Text("." + format.rawValue).foregroundStyle(.secondary)
                    }
                }
                if let nameError {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        FieldError(message: nameError)
                    }
                }
                GridRow {
                    Text("位置").foregroundStyle(.secondary)
                    HStack {
                        let path = destination.path(percentEncoded: false)
                        Text(path).lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
                        Spacer(minLength: 4)
                        CopyButton(text: path, title: "复制输出路径")
                        Button("更改…") {
                            chooseDestination(destination) { folder in
                                if let folder { destination = folder }
                            }
                        }
                    }
                }
            }
            Toggle("使用密码加密", isOn: $encrypted)
                .onChange(of: encrypted) { _, enabled in
                    if enabled { focus = .password }
                }
            if encrypted { passwordFields }
            HStack {
                Spacer()
                Button("取消") { model.dialog = nil }.keyboardShortcut(.cancelAction)
                Button("压缩") {
                    model.compress(to: destination, name: trimmedName, format: format,
                                   password: encrypted ? password : nil)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(nameError != nil || (encrypted && (password != confirmation || !passwordValid)))
            }
        }
        .padding(20)
        .frame(width: 450)
        .onAppear { focus = .name }
        .onChange(of: focus) { previous, _ in
            if previous == .confirmation { checkedConfirmation = true }
        }
    }

    private var passwordFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Text("密码").foregroundStyle(.secondary)
                SecureField("密码", text: $password).focused($focus, equals: .password)
            }
            GridRow {
                Text("确认密码").foregroundStyle(.secondary)
                SecureField("确认密码", text: $confirmation).focused($focus, equals: .confirmation)
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                if !password.isEmpty && !passwordValid {
                    FieldError(message: format == .zip ? "ZIP 密码须为 1–99 个可打印 ASCII 字符。" : "密码不可包含换行或空字符。")
                } else if password != confirmation && (!confirmation.isEmpty || checkedConfirmation) {
                    FieldError(message: "两次输入的密码不一致。")
                } else {
                    Text(format == .zip ? "ZIP 使用 AES-256，密码可用 1–99 个可打印 ASCII 字符。"
                         : "7z 支持中文密码，并会同时加密包内文件名。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct FieldError: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.callout)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct PasswordView: View {
    let name: String
    let retry: Bool
    @ObservedObject var model: JobModel
    @ViewState private var password = ""
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("输入解压密码").font(.title3.weight(.semibold))
                Spacer()
                WaitingButton(model: model)
            }
            HStack {
                let path = model.passwordPath ?? name
                Text(name).lineLimit(2).truncationMode(.middle).help(path).textSelection(.enabled)
                Spacer(minLength: 4)
                CopyButton(text: path, title: "复制压缩包路径")
            }
            if retry {
                FieldError(message: "密码不正确，或加密数据已损坏。可以重试或跳过此包。")
            }
            HStack {
                Text("密码").foregroundStyle(.secondary)
                SecureField("密码", text: $password).focused($passwordFocused)
            }
            HStack {
                Button(model.cancelTitle, action: model.cancel).keyboardShortcut(.cancelAction)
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
