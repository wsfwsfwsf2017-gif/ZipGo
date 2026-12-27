import AppKit
import DiskArbitration
import FinderSync
import IOKit.storage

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
        let session = DASessionCreate(nil)
        let localMounts = volumes.filter { url in
            // Registering a disk image root replaces its native Finder sidebar icon.
            guard url.path.hasPrefix("/Volumes/"), let session,
                  (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
            else { return false }
            return Self.isFileBackedVolume(url, session: session) == false
        }
        FIFinderSyncController.default().directoryURLs = Set([URL(fileURLWithPath: "/")] + localMounts)
    }

    static func isFileBackedVolume(_ url: URL, session: DASession) -> Bool? {
        guard let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL) else { return nil }
        let media = DADiskCopyIOMedia(disk)
        guard media != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(media) }
        let flags = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        let properties = IORegistryEntrySearchCFProperty(media, kIOServicePlane,
            kIOPropertyProtocolCharacteristicsKey as CFString, nil, flags) as? [String: Any]
        guard let location = properties?[kIOPropertyPhysicalInterconnectLocationKey] as? String else { return nil }
        return location == kIOPropertyInterconnectFileKey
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
            try FinderRequest.prepareDirectory(directory)
            let data = try FinderRequest(action: action, urls: urls).deliveryData()
            let fd = open(pending.path, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw FinderRequest.DeliveryError.unavailable }
            defer { unlink(pending.path) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: data)
            try file.close()
            try FileManager.default.moveItem(at: pending, to: requestURL)
        } catch {
            NSSound.beep()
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
                unlink(requestURL.path)
                NSSound.beep()
                NSLog("ZipGo: could not open Finder request (%ld)", (error as NSError).code)
            }
        }
    }
}
