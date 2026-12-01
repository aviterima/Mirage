import Network
import SwiftUI

@MainActor
private final class AppNetworkPath: ObservableObject {
    @Published var summary = "Checking…"
    private var monitor: NWPathMonitor?

    func start() {
        guard monitor == nil else { return }
        let next = NWPathMonitor()
        monitor = next
        next.pathUpdateHandler = { [weak self, weak next] path in
            let label: String
            if path.status != .satisfied { label = "Offline" }
            else if path.usesInterfaceType(.wifi) { label = "Wi-Fi" }
            else if path.usesInterfaceType(.cellular) { label = "Cellular" }
            else if path.usesInterfaceType(.wiredEthernet) { label = "Wired" }
            else { label = "Connected" }
            Task { @MainActor in
                guard let self, let next, self.monitor === next else { return }
                self.summary = label
            }
        }
        next.start(queue: DispatchQueue(label: "com.mirage.car-connection"))
    }
    func stop() { monitor?.cancel(); monitor = nil }
}

struct CarConnectionView: View {
    @StateObject private var path = AppNetworkPath()
    var body: some View {
        Form {
            Section("Connection") {
                LabeledContent("Mirage network path", value: path.summary)
                Text("For wireless CarPlay, check Wi-Fi and Bluetooth on the iPhone. In Settings → General → CarPlay, select your car. For wired CarPlay, use the car’s CarPlay USB port.")
            }
            Section("Check location while parked") {
                Text("Open your navigation app on the iPhone and on the car display. Compare the location during a Mirage route and after Stop. The car may use its own location source.")
                Link("Apple’s CarPlay connection guide", destination: URL(string: "https://support.apple.com/en-us/105109")!)
            }
        }.navigationTitle("CarPlay connection")
        .onAppear { path.start() }.onDisappear { path.stop() }
    }
}
