import SwiftUI
import MapKit
import MirageCore

@MainActor
struct SavedStopPlannerView: View {
    @ObservedObject var model: ProofModel
    @ObservedObject var observer: LocationObserver
    var openSetup: () -> Void = {}
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @StateObject private var planner = SavedStopPlanner()
    @State private var camera: MapCameraPosition = .automatic
    @Namespace private var mapSpace
    @State private var visibleMapCenter: CLLocationCoordinate2D?
    @State private var pinFor: PlannerField?
    @State private var pinNotice: String?
    private struct PendingPinMove {
        let stopID: String
        let revision: Int
        let point: Coordinate
    }
    @State private var pendingPinMove: PendingPinMove?
    @State private var editing: StopChoice?
    @State private var confirmReset = false
    @State private var naming = false
    @State private var name = ""
    @State private var showHiking = false
    @State private var showSchedule = false
    @State private var mapOnly = false
    @State private var liveControlsExpanded = false
    @State private var applying = false
    @State private var pendingFix: PlannerField?
    @State private var requestID = UUID()
    @State private var fixRevision = 0
    @State private var savingLive = false
    @State private var replaceOriginal: SavedScenario?
    @State private var activeSave: SavedScenario?
    @State private var activeSaveSession: UUID?
    @State private var showReorder = false
    @State private var upcomingEdit: UpcomingStopEdit?
    @State private var orderProposal: StopOrderProposal?

    @State private var notice: String?
    @State private var confirmKind: ScenarioKind?
    @State private var continuation: ContinuationPlacement?
    @State private var pendingJoin: ContinuationSource?
    @State private var joinRevision = 0

    var body: some View {
        draftConfirmations
        .onAppear {
            if let directory = try? PrivateFiles.directory() {
                planner.enableDraftPersistence(at: directory.appendingPathComponent("planner-draft-v1.json"))
            }
            loadSelection()
        }
        .onDisappear { planner.flushDraft() }
        .onChange(of: model.running) { _, _ in
            if pinFor != nil { endPin() }
            pendingPinMove = nil
            liveControlsExpanded = false
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { planner.flushDraft() } }
        .onChange(of: model.plannerSelection) { _, _ in loadSelection() }
        .onChange(of: observer.lastReal?.timestamp) { _, _ in
            guard let pendingFix, planner.revision == fixRevision, let fix = observer.lastReal, abs(fix.timestamp.timeIntervalSinceNow) < 30 else { return }
            useFix(fix, for: pendingFix)
        }
        .onChange(of: planner.revision) { _, _ in
            pendingPinMove = nil
            camera = .automatic
        }
    }

