import SwiftUI
import MirageCore
import UniformTypeIdentifiers

struct RegionalTransitSettings: View {
    @State private var dates: [String: Date] = [:]
    @State private var choosingFile = false
    @State private var busy = false
    @State private var message = ""
    @AppStorage(RegionalTransit.selection) private var useImported = false

    var body: some View {
        Section("Offline transit timetables") {
            Text("Phoenix and San Diego timetables download on the first local transit search. Choose a start and destination within 100 m of agency stops.")
                .font(.caption)
            ForEach(RegionalFeed.allCases) { feed in
                VStack(alignment: .leading) {
                    Button("\(dates[feed.rawValue] == nil ? "Download" : "Update") \(feed.title)") {
                        perform { try await RegionalTransit.shared.download(feed) }
                    }
                    if let date = dates[feed.rawValue] { Text("Downloaded \(date.formatted(date: .abbreviated, time: .omitted))").font(.caption) }
                }
            }
            Button("Import agency timetable (.zip)") { choosingFile = true }
            if dates[RegionalTransit.imported] != nil {
                Toggle("Use imported timetable", isOn: $useImported)
            }
            if busy { ProgressView("Preparing timetable…") }
            if !message.isEmpty { Text(message).font(.caption) }
            Link("City of Phoenix Open Data · Valley Metro schedules", destination: RegionalFeed.phoenix.source)
            Link("San Diego Metropolitan Transit System · schedules", destination: RegionalFeed.sanDiego.source)
        }
        .disabled(busy)
        .task { dates = await RegionalTransit.shared.dates() }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.zip]) { result in
            do {
                let url = try result.get()
                perform { try await RegionalTransit.shared.install(url) }
            } catch { message = error.localizedDescription }
        }
    }

    private func perform(_ work: @escaping () async throws -> String) {
        busy = true
        message = ""
        Task { @MainActor in
            do { message = "\(try await work()) timetable ready." }
            catch { message = error.localizedDescription }
            dates = await RegionalTransit.shared.dates()
            busy = false
        }
    }
}

@MainActor
struct RegionalStopResults: View {
    let query: String
    let near: Coordinate?
    let onSelect: (StopChoice) -> Void
    @State private var stops: [(name: String, point: Coordinate)] = []
    @State private var hint = ""

    var body: some View {
        Section("Transit stops · offline") {
            ForEach(stops.indices, id: \.self) { i in
                let stop = stops[i]
                Button {
                    onSelect(StopChoice(name: stop.name, address: "Agency transit stop", point: stop.point))
                } label: {
                    VStack(alignment: .leading) {
                        Text(stop.name)
                        Text(String(format: "%.5f, %.5f", stop.point.lat, stop.point.lng)).font(.caption)
                    }
                }
            }
            if stops.isEmpty { Text(hint.isEmpty ? "Enter a stop name" : hint).font(.caption) }
        }
        .task(id: query) {
            stops = []
            hint = ""
            let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (words.isEmpty && near != nil) || words.count >= 2, SavedStopPlanner.parseCoordinate(words) == nil else { return }
            do {
                try await Task.sleep(for: .milliseconds(200))
                let result = try await RegionalTransit.shared.findStops(words, near: near)
                try Task.checkCancellation()
                stops = result ?? []
                if result == nil { hint = "Download or import a timetable in Setup to find agency stops offline." }
                else if stops.isEmpty { hint = "No matching agency stops." }
            } catch {
                if !Task.isCancelled { hint = error.localizedDescription }
            }
        }
    }
}
