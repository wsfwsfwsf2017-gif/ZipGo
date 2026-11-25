import DiskArbitration
import Foundation

@main
enum FinderVolumeCheck {
    static func main() {
        let volume = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let session = DASessionCreate(nil),
              FinderMenu.isFileBackedVolume(volume, session: session) == true else {
            FileHandle.standardError.write(Data("Expected a mounted disk image at \(volume.path)\n".utf8))
            exit(1)
        }
    }
}
