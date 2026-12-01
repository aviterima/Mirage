import SwiftUI
import MapKit
import MirageCore
import UniformTypeIdentifiers

@main
struct MirageApp: App {
    @StateObject private var model = ProofModel()
    @StateObject private var observer = LocationObserver()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MirageRootView(model: model, observer: observer)
                .task {
                    InteractionReport.shared.event(.session, .open)
                    model.attachObserver(observer)
                    observer.onObservation = { value in Task { await model.observe(value) } }
                    model.receiveUSBSetup()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { Task { await model.backgrounded() } }
                    if phase == .active { model.receiveUSBSetup() }
                }
        }
    }
}

struct MirageRootView: View {
    @ObservedObject var model: ProofModel
    @ObservedObject var observer: LocationObserver
    private enum Tab: Hashable { case map, saved, recordings, setup }
    @State private var tab: Tab = .map
    private enum ImportKind { case library, pairing }
    @State private var importKind: ImportKind = .library
    @State private var importingFile = false
    @State private var exporting = false
    @State private var exportDocument: BackupDocument?
    @State private var confirmImport = false
    @State private var pendingBackup: URL?
    @State private var showingMap = true
    @State private var mapPosition: MapCameraPosition = .automatic

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                SavedStopPlannerView(model: model, observer: observer, openSetup: { tab = .setup })
            }.tabItem { Label("Map", systemImage: "map") }.tag(Tab.map)
            NavigationStack {
                SavedLibraryView(model: model, observer: observer, openPlan: { selection in
                    model.plannerSelection = selection
                    tab = .map
                }, importBackup: { importKind = .library; importingFile = true }, exportBackup: {
                    Task {
                        if let data = await model.exportBackup() {
                            exportDocument = BackupDocument(data: data)
                            exporting = true
                        }
                    }
                }).navigationTitle("Saved")
            }.tabItem { Label("Saved", systemImage: "bookmark") }.tag(Tab.saved)
            NavigationStack {
                JourneyRecordingsView(model: model, observer: observer).navigationTitle("Recordings")
            }.tabItem { Label("Recordings", systemImage: "record.circle") }.tag(Tab.recordings)
            NavigationStack { setup.navigationTitle("Setup") }
                .tabItem { Label("Setup", systemImage: "gearshape") }.tag(Tab.setup)
        }
        .onChange(of: tab) { _, _ in InteractionReport.shared.event(.screen, .open) }
        .onChange(of: model.running) { _, active in InteractionReport.shared.event(.output, active ? .active : .stop) }
        .onChange(of: model.recoveryNeeded) { _, needed in InteractionReport.shared.event(.recovery, needed ? .interrupted : .ready) }
        .tint(.teal)
        .fileImporter(isPresented: $importingFile, allowedContentTypes: importKind == .library ? [.json] : [.propertyList, .data]) { result in
            guard case .success(let url) = result else { return }
            switch importKind {
            case .library:
                pendingBackup = url
                confirmImport = true
            case .pairing:
                model.importPairing(from: url)
            }
        }
        .confirmationDialog("Replace the saved library with this backup?", isPresented: $confirmImport, titleVisibility: .visible) {
            Button("Replace saved library") {
                if let url = pendingBackup { Task { await model.importBackup(from: url) } }
                pendingBackup = nil
            }
            Button("Cancel", role: .cancel) { pendingBackup = nil }
        } message: { Text("The entire file is validated before replacing any saved places or plans. Playback will not start.") }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .json,
                      defaultFilename: "mirage-backup") { result in
            if case .failure = result { model.status = "Backup export did not complete" }
        }
    }

    private var proof: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Location output", systemImage: "wrench.and.screwdriver")
                        .font(.headline)
                    Text("Compare sent coordinates with the location reported by this iPhone.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text(model.mode == .preview ? "PREVIEW ONLY · does not change iPhone location" :
                         (model.deviceMethod == .direct ? "DIRECT IPHONE OUTPUT · experimental" : "IPHONE OUTPUT · configured tunnel"))
                        .font(.caption.bold()).accessibilityIdentifier("output-mode-banner")
                }
                .padding().frame(maxWidth: .infinity, alignment: .leading)
                .background(.teal.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))

                Picker("Output", selection: $model.mode) {
                    ForEach(ProofModel.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).disabled(!model.canChangeSetup)
                    .onChange(of: model.mode) { _, _ in model.outputModeChanged() }

                Text(model.status).font(.callout).accessibilityIdentifier("output-status")
                    .frame(maxWidth: .infinity, alignment: .leading)
                if model.recoveryNeeded {
                    Label("Real-location recovery is not yet verified", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.headline)
                }

                HStack {
                    Button(model.connected ? "Connected" : "Connect") { Task { await model.connect() } }
                        .buttonStyle(.borderedProminent).disabled(model.busy || model.running || model.connected)
                        .accessibilityIdentifier("connect-output")
                    Button("Stop / Clear") { Task {
                        await model.stop()
                    } }
                        .buttonStyle(.bordered).disabled(!model.canStop)
                        .accessibilityIdentifier("stop-output")
                    if model.busy { ProgressView().accessibilityLabel("Output operation in progress") }
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Test point").font(.title3.bold())
                    coordinateField("Latitude", value: $model.latitude, id: "latitude")
                    coordinateField("Longitude", value: $model.longitude, id: "longitude")
                    if model.coordinate == nil { Text("Enter latitude −90…90 and longitude −180…180.").foregroundStyle(.red) }
                    Button("Use last verified real location") {
                        if let fix = observer.lastReal { model.use(Coordinate(lat: fix.coordinate.latitude, lng: fix.coordinate.longitude)) }
                    }.disabled(observer.lastReal == nil || model.running || model.busy)
                    Button("Set test point") { Task { await model.setPoint() } }
                        .buttonStyle(.borderedProminent).disabled(!model.canRun || model.running)
                        .accessibilityIdentifier("set-test-point")
                    if let hint = testPointHint {
                        Text(hint).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("test-point-next-step")
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Route playback").font(.title3.bold())
                    Text(model.playbackStatus).font(.subheadline.bold()).accessibilityIdentifier("playback-status")
                    if model.running { ProgressView(value: model.playbackProgress).accessibilityLabel("Route progress") }
                    Text("Synthetic routes are test geometry, not road directions. Arrival holds the endpoint until Stop.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Duration in seconds", text: $model.duration)
                        .textFieldStyle(.roundedBorder).keyboardType(.numberPad).disabled(model.running)
                        .accessibilityLabel("Route duration in seconds")
                    Button("Play synthetic route") { Task { await model.playSynthetic() } }
                        .buttonStyle(.borderedProminent).disabled(!model.canRun || model.running)
                        .accessibilityIdentifier("play-synthetic-route")
                    if model.hasLoadedGeometry {
                        Text(model.routeName).font(.subheadline)
                        Button("Play loaded geometry") { Task { await model.playLoadedRoute() } }
                            .disabled(!model.canRun || model.running)
                            .accessibilityIdentifier("play-loaded-geometry")
                    }
                    HStack {
                        Button(model.paused ? "Resume" : "Pause") { model.pauseOrResume() }
                            .disabled(!model.running || !model.canPause || model.busy || model.stopping).accessibilityIdentifier("pause-resume")
                        Button("Hold here") { model.hold() }.disabled(!model.running || model.busy || model.stopping)
                    }.buttonStyle(.bordered)
                }

                DisclosureGroup("Map and output observations", isExpanded: $showingMap) {
                    map.frame(height: 250).clipShape(RoundedRectangle(cornerRadius: 12))
                    Button(model.mode == .preview ? "Zoom to preview position" : "Zoom to sent coordinate") {
                        guard model.running, let point = model.sent, point.isValid else { return }
                        mapPosition = .region(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: point.lat, longitude: point.lng),
                                                               span: MKCoordinateSpan(latitudeDelta: 0.005, longitudeDelta: 0.005)))
                    }.buttonStyle(.bordered).disabled(!model.running || model.sent == nil)
                        .accessibilityIdentifier("zoom-emulated-location")
                    Button("Fit planned route") { mapPosition = .automatic }.buttonStyle(.bordered)
                    coordinateRow("Planned", point: model.planned)
                    coordinateRow(model.mode == .preview ? "Preview position" : "Transport sent", point: model.sent)
                    coordinateRow("Core Location", point: observer.latest.map { Coordinate(lat: $0.coordinate.latitude, lng: $0.coordinate.longitude) })
                    Text(observer.status).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    if let fix = observer.latest {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Observed at \(fix.timestamp.formatted(date: .omitted, time: .standard))")
                            Text("Accuracy: \(fix.horizontalAccuracy, specifier: "%.1f") m")
                            Text(fix.speed >= 0 ? String(format: "Observed speed: %.2f m/s", fix.speed) : "Observed speed: unavailable")
                            Text(fix.course >= 0 ? String(format: "Observed course: %.1f°", fix.course) : "Observed course: unavailable")
                            Text(fix.verticalAccuracy >= 0 ? String(format: "Observed altitude: %.1f m", fix.altitude) : "Observed altitude: unavailable")
                            if let interval = observer.sampleInterval { Text("Sample interval: \(interval, specifier: "%.2f") s") }
                        }.font(.caption.monospacedDigit()).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button("Observe iPhone location") { observer.request() }.buttonStyle(.bordered)
                    Text("“Transport sent” means the developer service returned a reply. Compare the Core Location reading above, then open Google Maps to see which location it uses.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.connected && !model.running {
                    Button("Clear connection and change output") { Task {
                        await model.resetConnection()
                    } }
                        .disabled(model.busy)
                }
            }.padding()
        }.scrollDismissesKeyboard(.interactively)
    }

    private var map: some View {
        Map(position: $mapPosition) {
            if model.route.count >= 2 {
                MapPolyline(coordinates: model.route.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lng) })
                    .stroke(.teal, lineWidth: 4)
            }
            if let point = model.planned ?? model.coordinate {
                Marker("Planned", coordinate: CLLocationCoordinate2D(latitude: point.lat, longitude: point.lng)).tint(.teal)
            }
            if let point = model.sent, model.running {
                Marker(model.mode == .preview ? "Preview position" : "Emulated location sent",
                       coordinate: CLLocationCoordinate2D(latitude: point.lat, longitude: point.lng)).tint(.blue)
            }
            if let location = observer.latest {
                Marker("Observed", coordinate: location.coordinate).tint(.orange)
            }
        }.accessibilityLabel("Planned route and separately observed location")
    }

    private var testPointHint: String? {
        guard !model.canRun, model.coordinate != nil, !model.busy, !model.stopping else { return nil }
        if model.running { return "Stop the current playback to set another test point." }
        if model.recoveryNeeded { return "Use Stop / Clear and verify a fresh real location first." }
        if model.recordings.realActive { return "Stop and save the real journey in Recordings first." }
        guard !model.connected else { return nil }
        if model.mode == .device {
            guard DeviceTransport.isAvailable else { return "Select Preview only and tap Connect to test the map in this build." }
            if !model.pairingImported { return "In Setup, tap Check USB setup after preparing this iPhone on the Mac. Then tap Connect." }
        }
        return "Tap Connect above to enable Set test point."
    }

    private var setup: some View {
        Form {
            Section("Location output") {
                Picker("Send locations to", selection: $model.mode) {
                    ForEach(ProofModel.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.disabled(!model.canChangeSetup)
                    .onChange(of: model.mode) { _, _ in model.outputModeChanged() }
                if model.recoveryNeeded {
                    Text("Reconnect and use Stop / Clear to restore the iPhone’s location.")
                        .foregroundStyle(.orange)
                }
                NavigationLink("Output diagnostics") {
                    proof.navigationTitle("Output diagnostics").navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItemGroup(placement: .keyboard) {
                                Spacer()
                                Button("Done") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
                            }
                        }
                }.accessibilityIdentifier("output-diagnostics")
            }
            Section("Pair this iPhone") {
                LabeledContent("Pairing file", value: model.pairingImported ? "Imported" : "Needed")
                Button("Check USB setup") { model.receiveUSBSetup(showResultIfAbsent: true) }
                    .disabled(!model.canEditDeviceSetup)
                Button(model.pairingImported ? "Replace Remote Pairing file…" : "Import Remote Pairing file…") { importKind = .pairing; importingFile = true }
                    .disabled(!model.canEditDeviceSetup)
                Text(model.status).font(.footnote)
            }
            Section("Device connection") {
                Picker("Connection method", selection: $model.deviceMethod) {
                    ForEach(ProofModel.DeviceConnectionMethod.allCases, id: \.self) { method in Text(method.rawValue).tag(method) }
                }.disabled(!model.canEditDeviceSetup)
                    .onChange(of: model.deviceMethod) { _, method in
                        model.setupChanged()
                        model.setupNotice = method == .direct ? "Direct output is unverified on this iPhone." :
                            "Use the numeric endpoint supplied by your configured tunnel."
                    }
                if model.deviceMethod == .direct {
                    Text("Mirage looks for this iPhone’s paired developer service over Wi-Fi. Direct location output is experimental and has not been verified on this iPhone.")
                        .font(.footnote)
                } else {
                    PhoneServiceDiscoveryButton(model: model)
                    DisclosureGroup("Connection settings") {
                        TextField("Remote Pairing endpoint host", text: $model.host).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .disabled(!model.canEditDeviceSetup).onChange(of: model.host) { _, _ in model.setupChanged() }
                        TextField("Remote Pairing service port", text: $model.port).keyboardType(.numberPad).disabled(!model.canEditDeviceSetup)
                            .onChange(of: model.port) { _, _ in model.setupChanged() }
                    }
                }
                Text(model.setupNotice).font(.caption)
                HStack {
                    Button(model.connected ? "Connected" : "Connect") { Task { await model.connect() } }
                        .disabled(model.busy || model.running || model.connected)
                    Spacer()
                    Button("Stop / Clear") {
                        Task {
                            await model.stop()
                        }
                    }.disabled(!model.canStop)
                }.buttonStyle(.bordered)
            }
            TransitSettings()
            Section("About") {
                NavigationLink("CarPlay connection") { CarConnectionView() }
                NavigationLink("Interaction log") { InteractionReportView() }
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown")
                LabeledContent("Device output", value: DeviceTransport.isAvailable ? "Included" : "Preview build")
            }
        }
    }

    private func coordinateField(_ title: String, value: Binding<String>, id: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption)
            HStack {
                TextField(title, text: value).textFieldStyle(.roundedBorder)
                    .keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(model.running || model.busy).accessibilityIdentifier(id)
                Button { value.wrappedValue = "" } label: { Image(systemName: "xmark.circle.fill").frame(minWidth: 44, minHeight: 44) }
                    .accessibilityLabel("Clear \(title.lowercased())").disabled(model.running || model.busy)
            }
        }
    }

    private func coordinateRow(_ title: String, point: Coordinate?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.bold())
            Text(point.map { String(format: "%.6f, %.6f", $0.lat, $0.lng) } ?? "No observation")
                .font(.caption.monospacedDigit()).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
    }
}