    private var plannerScreen: some View {
        Group {
            if model.running { liveLayout }
            else { planningLayout }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Mirage").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !model.running && pinFor == nil {
                    Button(mapOnly ? "Edit plan" : "Map") { mapOnly.toggle() }.accessibilityIdentifier("toggle-planner-map")
                }
            }
        }
    }

    private var destinationSheets: some View {
        plannerScreen
        .sheet(item: $planner.picking, onDismiss: {
            if planner.picking == nil { planner.query = ""; planner.cancelSearch() }
        }) { field in
            PlannerPlacePicker(planner: planner, library: model.saved, fieldTitle: fieldName(field),
                locationTitle: model.running ? "Last real location" : "Current location",
                onSelect: { choose($0, for: field) },
                onPin: { planner.picking = nil; beginPin(field) },
                onLocation: { planner.picking = nil; requestLocation(for: field) })
        }
        .sheet(isPresented: $showSchedule) {
            TripForecastView(planner: planner, model: model, live: model.running)
        }
    }

    private var liveEditingSheets: some View {
        destinationSheets
        .sheet(item: $orderProposal) { proposal in orderReview(proposal) }
        .sheet(item: $continuation) { placement in
            PlannerContinuationSheet(model: model, planner: planner, lastReal: lastReal, placement: placement)
        }
        .sheet(item: $upcomingEdit) { snapshot in
            PlannerUpcomingStops(planner: planner, model: model, snapshot: snapshot)
        }
    }

    private var draftEditingSheets: some View {
        liveEditingSheets
        .sheet(isPresented: $showReorder) {
            NavigationStack {
                List {
                    ForEach(planner.stops) { item in Text(item.name) }
                        .onMove { planner.reorder(from: $0, to: $1) }
                }.environment(\.editMode, .constant(.active))
                    .navigationTitle("Reorder stops")
                    .toolbar { Button("Done") { showReorder = false } }
            }
        }
        .sheet(item: $editing) { choice in
            PlannerStopEditor(choice: choice) { updated in planner.update(updated); editing = nil }
        }
        .sheet(isPresented: $showHiking) {
            if let origin = planner.stops.last?.point {
                HikingSheet(origin: origin, location: model.running ? model.liveCoordinate ?? model.planned : lastReal, simulated: model.running) { stops in
                    planner.addHike(stops); showHiking = false
                }
            }
        }
        .sheet(isPresented: $naming) {
            VoiceNameSheet(title: "Save to library", label: "Name", identifier: "plan-name", saveLabel: "Save", name: $name) {
                await save()
            }
        }
    }

    private var savedItemConfirmations: some View {
        draftEditingSheets
        .confirmationDialog("Replace the saved original?", isPresented: Binding(
            get: { replaceOriginal != nil }, set: { if !$0 { replaceOriginal = nil } }), presenting: replaceOriginal) { original in
            Button("Replace " + original.name, role: .destructive) {
                Task { await save(replacing: original) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Connect these routes?", isPresented: Binding(
            get: { pendingJoin != nil }, set: { if !$0 { pendingJoin = nil } }), presenting: pendingJoin) { source in
            Button("Connect to " + source.originName) { applyJoin(source, connect: true) }
            Button("Route directly to first destination") { applyJoin(source, connect: false) }
            Button("Cancel", role: .cancel) {}
        } message: { source in Text("The current plan ends away from " + source.originName + ". Choose how to reach the saved route.") }
    }

    private var draftConfirmations: some View {
        savedItemConfirmations
        .confirmationDialog("Move pin here?", isPresented: Binding(
            get: { pendingPinMove != nil }, set: { if !$0 { pendingPinMove = nil } }),
            titleVisibility: .visible, presenting: pendingPinMove) { move in
            Button("Move pin here") {
                guard planner.revision == move.revision, mapTapField == .replace(move.stopID), pinFor == nil else { return }
                placeMapPin(move.point, for: .replace(move.stopID))
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Start a new plan?", isPresented: $confirmReset) {
            Button("Clear this draft", role: .destructive) { clearDraft() }
            Button("Keep editing", role: .cancel) {}
        }
        .confirmationDialog("Change the plan type and clear this draft?", isPresented: Binding(
            get: { confirmKind != nil }, set: { if !$0 { confirmKind = nil } })) {
            Button("Change plan type", role: .destructive) {
                guard let next = confirmKind else { return }; clearDraft(); planner.kind = next; confirmKind = nil
            }
            Button("Keep editing", role: .cancel) { confirmKind = nil }
        }
    }

    private func orderReview(_ proposal: StopOrderProposal) -> some View {
        NavigationStack {
            List {
                Section("Straight-line distance") {
                    LabeledContent("Current order", value: String(format: "%.2f mi", proposal.beforeMeters / 1609.344))
                    LabeledContent("Suggested order", value: String(format: "%.2f mi", proposal.afterMeters / 1609.344))
                }
                if !proposal.improvesOrder { Text("The nearest-stop search found no shorter order.") }
                Section("Proposed sequence") {
                    ForEach(Array(proposal.stops.enumerated()), id: \.element.id) { index, item in
                        Text("\(index + 1). " + item.name)
                    }
                }
            }
            .navigationTitle("Review suggested order").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { orderProposal = nil } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        do { try planner.apply(proposal); notice = nil }
                        catch { notice = error.localizedDescription }
                        orderProposal = nil
                    }.disabled(!proposal.improvesOrder)
                }
            }
        }
    }

    private var planningLayout: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                map.frame(height: mapOnly ? 460 : 235)
                if let field = pinFor { pinInstructions(field).padding(.horizontal) }
                if let interrupted = model.recoverableTripName {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Interrupted trip", systemImage: "arrow.counterclockwise").font(.headline)
                        Text(interrupted)
                        if model.recoveryNeeded { Button("Check iPhone output", action: openSetup) }
                        HStack {
                            Button("Resume trip") { Task { await model.resumeInterruptedTrip() } }
                                .disabled(model.recoveryNeeded || model.stopping || model.busy)
                            Button("Discard saved progress", role: .destructive) { model.discardInterruptedTrip() }
                                .disabled(model.busy || model.stopping)
                        }
                    }.padding(.horizontal)
                }
                if !mapOnly { editor.padding(.horizontal) }
                if let notice { Text(notice).font(.callout).foregroundStyle(.secondary).padding(.horizontal).accessibilityIdentifier("planner-notice") }
                if !mapOnly { actions.padding(.horizontal) }
            }.padding(.bottom)
        }
    }

    /// The navigation and tab bars already reserve their safe-area space. At
    /// ordinary portrait sizes the footer takes 24%, leaving rounding headroom
    /// above the Android acceptance minimum of 75% unobstructed map height.
    private var liveLayout: some View {
        GeometryReader { viewport in
            if verticalSizeClass == .compact && viewport.size.width > viewport.size.height {
                HStack(spacing: 0) {
                    map.frame(width: viewport.size.width * (dynamicType.isAccessibilitySize ? 0.52 : 0.62))
                    VStack(spacing: 0) {
                        if liveControlsExpanded { additionalLiveControls }
                        else { Spacer(minLength: 0) }
                        liveFooter
                        if !liveControlsExpanded { Spacer(minLength: 0) }
                    }.frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    map.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if liveControlsExpanded {
                        additionalLiveControls.frame(height: viewport.size.height * (dynamicType.isAccessibilitySize ? 0.42 : 0.48))
                    }
                    liveFooter
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: viewport.size.height * 0.24)
                }
            }
        }
    }

    private var liveFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let field = pinFor { pinInstructions(field) }
            Text(model.playbackStatus).font(.headline).lineLimit(dynamicType.isAccessibilitySize ? 1 : 2)
                .accessibilityIdentifier("sequence-playback-status")
            ProgressView(value: model.playbackProgress).accessibilityLabel("Trip progress")
            HStack(spacing: 8) {
                Button { model.pauseOrResume() } label: {
                    liveActionLabel(model.paused ? "Resume" : "Pause", icon: model.paused ? "play.fill" : "pause.fill")
                }.disabled(!model.canPause)
                Button(role: .destructive) { Task { await model.stop() } } label: {
                    liveActionLabel("Stop", icon: "stop.fill")
                }.disabled(model.stopping)
                Spacer(minLength: 0)
                Button {
                    liveControlsExpanded.toggle()
                } label: {
                    liveActionLabel(liveControlsExpanded ? "Map" : "Controls", icon: liveControlsExpanded ? "map" : "slider.horizontal.3")
                }
                .accessibilityLabel(liveControlsExpanded ? "Collapse live controls" : "Expand live controls")
                .accessibilityIdentifier("toggle-live-controls")
            }.buttonStyle(.bordered)
        }.padding(.horizontal, 12).padding(.vertical, 4)
    }

    @ViewBuilder private func liveActionLabel(_ title: String, icon: String) -> some View {
        if dynamicType.isAccessibilitySize || verticalSizeClass == .compact {
            Image(systemName: icon).font(.system(size: 20, weight: .semibold))
                .frame(minWidth: 30, minHeight: 32).accessibilityLabel(title)
        } else {
            Text(title).font(.subheadline.weight(.semibold)).frame(minHeight: 32)
        }
    }

    private var additionalLiveControls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let notice { Text(notice).font(.callout).foregroundStyle(.secondary).accessibilityIdentifier("planner-notice") }
                livePanel
            }.frame(maxWidth: .infinity, alignment: .leading).padding()
        }
    }

    private func pinInstructions(_ field: PlannerField) -> some View {
        HStack {
            Text(pinNotice ?? "Tap a \(fieldName(field).lowercased()) on the map, or move the crosshair and use the map center.")
            Spacer()
            Button("Cancel") { endPin() }.accessibilityIdentifier("cancel-map-pin")
        }.font(.subheadline)
    }

    private var mapTapField: PlannerField? {
        if let field = pinFor { return field }
        guard !model.running, !applying, !planner.preparing else { return nil }
        switch planner.kind {
        case .place:
            if planner.stops.isEmpty { return .start }
            guard planner.stops.count == 1, let existing = planner.stops.first else { return nil }
            return .replace(existing.id)
        case .route:
            if planner.stops.isEmpty || planner.needsRealStart { return .start }
            return planner.stops.count == 1 ? .next : nil
        case .itinerary:
            return nil
        }
    }

    @MapContentBuilder private var mapContents: some MapContent {
        ForEach(Array(planner.archives.enumerated()), id: \.offset) { _, path in
            MapPolyline(coordinates: path.points.map(\.plannerLocation)).stroke(.teal, lineWidth: 5)
        }
        if model.running && !model.route.isEmpty {
            MapPolyline(coordinates: model.route.map(\.plannerLocation)).stroke(.blue, lineWidth: 4)
        }
        ForEach(Array(planner.stops.enumerated()), id: \.element.id) { index, item in
            Marker(item.name, systemImage: index == 0 && planner.kind != .place ? "flag.fill" : "mappin",
                   coordinate: item.point.plannerLocation)
                .tint(index == 0 && planner.kind != .place ? .green : .orange)
        }
        ForEach(planner.stops) { item in
            if let entrance = item.stop.entrance {
                Marker("Entrance · " + item.name, systemImage: "door.left.hand.open", coordinate: entrance.plannerLocation)
                    .tint(.purple)
                if entrance.plannerMeters(to: item.point) <= 150 {
                    MapPolyline(coordinates: [entrance.plannerLocation, item.point.plannerLocation])
                        .stroke(.purple, style: StrokeStyle(lineWidth: 2, dash: [4, 5]))
                }
            }
        }
        if let planned = model.planned, model.running {
            Annotation(model.mode == .preview ? "Preview position" : "Planned position", coordinate: planned.plannerLocation) {
                Image(systemName: "location.north.circle.fill").font(.title).foregroundStyle(.blue, .white)
            }
        }
    }

    private var map: some View {
        MapReader { reader in
            GeometryReader { bounds in
                Map(position: $camera) { mapContents }
                    .onMapCameraChange { visibleMapCenter = $0.camera.centerCoordinate }
                    .simultaneousGesture(pinTap(in: reader))
                    .mapControls { MapCompass(); MapScaleView() }
                    .accessibilityIdentifier("planner-map")
                    .overlay {
                        if pinFor != nil {
                            Image(systemName: "scope")
                                .font(.title).foregroundStyle(.primary)
                                .shadow(color: .white, radius: 2)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if let field = pinFor {
                            Button("Use map center") {
                                let frame = bounds.frame(in: .named(mapSpace))
                                let center = CGPoint(x: frame.midX, y: frame.midY)
                                let location = reader.convert(center, from: .named(mapSpace)) ?? visibleMapCenter
                                selectMapPin(location, for: field)
                            }
                            .buttonStyle(.borderedProminent).padding(8)
                            .accessibilityIdentifier("use-map-center")
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        HStack(spacing: 10) {
                            if let p = model.planned, model.running {
                                Button { center(p) } label: { Image(systemName: "location.north.fill") }
                                    .accessibilityLabel("Center on playback")
                            }
                            Button { camera = .automatic } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                                .accessibilityLabel("Fit plan on map")
                        }.padding(10).background(.regularMaterial, in: Capsule()).padding(8)
                    }
            }
        }
        .coordinateSpace(name: mapSpace)
        .onDisappear { visibleMapCenter = nil }
    }

    private func pinTap(in reader: MapProxy) -> some Gesture {
        let single = SpatialTapGesture(coordinateSpace: .named(mapSpace))
        let double = SpatialTapGesture(count: 2, coordinateSpace: .named(mapSpace))
        return double.exclusively(before: single).onEnded { result in
            guard case .second(let tap) = result, let field = mapTapField else { return }
            selectMapPin(reader.convert(tap.location, from: .named(mapSpace)), for: field)
        }
    }

    private func beginPin(_ field: PlannerField) {
        invalidatePending()
        pinNotice = nil
        pinFor = field
        mapOnly = true
        liveControlsExpanded = false
    }

    private func endPin() {
        pinFor = nil
        pinNotice = nil
        mapOnly = false
    }

    private func selectMapPin(_ location: CLLocationCoordinate2D?, for field: PlannerField) {
        guard let location, CLLocationCoordinate2DIsValid(location) else {
            beginPin(field)
            pinNotice = "Pan or zoom to a visible spot, then tap Use map center."
            return
        }
        let point = Coordinate(lat: location.latitude, lng: location.longitude)
        if pinFor == nil, case .replace(let id) = field {
            pendingPinMove = PendingPinMove(stopID: id, revision: planner.revision, point: point)
            return
        }
        placeMapPin(point, for: field)
    }

    private func placeMapPin(_ point: Coordinate, for field: PlannerField) {
        let address = String(format: "%.5f, %.5f", point.lat, point.lng)
        var pin = StopChoice(name: "Map pin", address: address, point: point)
        if case .replace(let id) = field, planner.kind == .place,
           let existing = planner.stops.first, existing.id == id {
            pin.stop.name = existing.name
            pin.stop.dwellMinutes = existing.dwellMinutes
            pin.stop.stayUntilLeave = existing.stop.stayUntilLeave
            pin.stop.arrivalActivity = existing.stop.arrivalActivity
        }
        choose(pin, for: field)
        endPin()
    }

    @ViewBuilder private var editor: some View {
        Picker("Plan type", selection: Binding(get: { planner.kind }, set: { kind in
            invalidatePending()
            if planner.stops.isEmpty || kind == .itinerary || (kind == .route && planner.stops.count <= 2) ||
                (kind == .place && planner.stops.count <= 1) {
                planner.kind = kind
            } else { confirmKind = kind }
        })) {
            Text("Place").tag(ScenarioKind.place); Text("Route").tag(ScenarioKind.route); Text("Itinerary").tag(ScenarioKind.itinerary)
        }.pickerStyle(.segmented).accessibilityIdentifier("plan-kind")
        if planner.kind != .place {
            HStack {
                Label("Travel mode", systemImage: "arrow.triangle.turn.up.right.diamond")
                Spacer()
                Picker("Travel mode", selection: Binding(get: { planner.mode }, set: { planner.changeMode($0) })) {
                    ForEach(TravelMode.allCases, id: \.self) { Text($0.plannerTitle).tag($0) }
                }.labelsHidden().pickerStyle(.menu).accessibilityIdentifier("planner-travel-mode")
            }
        }
        if planner.needsRealStart || planner.stops.isEmpty {
            pointInput(planner.kind == .place ? "Place" : "Start", field: .start)
        }
        ForEach(Array(planner.stops.enumerated()), id: \.element.id) { index, item in
            stopRow(item, index: index)
        }
        if planner.kind == .place, planner.stops.count == 1, let place = planner.stops.first {
            Button { beginPin(.replace(place.id)) } label: { Label("Move pin", systemImage: "mappin.and.ellipse") }
                .buttonStyle(.bordered).accessibilityIdentifier("move-place-pin")
        }
        if planner.kind != .place && !planner.stops.isEmpty && !planner.needsRealStart &&
            (planner.kind == .itinerary || planner.stops.count == 1) {
            pointInput(planner.stops.count == 1 ? "Destination" : "Next stop", field: .next)
        }
        if planner.kind != .place && !planner.stops.isEmpty {
            HStack {
                Button { showHiking = true } label: { Label("Add hiking trail", systemImage: "figure.hiking") }
                Spacer()
                if planner.stops.count > 1 {
                    if planner.kind == .itinerary {
                        Button("Reorder") { showReorder = true }
                    }
                    Button { planner.reverseStops() } label: { Label("Reverse", systemImage: "arrow.up.arrow.down") }
                }
            }.font(.subheadline)
            if planner.kind == .itinerary && planner.stops.count >= 4 {
                Button("Suggest shorter order") {
                    do { orderProposal = try planner.suggestedOrder(); notice = nil }
                    catch { notice = error.localizedDescription }
                }
            }
        }
        if planner.kind != .place {
            DisclosureGroup("Trip options") {
                Picker("Motion", selection: $planner.realism) {
                    ForEach(Realism.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }

                Toggle("Schedule departure", isOn: Binding(get: { planner.departure != nil }, set: { planner.departure = $0 ? Date().addingTimeInterval(3600) : nil }))
                if planner.departure != nil {
                    DatePicker("Departure time", selection: Binding(get: { planner.departure ?? Date() }, set: { planner.departure = $0 }))
                }
            }
        }
        if !model.running {
            VoiceTripControls { command in await handlePlannerVoice(command, planner: planner, model: model) }
        }
    }

    private func pointInput(_ title: String, field: PlannerField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Button { beginPicker(field) } label: {
                HStack { Image(systemName: "magnifyingglass"); Text("Place, address or coordinates"); Spacer() }
                    .foregroundStyle(.secondary).padding(11).background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
            }.accessibilityLabel("Choose \(title.lowercased())").accessibilityIdentifier("choose-\(field.id)")
            HStack {
                Button { requestLocation(for: field) } label: { Label(model.running ? "Last real location" : "Current location", systemImage: "location") }
                Spacer()
                Button { beginPicker(field) } label: { Label("Saved", systemImage: "bookmark") }
                Button { beginPin(field) } label: { Label("Pin", systemImage: "mappin.and.ellipse") }
                    .accessibilityIdentifier("pin-" + field.id)
            }.font(.subheadline).frame(minHeight: 44)
        }
    }

    private func stopRow(_ item: StopChoice, index: Int) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(planner.kind == .place ? "Place" : (index == 0 && !planner.needsRealStart ? "Start" : "Stop \(planner.needsRealStart ? index + 1 : index)"))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Button(item.name) { beginPicker(.replace(item.id)) }.font(.headline).multilineTextAlignment(.leading)
                if !item.address.isEmpty { Text(item.address).font(.caption).foregroundStyle(.secondary) }
                if let deadline = item.stop.arriveByMillis, index > 0 || planner.needsRealStart {
                    Text("Arrive by " + Date(timeIntervalSince1970: Double(deadline)/1000).formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if index > 0 {
                    Text("\(item.stop.mode.plannerTitle) · \(item.stop.stayUntilLeave ? "Stay until I leave" : "\(item.dwellMinutes) min stay")")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Menu {
                Button("Change place") { beginPicker(.replace(item.id)) }
                Button("Stop settings") { editing = item }
                if planner.kind == .place || index > 0 || planner.needsRealStart {
                    Button("Set entrance or parking pin") { beginPin(.entrance(item.id)) }
                    if item.stop.entrance != nil { Button("Remove entrance pin") { planner.setEntrance(nil, for: item.id) } }
                }
                Button("Move up") { planner.move(item.id, by: -1) }.disabled(index == 0)
                Button("Move down") { planner.move(item.id, by: 1) }.disabled(index == planner.stops.count - 1)
                Button("Remove", role: .destructive) { planner.remove(item.id) }
            } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                .accessibilityLabel("Options for \(item.name)")
        }.accessibilityIdentifier("planned-stop-\(index)")
    }

    @ViewBuilder private var actions: some View {
        if planner.kind != .place && planner.complete {
            Button {
                Task { do { _ = try await planner.prepare(); notice = nil; camera = .automatic; mapOnly = true }
                    catch { notice = error.localizedDescription } }
            } label: {
                if planner.preparing { ProgressView("Calculating route…") }
                else { Label(planner.archives.isEmpty ? "Calculate route" : "Show route on map", systemImage: "map") }
            }.disabled(applying || planner.preparing)
            if !planner.archives.isEmpty, let seconds = planner.forecast().totalTravel {
                let meters = planner.archives.reduce(0) { $0 + $1.distance }
                Text("\(Measurement(value: meters / 1000, unit: UnitLength.kilometers).formatted(.measurement(width: .abbreviated))) · \(Int(ceil(seconds / 60))) min travel")
                    .font(.subheadline)
            }
            Button { showSchedule = true } label: { Label("Trip schedule", systemImage: "calendar.badge.clock") }
                .accessibilityIdentifier("show-trip-schedule")
        }
        if let pendingFix { Text("Waiting for \(fieldName(pendingFix).lowercased()) location…").font(.caption) }
        HStack {
            Button(planner.savedSource == nil ? "Save" : "Save a copy") {
                savingLive = false; name = planner.name.isEmpty ? planner.sequenceName : planner.name; naming = true
            }
                .buttonStyle(.bordered).disabled(!planner.complete || model.libraryBusy || pendingFix != nil).accessibilityIdentifier("save-plan")
            Button {
                Task { await startPlan() }
            } label: { Text(model.mode == .preview ? "Start preview" : "Start on iPhone").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .disabled(!planner.complete || pendingFix != nil || planner.preparing || applying || model.busy || model.stopping)
                .accessibilityIdentifier("start-plan")
        }
        if let original = planner.savedSource {
            Button("Replace saved original…") { savingLive = false; replaceOriginal = original }
                .disabled(!planner.complete || model.libraryBusy || pendingFix != nil)
        }
        if model.mode == .device && !model.connected {
            Button("Set up iPhone output", action: openSetup).font(.subheadline)
        }
        if !planner.stops.isEmpty { Button("Start new", role: .destructive) { confirmReset = true }.font(.subheadline) }
    }

    private var liveButtonLayout: AnyLayout {
        dynamicType.isAccessibilitySize || verticalSizeClass == .compact ?
            AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 8))
    }

    @ViewBuilder private var livePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            VoiceTripControls { command in await handlePlannerVoice(command, planner: planner, model: model) }
            liveButtonLayout {
                Button("Hold here") { model.hold() }.disabled(!model.canPause)
                if model.canSkipTravel { Button("Skip leg") { model.skipTravel() } }
                if model.canLeaveStop { Button("Leave stop") { model.leaveStop() } }
            }.buttonStyle(.bordered)
            if model.isPlayingItinerary {
                Button { showSchedule = true } label: { Label("Remaining schedule", systemImage: "calendar.badge.clock") }
                    .accessibilityIdentifier("show-live-schedule")
                if model.canTuneDrive {
                    DisclosureGroup("Driving pace") {
                        Toggle("Use route estimate", isOn: Binding(get: { model.usesDriveEstimate }, set: model.useDriveEstimate))
                        if !model.usesDriveEstimate {
                            Stepper("Cruise adjustment: " + String(format: "%+.0f mph", model.driveOffsetMph),
                                    value: Binding(get: { model.driveOffsetMph }, set: model.setDriveOffset),
                                    in: -10...15, step: 1)
                            Text("Applies to the estimated speed for each road segment.").font(.caption)
                        }
                    }
                }
                DisclosureGroup("GPS signal") {
                    Picker("Quality", selection: Binding(get: { model.signalQuality }, set: { model.setSignalQuality($0) })) {
                        ForEach(PlaybackSignal.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Button(model.signalGapActive ? "Signal paused" : "Pause signal for 10 seconds") {
                        model.dropSignal(for: 10)
                    }.disabled(model.signalGapActive || !model.canEditLiveItinerary)
                }
                Picker("Playback speed", selection: Binding(get: { model.liveScale }, set: { model.setTimeScale($0) })) {
                    ForEach([1.0,2,5,10,25,50,100], id: \.self) { scale in Text("\(scale.formatted())×").tag(scale) }
                }
                liveButtonLayout {
                    Button("Add after trip") { continuation = .end }
                    Button("Reroute from here") { continuation = .now }
                    if model.canUndoItineraryEdit { Button("Undo edit") { model.undoItineraryEdit() } }
                }.disabled(applying || !model.canEditLiveItinerary)
                if model.canLeaveStop {
                    liveButtonLayout {
                        Button("Add 5 min") { model.adjustStay(by: 300) }
                        Button("Subtract 5 min") { model.adjustStay(by: -300) }
                    }
                }
                if let boundary = model.liveEditBoundary, boundary + 1 < model.activeItineraryLegs.count {
                    Button("Manage upcoming stops") {
                        guard let session = model.liveItineraryID else { return }
                        upcomingEdit = UpcomingStopEdit(planner: planner, session: session, revision: model.livePlanRevision,
                                                        legs: model.activeItineraryLegs, after: boundary)
                    }.disabled(!model.canEditLiveItinerary || applying)
                }
                Button("Save active itinerary") { savingLive = true; name = model.routeName; naming = true }
                if activeSaveSession == model.liveItineraryID, let original = activeSave {
                    Button("Replace saved active itinerary…") { savingLive = true; replaceOriginal = original }
                        .disabled(model.libraryBusy)
                }
            }
        }
    }

    private var lastReal: Coordinate? {
        observer.lastReal.map { Coordinate(lat: $0.coordinate.latitude, lng: $0.coordinate.longitude) }
    }

    private func loadSelection() {
        guard let selection = model.plannerSelection else { return }
        model.plannerSelection = nil; invalidatePending(); endPin(); notice = nil
        let item = selection.item
        let recent = observer.lastReal.flatMap { abs($0.timestamp.timeIntervalSinceNow) <= 30 || model.running ? Coordinate(lat: $0.coordinate.latitude, lng: $0.coordinate.longitude) : nil }
        do {
            switch selection.action {
            case .open: planner.load(item, real: recent)
            case .useStart, .useDestination: try planner.useEndpoint(item, asStart: selection.action == .useStart)
            case .compose:
                guard let block = ContinuationSource(saved: item, activeMode: planner.mode) else { throw PlannerIssue.incomplete }
                if let current = planner.stops.last?.point, let fixed = block.fixedOrigin, current.plannerMeters(to: fixed) > 5 {
                    joinRevision = planner.revision; pendingJoin = block
                } else { try planner.compose(block, connect: true, real: recent) }
            }
        } catch { notice = error.localizedDescription }
    }

    private func applyJoin(_ source: ContinuationSource, connect: Bool) {
        pendingJoin = nil
        do {
            guard planner.revision == joinRevision else { throw PlannerIssue.edited }
            try planner.compose(source, connect: connect, real: nil)
        } catch { notice = error.localizedDescription }
    }

    private func clearDraft() {
        invalidatePending(); pinFor = nil; notice = nil; planner.clear(); mapOnly = false; camera = .automatic
    }

    private func invalidatePending() { pendingFix = nil; requestID = UUID() }

    private func beginPicker(_ field: PlannerField) {
        invalidatePending(); pinFor = nil; notice = nil; planner.startPicker(field)
    }

    private func choose(_ item: StopChoice, for field: PlannerField) {
        invalidatePending()
        var choice = item
        if field == .next && !choice.stop.ownRoutingPreferences {
            choice.stop.mode = planner.mode; choice.stop.avgMph = planner.mode.plannerSpeed
        }
        planner.select(choice, for: field); notice = nil
    }

    private func requestLocation(for field: PlannerField) {
        invalidatePending()
        if let fix = observer.lastReal, model.running || abs(fix.timestamp.timeIntervalSinceNow) <= 30 {
            useFix(fix, for: field); return
        }
        if model.running { notice = "No real location was captured before playback."; return }
        pendingFix = field; fixRevision = planner.revision; let id = requestID; observer.request()
        Task {
            try? await Task.sleep(for: .seconds(30))
            guard requestID == id, pendingFix != nil else { return }
            invalidatePending(); notice = "Current location is unavailable. Check location permission, select a pin, or search for a place."
        }
    }

    private func useFix(_ fix: CLLocation, for field: PlannerField) {
        let point = Coordinate(lat: fix.coordinate.latitude, lng: fix.coordinate.longitude)
        var selected = StopChoice(name: model.running ? "Last real location" : "Current location", point: point)
        selected.realOrigin = !model.running && planner.kind != .place
        choose(selected, for: field); center(point)
    }

    private func center(_ point: Coordinate) {
        camera = .region(MKCoordinateRegion(center: point.plannerLocation, latitudinalMeters: 1800, longitudinalMeters: 1800))
    }

    private func fieldName(_ field: PlannerField) -> String {
        switch field { case .start: return planner.kind == .place ? "Place" : "Start"
        case .next: return planner.stops.count < 2 ? "Destination" : "Next stop"
        case .replace: return "Place"
        case .entrance: return "Entrance" }
    }

    private func save(replacing expected: SavedScenario? = nil) async {
        let title = expected?.name ?? name
        let candidate = savingLive ? planner.scenario(forActive: model.activeItineraryLegs, named: title) : planner.scenario(named: title)
        guard var item = candidate else { notice = "Choose a valid name and complete the plan."; return }
        let success: Bool
        if let expected {
            guard let index = model.saved.firstIndex(where: { $0.id == expected.id }) else {
                notice = "The original was removed. Save a copy to keep these changes."; return
            }
            let current = model.saved[index]
            var comparable = current
            comparable.lastUsedAt = expected.lastUsedAt
            guard comparable == expected else { notice = "The saved original changed. Reopen it or save a copy."; return }
            item.id = current.id; item.createdAt = current.createdAt; item.lastUsedAt = current.lastUsedAt
            item.favorite = current.favorite; item.aliases = current.aliases
            success = await model.reviseSaved(at: index, expected: current, replacement: item)
        } else {
            success = await model.saveScenario(item)
        }
        if success {
            if savingLive { activeSave = item; activeSaveSession = model.liveItineraryID }
            else { planner.markSaved(item) }
            notice = "\(item.name) saved."
        } else { notice = model.status }
    }

    private func startPlan() async {
        guard !applying, pendingFix == nil, planner.complete, let first = planner.stops.first else { return }
        applying = true; defer { applying = false }
        let revision = planner.revision
        do {
            let legs = planner.kind == .place ? [] : try await planner.prepare()
            if !model.connected { await model.connect() }
            guard revision == planner.revision else { throw PlannerIssue.edited }
            model.use(first.point)
            guard model.canRun else { notice = model.status; return }
            if planner.kind == .place { await model.setPoint() }
            else {
                await model.playItinerary(legs, name: planner.name.isEmpty ? planner.sequenceName : planner.name, departure: planner.departure)
                activeSaveSession = model.liveItineraryID; activeSave = planner.savedSource
            }
            notice = model.status
        } catch { notice = error.localizedDescription }
    }

}
