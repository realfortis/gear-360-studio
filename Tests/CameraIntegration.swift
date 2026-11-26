import Foundation

@main
enum CameraIntegration {
    static func main() {
        do {
            let token = Cancellation()
            let camera = try CameraConnection(cancellation: token)
            try camera.open()
            let files = try camera.files()
            print("USB camera visible with \(files.count) supported files")
            guard CommandLine.arguments.count > 1 else { return }
            let fixture = CommandLine.arguments[1] == "--fixture"
            let directory = URL(fileURLWithPath: CommandLine.arguments.last!, isDirectory: true)
            let selected = fixture ? files.first : files.filter { $0.size > 0 }.min { $0.size < $1.size }
            guard let selected else { throw AppError("The camera had no transferable media.") }
            if fixture && (files.count != 1 || selected.size != 777 || selected.name != "360_fixture.JPG") {
                throw AppError("The USB file list was decoded incorrectly.")
            }
            let output = directory.appendingPathComponent(selected.name)
            try camera.download(selected, to: output) { _ in }
            if fixture {
                let data = try Data(contentsOf: output)
                guard data == Data((0..<777).map { UInt8($0 % 251) }) else {
                    throw AppError("The downloaded bytes differ from the fixture.")
                }
            }
            camera.close()
            camera.close()
            print("PASS USB file listing and \(selected.size)-byte download")
        } catch {
            print("USB check: \(error.localizedDescription)")
            exit(1)
        }
    }
}
