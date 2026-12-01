import AppKit
import SwiftUI
#if MIRAGE_PERSONAL_MAC
import MirageUSBSetup
#endif

@main
struct PreparePhoneApp: App {
    var body: some Scene {
        WindowGroup("Prepare This iPhone") { SetupView() }
            .windowResizability(.contentSize)
            .commands { CommandGroup(replacing: .newItem) {} }
    }
}

@MainActor
private struct SetupView: View {
    @State private var running = false
    @State private var finished = false
    @State private var status = ""
    private let ipa = Bundle.main.url(forResource: "Mirage", withExtension: "ipa")

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Prepare This iPhone").font(.largeTitle.bold())
            Text(ipa == nil ? "Open the installed Mirage app on your iPhone." : "This private copy of Mirage was signed for its registered iPhone.")
            Text("Connect only that iPhone with a USB cable. Unlock it. In Finder, select the iPhone under Locations and click Trust if asked, then tap Trust on the phone.")
            if running {
                HStack { ProgressView().controlSize(.small); Text("Working over USB… Keep the iPhone unlocked.") }
            }
            if !status.isEmpty { Text(status).textSelection(.enabled).accessibilityLabel(status) }
            HStack {
                Spacer()
                if finished {
                    Button("Done") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
                } else {
                    Button(ipa == nil ? "Prepare This iPhone" : "Install Mirage and Prepare") { start() }
                        .keyboardShortcut(.defaultAction).disabled(running)
                }
            }
        }.padding(28).frame(width: 490).fixedSize(horizontal: false, vertical: true)
    }

    private func start() {
        guard !running else { return }
        running = true
        status = ""
        #if !MIRAGE_PERSONAL_MAC
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/mirage-usb-setup")
        let archive = ipa
        #endif
        Task {
            let code = await Task.detached(priority: .userInitiated) {
                #if MIRAGE_PERSONAL_MAC
                return mirage_prepare_personal_iphone()
                #else
                let process = Process()
                process.executableURL = executable
                process.arguments = archive.map { [$0.path] } ?? []
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return Int32(-1) }
                process.waitUntilExit()
                return process.terminationReason == .exit ? process.terminationStatus : Int32(-1)
                #endif
            }.value
            running = false
            finished = code == 0 || (20...22).contains(code)
            switch code {
            case 0: status = "Open Mirage on the iPhone. In Setup, check for the USB setup file. Keep the cable connected until Mirage confirms the import."
            case 20: status = "The USB setup file was delivered. Open Mirage to import it. This Mac needs full Xcode device support to check the iPhone’s developer image."
            case 21: status = "The USB setup file was delivered. Open Mirage to import it. Apple’s developer image is still unavailable on this phone. Unlock it and check Xcode’s Devices and Simulators window."
            case 22: status = "The USB setup file was delivered. Open Mirage to import it. The Mac could not confirm developer-image readiness for this iPhone."
            case 10: status = "The Mac cannot see a wired iPhone. Unlock it, reconnect with a data cable, and check that it appears in Finder."
            case 11: status = "The Mac sees several wired devices. Disconnect the others and try again."
            case 12: status = "Unlock the iPhone and open it in Finder. Confirm Trust on the Mac and the iPhone, then try again."
            case 13: status = "The iPhone declined the signed app. Check that this package was issued for this phone and its signing profile is current."
            case 14: status = "The Mirage app on this iPhone must support USB setup. Open the current Mirage build once and try again."
            case 15, 16: status = "The iPhone could not verify USB development pairing. Enable Developer Mode in Settings → Privacy & Security, finish its restart, unlock the phone, and try again."
            case 17: status = "The setup file could not be transferred. Reconnect the unlocked iPhone and try again."
            case 18: status = "The iPhone did not finish in time. Check it for a Trust prompt and retry once it appears in Finder."
            default: status = "The USB helper could not run. Reopen the complete Prepare This iPhone application from your signed package."
            }
        }
    }
}
