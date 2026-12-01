import SwiftUI
import MirageCore

private enum LibraryFilter: String, CaseIterable {
    case all = "All", places = "Places", routes = "Routes", itineraries = "Itineraries"
    func matches(_ kind: ScenarioKind) -> Bool {
        switch self {
        case .all: return true
        case .places: return kind == .place
        case .routes: return kind == .route
        case .itineraries: return kind == .itinerary
        }
    }
}

private extension ScenarioKind {
    var libraryLabel: String {
        switch self { case .place: return "Place"; case .route: return "Route"; case .itinerary: return "Itinerary" }
    }
    var libraryIcon: String {
        switch self { case .place: return "mappin"; case .route: return "point.topleft.down.to.point.bottomright.curvepath"; case .itinerary: return "list.number" }
    }
}

private struct LibraryRow: Identifiable {
    let id: Int
    let item: SavedScenario
}

struct SavedLibraryView: View {
    @ObservedObject var model: ProofModel
    @ObservedObject var observer: LocationObserver
    let openPlan: (LibraryPlanSelection) -> Void
    let importBackup: () -> Void
    let exportBackup: () -> Void
    @State private var filter = LibraryFilter.all
    @State private var favoritesOnly = false
    @State private var query = ""
    @State private var editing: LibraryRow?
    @State private var creating = false
    @State private var deleting: LibraryRow?

    private var rows: [LibraryRow] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.saved.enumerated().compactMap { index, item -> LibraryRow? in
            let terms = [item.name, item.destName, item.destAddress] + item.aliases
            guard filter.matches(item.kind), !favoritesOnly || item.favorite, words.isEmpty || terms.contains(where: { $0.localizedCaseInsensitiveContains(words) }) else { return nil }
            return LibraryRow(id: index, item: item)
        }.sorted { a, b in
            if a.item.favorite != b.item.favorite { return a.item.favorite }
            if a.item.lastUsedAt != b.item.lastUsedAt { return a.item.lastUsedAt > b.item.lastUsedAt }
            let order = a.item.name.localizedCaseInsensitiveCompare(b.item.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }

    var body: some View {
        List {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Name, alias or address", text: $query).autocorrectionDisabled().submitLabel(.search)
                    .accessibilityIdentifier("library-search")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).accessibilityLabel("Clear library search")
                }
                VoiceFieldButton(text: $query, field: "library search")
            }
            Picker("Show", selection: $filter) {
                ForEach(LibraryFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Toggle("Favorites only", isOn: $favoritesOnly)
            if model.canUndoLibrary {
                Button("Undo library change") { Task { await model.undoLibrary() } }.disabled(model.libraryBusy)
            }
            if rows.isEmpty {
                ContentUnavailableView(model.saved.isEmpty ? "No saved places or plans" : "No matches",
                                       systemImage: "bookmark", description: Text(model.saved.isEmpty ? "Save a place or plan from the map, or import a Mirage backup." : "Try another search or category."))
            }
            ForEach(rows) { row in
                HStack {
                    Button {
                        openPlan(LibraryPlanSelection(item: row.item, action: .open))
                        var used = row.item
                        used.lastUsedAt = Int64(Date().timeIntervalSince1970 * 1000)
                        Task { await model.reviseSaved(at: row.id, expected: row.item, replacement: used) }
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                HStack {
                                    Text(row.item.name)
                                    if row.item.favorite { Image(systemName: "star.fill").foregroundStyle(.yellow).accessibilityLabel("Favorite") }
                                }
                                Text(row.item.destAddress.isEmpty ? row.item.kind.libraryLabel : row.item.destAddress)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: row.item.kind.libraryIcon) }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("library-item-\(row.item.name)")
                    Menu {
                        if !model.running {
                            if row.item.kind == .place {
                                Button("Use as start") { openPlan(LibraryPlanSelection(item: row.item, action: .useStart)) }
                                Button("Use as destination") { openPlan(LibraryPlanSelection(item: row.item, action: .useDestination)) }
                            } else {
                                Button("Add to itinerary") { openPlan(LibraryPlanSelection(item: row.item, action: .compose)) }
                            }
                        }
                        Button("Edit details") { editing = row }
                        Button(row.item.favorite ? "Remove from favorites" : "Add to favorites") {
                            var edited = row.item
                            edited.favorite.toggle()
                            Task { await model.reviseSaved(at: row.id, expected: row.item, replacement: edited) }
                        }
                        Button("Delete", role: .destructive) { deleting = row }
                    } label: {
                        Label("Options for \(row.item.name)", systemImage: "ellipsis.circle")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("library-options-\(row.item.name)")
                }.disabled(model.libraryBusy)
            }
            Section("Android backup") {
                Button("Import backup…", action: importBackup).disabled(model.libraryBusy)
                Button("Export backup…", action: exportBackup).disabled(model.libraryBusy)
                Text(model.status).font(.footnote)
            }
        }
        .toolbar { Button { creating = true } label: { Label("Add place", systemImage: "plus") } }
        .sheet(isPresented: $creating) { LibraryEditor(model: model, observer: observer) }
        .sheet(item: $editing) { LibraryEditor(model: model, observer: observer, row: $0) }
        .confirmationDialog("Delete this saved item?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { row in
            Button("Delete " + row.item.name, role: .destructive) {
                Task { await model.reviseSaved(at: row.id, expected: row.item, replacement: nil) }
            }
        }
    }
}

