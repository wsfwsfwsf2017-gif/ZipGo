import AppKit
import FinderSync

@objc(ZipGoFinderMenu)
final class FinderMenu: FIFinderSync {
    private lazy var menuIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "ZipGoMenu", withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.size = NSSize(width: 16, height: 16)
        return image
    }()

    override init() {
        super.init()
        updateVolumes()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(self, selector: #selector(updateVolumes), name: name, object: nil)
        }
    }

    @objc private func updateVolumes() {
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeIsLocalKey], options: [.skipHiddenVolumes]
        ) ?? []
        let localMounts = volumes.filter {
            $0.path.hasPrefix("/Volumes/") &&
                (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        }
        FIFinderSyncController.default().directoryURLs = Set([URL(fileURLWithPath: "/")] + localMounts)
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems,
              let urls = FIFinderSyncController.default().selectedItemURLs(), !urls.isEmpty else { return nil }
        let allArchives = urls.allSatisfy { !$0.hasDirectoryPath && ArchiveKind(url: $0) != nil }
        let menu = NSMenu()
        for action in FinderAction.available(for: urls, allArchives: allArchives) {
            let selector: Selector
            switch action {
            case .extractHere: selector = #selector(extractHere(_:))
            case .extractTo: selector = #selector(extractTo(_:))
            case .zipHere: selector = #selector(zipHere(_:))
            case .compressAs: selector = #selector(compressAs(_:))
            }
            let item = NSMenuItem(title: action.title, action: selector, keyEquivalent: "")
            item.target = self
            item.image = menuIcon
            #if compiler(>=6.4)
            if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
            #endif
            menu.addItem(item)
        }
        return menu
    }

    @objc private func extractHere(_ sender: Any?) { run(.extractHere) }
    @objc private func extractTo(_ sender: Any?) { run(.extractTo) }
    @objc private func zipHere(_ sender: Any?) { run(.zipHere) }
    @objc private func compressAs(_ sender: Any?) { run(.compressAs) }

    private func run(_ action: FinderAction) {
        guard let urls = FIFinderSyncController.default().selectedItemURLs(), !urls.isEmpty,
              let directory = FinderRequest.directory else { return }

        let base = directory.appendingPathComponent(UUID().uuidString)
        let pending = base.appendingPathExtension("pending")
        let requestURL = base.appendingPathExtension("json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(FinderRequest(action: action, urls: urls))
                .write(to: pending, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pending.path)
            try FileManager.default.moveItem(at: pending, to: requestURL)
        } catch {
            try? FileManager.default.removeItem(at: pending)
            NSLog("ZipGo: could not create Finder request (%ld)", (error as NSError).code)
            return
        }

        let app = Bundle.main.bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        // The running app watches the inbox. An additional open would send a reopen event.
        if let identifier = Bundle(url: app)?.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: {
               !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == app.standardizedFileURL.path
           }) {
            return
        }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        options.addsToRecentItems = false
        options.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.openApplication(at: app, configuration: options) { _, error in
            if let error {
                try? FileManager.default.removeItem(at: requestURL)
                NSLog("ZipGo: could not open Finder request (%ld)", (error as NSError).code)
            }
        }
    }
}
