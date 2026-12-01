import SwiftUI
import MirageCore

struct TransitSettings: View {
    @State private var text = UserDefaults.standard.string(forKey: TransitDirections.preferenceKey) ?? TransitDirections.bundleEndpoint
    @State private var message = ""

    var body: some View {
        RegionalTransitSettings()
        Section("Online transit service") {
            TextField("MOTIS service URL", text: $text)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            Button("Save transit service") {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    UserDefaults.standard.set("", forKey: TransitDirections.preferenceKey)
                    text = ""
                    message = "Using the offline transit planner."
                } else {
                    do {
                        let url = try TransitDirections.endpoint(trimmed)
                        UserDefaults.standard.set(url.absoluteString, forKey: TransitDirections.preferenceKey)
                        text = url.absoluteString
                        message = "Transit service saved."
                    } catch { message = error.localizedDescription }
                }
            }
            if !TransitDirections.bundleEndpoint.isEmpty && text != TransitDirections.bundleEndpoint {
                Button("Use default online service") {
                    UserDefaults.standard.removeObject(forKey: TransitDirections.preferenceKey)
                    text = TransitDirections.bundleEndpoint
                    message = "Using the default online service."
                }
            }
            if !message.isEmpty { Text(message).font(.caption) }
            Text("Leave the address empty to use a downloaded timetable. An online service receives the start, destination and time when you request a transit route.")
                .font(.caption)
            if text.lowercased().contains("transitous.org") {
                Link("Transitous data sources and attribution", destination: URL(string: "https://transitous.org/sources/")!)
            }
        }
    }
}