private struct LibraryEditor: View {
    @ObservedObject var model: ProofModel
    @ObservedObject var observer: LocationObserver
    let row: LibraryRow?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var aliases: String
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var error: String?

    init(model: ProofModel, observer: LocationObserver, row: LibraryRow? = nil) {
        self.model = model
        self.observer = observer
        self.row = row
        _name = State(initialValue: row?.item.name ?? "")
        _aliases = State(initialValue: row?.item.aliases.joined(separator: "\n") ?? "")
    }

    private var point: Coordinate? {
        guard let lat = Double(latitude), let lng = Double(longitude) else { return nil }
        let value = Coordinate(lat: lat, lng: lng)
        return value.isValid ? value : nil
    }
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var names: [String] { aliases.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name).accessibilityIdentifier("saved-place-name").voiceInput($name, field: "place name")
                TextField("Aliases, one per line", text: $aliases, axis: .vertical).lineLimit(2...5)
                    .accessibilityIdentifier("saved-place-aliases")
                    .voiceInput($aliases, field: "new alias", input: .alias)
                if row == nil {
                    Section("Coordinates") {
                        TextField("Latitude", text: $latitude).keyboardType(.numbersAndPunctuation)
                        TextField("Longitude", text: $longitude).keyboardType(.numbersAndPunctuation)
                        if let fix = observer.lastReal {
                            Button("Use last real location") {
                                latitude = String(fix.coordinate.latitude)
                                longitude = String(fix.coordinate.longitude)
                            }
                        }
                        if model.running, let sent = model.sent {
                            Button("Use current playback position") {
                                latitude = String(sent.lat)
                                longitude = String(sent.lng)
                            }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(row == nil ? "Add place" : "Edit details")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            let saved: Bool
                            if let row {
                                var updated = row.item
                                updated.name = cleanName
                                updated.aliases = names
                                if updated.kind == .place && updated.destName == row.item.name { updated.destName = cleanName }
                                saved = await model.reviseSaved(at: row.id, expected: row.item, replacement: updated)
                            } else if let point {
                                saved = await model.saveScenario(SavedScenario(id: UUID().uuidString, name: cleanName, kind: .place,
                                    createdAt: Int64(Date().timeIntervalSince1970 * 1000), dest: point, destName: cleanName, aliases: names))
                            } else { return }
                            if saved { dismiss() } else { error = model.status }
                        }
                    }.disabled(cleanName.isEmpty || cleanName.utf16.count > 160 || names.count > 12 || names.contains(where: { $0.utf16.count > 80 }) || (row == nil && point == nil) || model.libraryBusy)
                }
            }
        }
    }
}
