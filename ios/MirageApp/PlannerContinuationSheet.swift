import MapKit
import SwiftUI
import MirageCore

@MainActor
struct PlannerContinuationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: ProofModel
    let planner: SavedStopPlanner
    let lastReal: Coordinate?
    @StateObject private var search = SavedStopPlanner()
    @State private var placement: ContinuationPlacement
    @State private var mode: TravelMode
    @State private var source: ContinuationSource?
    @State private var filter = ""
    @State private var selectingPlace = false
    @State private var selectingHike = false
    @State private var selectingPin = false
    @State private var showPinAfterSearch = false
    @State private var connect = true
    @State private var keepRemaining = true
    @State private var firstIndex = 0
    @State private var single = false
    @State private var message: String?
    @State private var preview: Review?
    @State private var job: Task<Void, Never>?
    @State private var generation = UUID()

    init(model: ProofModel, planner: SavedStopPlanner, lastReal: Coordinate?, placement: ContinuationPlacement) {
        self.model = model; self.planner = planner; self.lastReal = lastReal
        _placement = State(initialValue: placement); _mode = State(initialValue: planner.mode)
    }

    private struct Review {
        let session: UUID
        let revision: UInt64
        let boundary: Int
        let anchor: Coordinate
        let legs: [ItineraryLeg]
        let added: Int
        let created: Date
        let scale: Double
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Add stops", selection: $placement) {
                        ForEach(ContinuationPlacement.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if placement == .now {
                        Toggle("Keep remaining stops", isOn: $keepRemaining)
                        if model.canPause && !model.paused {
                            Button("Pause at current position") { model.pauseOrResume(); invalidate() }
                            Text("Pause to plan from a fixed position. Resume with the playback control when ready.").font(.footnote)
                        }
                    }
                }
                if let source {
                    Section(source.title) {
                        if source.rows.count > 1 {
                            Picker("Start with stop", selection: $firstIndex) {
                                ForEach(source.rows.indices, id: \.self) { index in Text(source.rows[index].name).tag(index) }
                            }
                            Toggle("Use only this stop", isOn: $single)
                        }
                        if firstIndex == 0 && source.fixedOrigin != nil {
                            Toggle("Connect to " + source.originName, isOn: $connect)
                        } else if source.adaptedStart {
                            Text("The saved current-location start adapts to the insertion point.").font(.footnote)
                        }
                        Button("Choose another destination") { self.source = nil; invalidate() }
                    }
                    if let preview { reviewSection(preview) }
                    else {
                        Section {
                            Button("Preview continuation") { prepare(source) }
                                .disabled(job != nil || (placement == .now && model.canPause && !model.paused))
                            if job != nil { ProgressView("Preparing route…") }
                        }
                    }
                } else { sourceSection }
                if let message { Section { Text(message).foregroundStyle(.secondary) } }
            }
            .navigationTitle("Continue trip").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .onChange(of: placement) { _,_ in invalidate() }
        .onChange(of: connect) { _,_ in invalidate() }
        .onChange(of: keepRemaining) { _,_ in invalidate() }
        .onChange(of: firstIndex) { _,_ in invalidate() }
        .onChange(of: single) { _,_ in invalidate() }
        .onDisappear { job?.cancel(); search.cancelSearch() }
        .sheet(isPresented: $selectingPlace, onDismiss: {
            search.cancelSearch()
            if showPinAfterSearch { showPinAfterSearch = false; selectingPin = true }
        }) {
            PlannerPlacePicker(planner: search, library: model.saved, fieldTitle: "Choose a place", locationTitle: "Last real location",
                onSelect: { item in selectingPlace = false; choose(item) },
                onPin: { showPinAfterSearch = true; selectingPlace = false },
                onLocation: {
                    selectingPlace = false
                    if let lastReal { choose(StopChoice(name: "Last real location", point: lastReal)) }
                    else { message = "No real location was captured before playback." }
                })
        }
        .sheet(isPresented: $selectingHike) {
            if let anchor {
                HikingSheet(origin: anchor, location: model.liveCoordinate, simulated: true) { stops in
                    selectingHike = false
                    if let hike = ContinuationSource(hike: stops) { select(hike) }
                }
            }
        }
        .sheet(isPresented: $selectingPin) {
            ContinuationPin(anchor: model.liveCoordinate ?? model.endOfItinerary) { point in
                selectingPin = false; choose(StopChoice(name: "Map pin", point: point))
            }
        }
    }

    @ViewBuilder private var sourceSection: some View {
        Section {
            Picker("Travel mode for a place", selection: $mode) {
                ForEach(TravelMode.allCases, id: \.self) { Text($0.plannerTitle).tag($0) }
            }
            Button("Search for a place or coordinates") { search.mode = mode; selectingPlace = true }
            Button("Choose a map pin") { selectingPin = true }
            Button("Add a hike") { selectingHike = true }.disabled(anchor == nil)
        }
        Section("Saved places, routes and itineraries") {
            TextField("Filter saved items", text: $filter).autocorrectionDisabled()
            let items = model.saved.filter { item in filter.isEmpty || ([item.name, item.destName, item.destAddress] + item.aliases).contains { $0.localizedCaseInsensitiveContains(filter) } }
            if items.isEmpty { Text("No matching saved items").foregroundStyle(.secondary) }
            ForEach(items, id: \.id) { item in
                Button {
                    guard let value = ContinuationSource(saved: item, activeMode: mode) else {
                        message = "This saved item has no usable destination."; return
                    }
                    select(value)
                } label: {
                    VStack(alignment: .leading) {
                        Text(item.name)
                        Text(item.kind == .place ? "Place" : item.kind == .route ? "Route" : "\(item.stops.count)-stop itinerary")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private func reviewSection(_ review: Review) -> some View {
        Section("Review continuation") {
            Map {
                ForEach(Array(review.legs.enumerated()), id: \.offset) { index, leg in
                    MapPolyline(coordinates: leg.points.map(\.plannerLocation))
                        .stroke(index < review.added ? Color.blue : Color.secondary, lineWidth: 4)
                }
                Marker("Insert here", coordinate: review.anchor.plannerLocation)
            }.frame(height: 190).listRowInsets(EdgeInsets())
            ForEach(Array(review.legs.enumerated()), id: \.offset) { index, leg in
                VStack(alignment: .leading) {
                    Text("\(index + 1). " + leg.name)
                    let duration = Duration.seconds(leg.travelSeconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
                    let stay = leg.stayUntilLeave ? "stay until I leave" : leg.dwellSeconds > 0 ? "\(Int((leg.dwellSeconds / 60).rounded())) min stay" : "no stay"
                    Text([index < review.added ? "Added" : "Retained", leg.mode?.plannerTitle ?? "Travel", duration, stay].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Apply continuation") { apply(review) }.buttonStyle(.borderedProminent)
        }
    }

    private func choose(_ item: StopChoice) {
        var value = item
        value.stop.mode = mode; value.stop.avgMph = mode.plannerSpeed
        select(ContinuationSource(choice: value))
    }

    private func select(_ value: ContinuationSource) {
        invalidate(); firstIndex = 0; single = false; connect = true; source = value
    }

    private func invalidate() {
        job?.cancel(); job = nil; generation = UUID(); preview = nil; message = nil
    }

    private var anchor: Coordinate? {
        switch placement {
        case .now: return model.liveCoordinate
        case .end: return model.endOfItinerary
        case .afterCurrent:
            guard let index = model.liveEditBoundary, model.activeItineraryLegs.indices.contains(index) else { return nil }
            return model.activeItineraryLegs[index].endPoint
        }
    }

    private func prepare(_ source: ContinuationSource) {
        invalidate()
        guard model.canEditLiveItinerary, let session = model.liveItineraryID, let boundary = model.liveEditBoundary,
              let anchor, placement != .now || model.paused || !model.canPause else {
            message = "The active position is unavailable. Close this sheet and check playback."; return
        }
        let revision = model.livePlanRevision, legs = model.activeItineraryLegs, token = generation
        let scale = model.liveScale
        var departure = model.liveNextDeparture
        let future = Array(legs.dropFirst(boundary + 1))
        let retained: [ItineraryLeg]
        switch placement {
        case .now:
            retained = keepRemaining ? Array(legs.dropFirst(model.canSkipTravel ? boundary : boundary + 1)) : []
            departure = Date()
        case .afterCurrent: retained = future
        case .end:
            retained = []
            for leg in future {
                departure = leg.stayUntilLeave ? nil : departure?.addingTimeInterval((leg.travelSeconds + leg.dwellSeconds) / scale)
            }
        }
        job = Task {
            defer { if generation == token { job = nil } }
            do {
                let block = try source.block(from: anchor, first: firstIndex, single: single, connect: connect)
                let prefixCount = placement == .end ? legs.count : placement == .afterCurrent ? boundary + 1 : 0
                guard prefixCount + block.count + retained.count <= 100 else {
                    throw ContinuationBuildError("The edited itinerary would exceed 100 stops.")
                }
                let result = try await buildContinuation(planner: planner, from: anchor, additions: block,
                    remaining: retained, departure: departure, scale: scale)
                try Task.checkCancellation()
                guard generation == token else { return }
                let review = Review(session: session, revision: revision, boundary: boundary, anchor: anchor,
                    legs: result, added: block.count, created: Date(), scale: scale)
                guard current(review) else { throw PlannerIssue.edited }
                preview = review
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                message = error.localizedDescription
            }
        }
    }

    private func current(_ review: Review) -> Bool {
        guard model.canEditLiveItinerary, model.liveItineraryID == review.session, model.livePlanRevision == review.revision,
              anchor == review.anchor, placement == .end || model.liveEditBoundary == review.boundary else { return false }
        if review.legs.contains(where: { $0.mode == .transit }) {
            guard model.liveScale == review.scale, Date().timeIntervalSince(review.created) < 60 else { return false }
        }
        return true
    }

    private func apply(_ review: Review) {
        guard current(review) else { invalidate(); message = "Playback changed. Preview the updated route before applying."; return }
        switch placement {
        case .now: model.replaceItinerary(review.legs)
        case .afterCurrent: model.updateUpcomingItinerary(review.legs, after: review.boundary, revision: review.revision)
        case .end: model.appendItinerary(review.legs)
        }
        guard model.livePlanRevision != review.revision else { invalidate(); message = model.status; return }
        if let savedID = source?.savedID, let index = model.saved.firstIndex(where: { $0.id == savedID }) {
            let original = model.saved[index]
            var used = original
            used.lastUsedAt = Int64(Date().timeIntervalSince1970 * 1000)
            Task { await model.reviseSaved(at: index, expected: original, replacement: used) }
        }
        dismiss()
    }
}

private struct ContinuationPin: View {
    @Environment(\.dismiss) private var dismiss
    let anchor: Coordinate?
    let choose: (Coordinate) -> Void
    @State private var camera: MapCameraPosition = .automatic
    var body: some View {
        NavigationStack {
            MapReader { reader in
                Map(position: $camera) { if let anchor { Marker("Trip position", coordinate: anchor.plannerLocation) } }
                    .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                        if let point = reader.convert(tap.location, from: .local) {
                            choose(Coordinate(lat: point.latitude, lng: point.longitude))
                        }
                    })
            }
            .navigationTitle("Tap a destination").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear {
                if let anchor { camera = .region(MKCoordinateRegion(center: anchor.plannerLocation,
                    latitudinalMeters: 3000, longitudinalMeters: 3000)) }
            }
        }
    }
}
