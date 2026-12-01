import SwiftUI
import MirageCore

@MainActor
struct PlannerPlacePicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var planner: SavedStopPlanner
    let library: [SavedScenario]
    let fieldTitle: String
    let locationTitle: String
    let onSelect: (StopChoice) -> Void
    let onPin: () -> Void
    let onLocation: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("Place, address or coordinates", text: $planner.query)
                            .autocorrectionDisabled().submitLabel(.search)
                            .onSubmit { planner.searchOtherPlaces() }.accessibilityIdentifier("stop-address")
                        if !planner.query.isEmpty {
                            Button { planner.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless).accessibilityLabel("Clear search")
                        }
                        VoiceFieldButton(text: $planner.query, field: "place or address")
                    }
                    HStack {
                        Button(action: onLocation) { Label(locationTitle, systemImage: "location") }
                        Spacer()
                        Button(action: onPin) { Label("Map pin", systemImage: "mappin") }
                    }.buttonStyle(.borderless)
                    Button("Search Apple Maps") { planner.searchOtherPlaces() }
                        .disabled(planner.query.trimmingCharacters(in: .whitespacesAndNewlines).count < 2)
                }
                if let coordinate = SavedStopPlanner.parseCoordinate(planner.query) {
                    Section { Button("Use \(planner.query)") {
                        onSelect(StopChoice(name: "Map pin", address: planner.query, point: coordinate))
                    }.accessibilityIdentifier("use-entered-coordinate") }
                }
                if planner.mode == .transit {
                    RegionalStopResults(query: planner.query, near: planner.stops.last?.point, onSelect: onSelect)
                }
                let matches = planner.savedMatches(library)
                Section("Saved places") {
                    if matches.isEmpty { Text("No matching saved places").foregroundStyle(.secondary) }
                    ForEach(matches, id: \.id) { item in
                        Button {
                            if let choice = StopChoice(saved: item) { onSelect(choice) }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Label(item.name, systemImage: item.favorite ? "star.fill" : "bookmark")
                                if !item.destAddress.isEmpty { Text(item.destAddress).font(.caption).foregroundStyle(.secondary) }
                            }
                        }.accessibilityIdentifier("saved-stop-picker-\(item.name)")
                    }
                }
                if planner.searching { ProgressView("Searching Apple Maps…") }
                if let message = planner.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                if !planner.remoteMatches.isEmpty {
                    Section("Search results") {
                        ForEach(planner.remoteMatches) { match in
                            Button { onSelect(match) } label: {
                                VStack(alignment: .leading) {
                                    Text(match.name)
                                    if !match.address.isEmpty { Text(match.address).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                }
            }
            .task(id: planner.query) {
                guard planner.mode != .transit else { return }
                let typed = planner.query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard typed.count >= 3, SavedStopPlanner.parseCoordinate(typed) == nil else { return }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard planner.query.trimmingCharacters(in: .whitespacesAndNewlines) == typed,
                      !planner.searching, planner.remoteMatches.isEmpty else { return }
                planner.searchOtherPlaces()
            }
            .navigationTitle(fieldTitle).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

struct PlannerStopEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var item: StopChoice
    @State private var speed: String
    @State private var minutes: String
    private let editCoordinates: Bool
    @State private var latitude: String
    @State private var longitude: String
    let onSave: (StopChoice) -> Void

    init(choice: StopChoice, editCoordinates: Bool = false, onSave: @escaping (StopChoice) -> Void) {
        self.editCoordinates = editCoordinates
        _latitude = State(initialValue: String(choice.point.lat))
        _longitude = State(initialValue: String(choice.point.lng))
        _item = State(initialValue: choice)
        _speed = State(initialValue: String(format: "%g", choice.stop.avgMph))
        _minutes = State(initialValue: String(choice.stop.dwellMinutes))
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Place") { TextField("Name", text: $item.stop.name).voiceInput($item.stop.name, field: "stop name") }
                if editCoordinates {
                    Section("Destination coordinates") {
                        TextField("Latitude", text: $latitude).keyboardType(.numbersAndPunctuation)
                        TextField("Longitude", text: $longitude).keyboardType(.numbersAndPunctuation)
                    }
                }
                Section("Incoming leg") {
                    Picker("Travel mode", selection: $item.stop.mode) {
                        ForEach(TravelMode.allCases, id: \.self) { Text($0.plannerTitle).tag($0) }
                    }.onChange(of: item.stop.mode) { _, value in speed = String(format: "%g", value.plannerSpeed) }
                    LabeledContent("Average speed (mph)") {
                        TextField("Speed", text: $speed).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                            .voiceInput($speed, field: "speed", input: .quantity)
                    }
                    if item.stop.mode == .transit {
                        Picker("Transit type", selection: $item.stop.routingTransitPref) {
                            Text("Any transit").tag(nil as String?)
                            ForEach(["BUS", "SUBWAY", "TRAM", "TRAIN", "RAIL", "FERRY"], id: \.self) {
                                Text($0.capitalized).tag(Optional($0))
                            }
                        }
                    }
                    Picker("Motion", selection: $item.stop.routingRealism) {
                        Text("Trip default").tag(nil as Realism?)
                        ForEach(Realism.allCases, id: \.self) { Text($0.rawValue.capitalized).tag(Optional($0)) }
                    }
                    Toggle("Arrive by", isOn: Binding(get: { item.stop.arriveByMillis != nil }, set: {
                        item.stop.arriveByMillis = $0 ? Int64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000) : nil
                    }))
                    if item.stop.arriveByMillis != nil {
                        DatePicker("Arrival", selection: Binding(get: { Date(timeIntervalSince1970: Double(item.stop.arriveByMillis ?? 0) / 1000) },
                            set: { item.stop.arriveByMillis = Int64($0.timeIntervalSince1970 * 1000) }))
                    }
                }
                Section("At this stop") {
                    Toggle("Stay until I leave", isOn: $item.stop.stayUntilLeave)
                    if !item.stop.stayUntilLeave {
                        LabeledContent("Stay (minutes)") {
                            TextField("Minutes", text: $minutes).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                                .voiceInput($minutes, field: "stay duration", input: .quantity)
                        }
                    }
                    Picker("Activity", selection: $item.stop.arrivalActivity) {
                        ForEach([ArrivalActivity.building, .table, .office, .conference, .outdoor, .parked, .trailhead], id: \.self) {
                            Text($0.rawValue.capitalized).tag($0)
                        }
                    }
                }
            }.navigationTitle("Stop settings")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Apply") {
                            guard let mph = Double(speed), let dwell = Int(minutes) else { return }
                            if editCoordinates, let point = editedPoint, point != item.point {
                                item.stop.point = point; item.stop.entrance = nil; item.stop.frozenRoute = nil
                                item.stop.address = ""; item.stop.placeId = ""
                            }
                            item.stop.avgMph = mph; item.stop.dwellMinutes = dwell; item.stop.ownRoutingPreferences = true
                            onSave(item)
                        }.disabled(!valid)
                    }
                }
        }
    }

    private var editedPoint: Coordinate? {
        guard let lat = Double(latitude), let lng = Double(longitude) else { return nil }
        let point = Coordinate(lat: lat, lng: lng)
        return point.isValid ? point : nil
    }

    private var valid: Bool {
        guard (!editCoordinates || editedPoint != nil), !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let mph = Double(speed), mph.isFinite, (1...1000).contains(mph),
              let dwell = Int(minutes), (0...1440).contains(dwell) else { return false }
        return true
    }
}
