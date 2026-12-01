import CoreLocation
import MapKit
import Combine
import MirageCore

struct StopChoice: Identifiable, Equatable, Sendable {
    var id: String
    var stop: SavedStop
    var realOrigin = false
    var name: String { stop.name }
    var address: String { stop.address }
    var point: Coordinate { stop.point }
    var dwellMinutes: Int { stop.dwellMinutes }

    init(id: String = UUID().uuidString, name: String, address: String = "", point: Coordinate) {
        self.id = id
        stop = SavedStop(name: name, point: point, dwellMinutes: 0, address: address)
    }

    init(_ stop: SavedStop) { self.id = UUID().uuidString; self.stop = stop }

    init?(saved item: SavedScenario) {
        guard item.kind == .place, let point = item.dest, point.isValid else { return nil }
        self.init(SavedStop(name: item.name, point: point, dwellMinutes: item.defaultStayMinutes,
            mode: item.travelMode, avgMph: item.speeds[item.travelMode] ?? item.travelMode.plannerSpeed,
            address: item.destAddress, placeId: item.destPlaceId, arrivalActivity: item.arrivalActivity,
            entrance: item.entrance, stayUntilLeave: item.stayUntilLeave))
    }
}

enum PlannerField: Equatable, Identifiable {
    case start, next, replace(String), entrance(String)
    var id: String {
        switch self { case .start: return "start"; case .next: return "next"; case .replace(let id): return id; case .entrance(let id): return "entrance-" + id }
    }
}

extension TravelMode {
    var plannerTitle: String {
        switch self { case .drive: return "Drive"; case .bike: return "Bike"; case .walk: return "Walk"; case .fly: return "Fly"; case .transit: return "Transit" }
    }
    var plannerSpeed: Double {
        switch self { case .drive: return 45; case .bike: return 12; case .walk: return 3; case .fly: return 550; case .transit: return 20 }
    }
}

struct StopOrderProposal: Identifiable {
    let id = UUID()
    let revision: Int
    let stops: [StopChoice]
    let beforeMeters: Double
    let afterMeters: Double
    var improvesOrder: Bool { afterMeters < beforeMeters }
}

enum StopOrderIssue: LocalizedError {
    case incomplete, scheduled
    var errorDescription: String? {
        switch self {
        case .incomplete: return "Choose a start and at least three destinations to compare orders."
        case .scheduled: return "This plan has arrival targets. Reorder its stops manually or remove the targets first."
        }
    }
}

@MainActor
final class SavedStopPlanner: ObservableObject {
    typealias SearchProvider = @MainActor (String) async throws -> [StopChoice]
    typealias RouteProvider = @MainActor (Coordinate, SavedStop) async throws -> ArchivedRoute

    @Published var query = "" { didSet { if query != oldValue { cancelSearch() } } }
    @Published private(set) var remoteMatches: [StopChoice] = []
    @Published private(set) var stops: [StopChoice] = []
    @Published private(set) var searching = false
    @Published var message: String?
    @Published var picking: PlannerField?
    @Published var kind: ScenarioKind = .route { didSet { if oldValue != kind { changed() } } }
    @Published var mode: TravelMode = .drive
    @Published var name = ""
    @Published var departure: Date? { didSet { if oldValue != departure { changed() } } }
    @Published var realism: Realism = .realistic { didSet { if oldValue != realism { changed() } } }
    @Published private(set) var archives: [ArchivedRoute] = []
    @Published private(set) var preparing = false
    @Published private(set) var revision = 0
    private var generation = 0
    private var searchTask: Task<Void, Never>?
    private let searchProvider: SearchProvider?
    private let routeProvider: RouteProvider?
    private var preparedAt: Date?
    private var forecastDeparture: Date?
    @Published private(set) var forecastLegs: [TripForecast.Leg] = []
    func forecast(now: Date = Date()) -> TripForecast {
        let destinations = needsRealStart ? stops[...] : stops.dropFirst()
        let missing = destinations.dropFirst(forecastLegs.count).map { TripForecast.Leg(stop: $0.stop) }
        let base = max(departure ?? now, now)
        let start = max(base, forecastDeparture ?? base)
        return TripForecast(legs: forecastLegs + missing, departure: start)
    }
    private var original: SavedScenario?
    private var unresolvedRealStart = false
    private var originUsesReal: Bool { unresolvedRealStart || stops.first?.realOrigin == true }
    private var draftStore: PlannerDraftFile?
    private var draftUpdate: AnyCancellable?
    private var lastDraft: PlannerDraft?
    func enableDraftPersistence(at url: URL) {
        guard draftStore == nil else { return }
        let file = PlannerDraftFile(url: url)
        draftStore = file
        do {
            if let draft = try file.read() {
                kind = draft.kind
                mode = draft.mode
                name = draft.name
                departure = draft.departure
                realism = draft.realism
                original = draft.source
                unresolvedRealStart = draft.needsRealOrigin
                stops = draft.stops.map(StopChoice.init)
                if !unresolvedRealStart, !stops.isEmpty { stops[0].realOrigin = draft.originUsesReal ?? false }
                query = draft.query
                if let index = draft.editingIndex, stops.indices.contains(index) { picking = .replace(stops[index].id) }
                else if !query.isEmpty { picking = draft.editingStart ? .start : .next }
            }
        } catch { message = "The last draft could not be opened. Your saved places and plans are still available." }
        lastDraft = currentDraft
        draftUpdate = objectWillChange.debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in Task { @MainActor in self?.flushDraft() } }
    }

    private var currentDraft: PlannerDraft {
        var position: Int?
        if case .replace(let id) = picking { position = stops.firstIndex { $0.id == id } }
        return PlannerDraft(kind: kind, mode: mode, realism: realism, name: name, query: picking == nil ? "" : query,
            departure: departure, stops: stops.map(\.stop), needsRealOrigin: unresolvedRealStart, source: original,
            editingStart: picking == .start, editingIndex: position, originUsesReal: originUsesReal)
    }

    func flushDraft() {
        guard let draftStore else { return }
        let draft = currentDraft
        guard draft != lastDraft else { return }
        do { try draftStore.write(draft); lastDraft = draft }
        catch { if message != "Draft could not be saved." { message = "Draft could not be saved." } }
    }

    var savedSource: SavedScenario? { original }
    func markSaved(_ item: SavedScenario) { original = item; name = item.name }

    var needsRealStart: Bool { unresolvedRealStart }
    var complete: Bool { !unresolvedRealStart && (kind == .place ? stops.count == 1 : stops.count >= 2) }
    var sequenceName: String {
        let names = stops.prefix(3).map(\.name).joined(separator: " → ")
        return names + (stops.count > 3 ? " → …" : "")
    }

    init(searchProvider: SearchProvider? = nil, routeProvider: RouteProvider? = nil) {
        self.searchProvider = searchProvider
        self.routeProvider = routeProvider
    }

    func savedMatches(_ library: [SavedScenario]) -> [SavedScenario] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return library.filter {
            $0.kind == .place && $0.dest?.isValid == true &&
                (words.isEmpty || ([$0.name, $0.destName, $0.destAddress] + $0.aliases)
                    .joined(separator: " ").localizedCaseInsensitiveContains(words))
        }.sorted {
            if $0.favorite != $1.favorite { return $0.favorite }
            if $0.lastUsedAt != $1.lastUsedAt { return $0.lastUsedAt > $1.lastUsedAt }
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func add(_ item: SavedScenario) {
        if let choice = StopChoice(saved: item) { append(choice) }
    }

    func append(_ choice: StopChoice) {
        guard choice.point.isValid else { return }
        guard stops.count < 101 else { message = "An itinerary can contain up to 100 destinations."; return }
        var copy = choice
        copy.id = UUID().uuidString
        stops.append(copy)
        if kind == .place && stops.count > 1 { kind = .route }
        if stops.count > 2 { kind = .itinerary }
        changed()
        query = ""
        cancelSearch()
    }

    func select(_ choice: StopChoice, for field: PlannerField) {
        guard choice.point.isValid else { return }
        var new = choice
        new.id = UUID().uuidString
        switch field {
        case .start:
            if unresolvedRealStart { stops.insert(new, at: 0); unresolvedRealStart = false }
            else if stops.isEmpty { stops = [new] } else { stops[0] = new; invalidateIncoming(at: 1) }
        case .next: append(new)
        case .entrance(let id):
            setEntrance(new.point, for: id)
        case .replace(let id):
            guard let i = stops.firstIndex(where: { $0.id == id }) else { return }
            var edited = stops[i].stop
            edited.name = new.name; edited.point = new.point; edited.address = new.address
            edited.placeId = new.stop.placeId; edited.entrance = new.stop.entrance; edited.frozenRoute = nil
            edited.dwellMinutes = new.dwellMinutes; edited.stayUntilLeave = new.stop.stayUntilLeave
            edited.arrivalActivity = new.stop.arrivalActivity
            stops[i].stop = edited
            stops[i].realOrigin = i == 0 && new.realOrigin
            invalidateIncoming(at: i + 1)
        }
        query = ""; cancelSearch(); picking = nil; changed()
    }

    func startPicker(_ field: PlannerField) { query = ""; cancelSearch(); picking = field }

    func remove(_ id: String) {
        InteractionReport.shared.event(.stops, .remove)
        guard let index = stops.firstIndex(where: { $0.id == id }) else { return }
        stops.remove(at: index); invalidateIncoming(at: index); changed()
    }

    func move(_ id: String, by delta: Int) {
        InteractionReport.shared.event(.stops, .move)
        guard let i = stops.firstIndex(where: { $0.id == id }), stops.indices.contains(i + delta) else { return }
        stops.swapAt(i, i + delta)
        for j in [i, i + 1, i + delta, i + delta + 1] { invalidateIncoming(at: j) }
        changed()
    }

    func reverseStops() {
        InteractionReport.shared.event(.stops, .edit)
        guard stops.count > 1 else { return }
        let old = stops
        stops.reverse()
        // Route settings describe the incoming leg. Recalculate directions for reverse travel.
        for i in 1..<stops.count {
            stops[i].stop.mode = old[old.count - i].stop.mode
            stops[i].stop.avgMph = old[old.count - i].stop.avgMph
        }
        for i in stops.indices { invalidateIncoming(at: i) }
        changed()
    }

    func update(_ item: StopChoice) {
        guard let i = stops.firstIndex(where: { $0.id == item.id }) else { return }
        let old = stops[i]; stops[i] = item
        if old.stop.mode != item.stop.mode || old.point != item.point || old.stop.entrance != item.stop.entrance ||
            old.stop.arriveByMillis != item.stop.arriveByMillis || old.stop.routingTransitPref != item.stop.routingTransitPref { invalidateIncoming(at: i) }
        if old.point != item.point { invalidateIncoming(at: i + 1) }
        changed()
    }

    func setEntrance(_ point: Coordinate?, for id: String) {
        guard let i = stops.firstIndex(where: { $0.id == id }), point?.isValid != false else { return }
        stops[i].stop.entrance = point; invalidateIncoming(at: i); changed()
    }

    func setDwell(_ minutes: Int, at index: Int) {
        guard stops.indices.contains(index) else { return }
        stops[index].stop.dwellMinutes = min(1440, max(0, minutes)); changed()
    }

    func changeMode(_ new: TravelMode) {
        mode = new
        for i in stops.indices.dropFirst() where !stops[i].stop.ownRoutingPreferences {
            if stops[i].stop.mode != new {
                stops[i].stop.mode = new; stops[i].stop.avgMph = new.plannerSpeed; invalidateIncoming(at: i)
            }
        }
        changed()
    }

    func reorder(from offsets: IndexSet, to destination: Int) {
        guard !offsets.isEmpty, offsets.allSatisfy(stops.indices.contains), (0...stops.count).contains(destination) else { return }
        var reordered = stops
        let moving = offsets.sorted().map { stops[$0] }
        for i in offsets.sorted(by: >) { reordered.remove(at: i) }
        let insert = destination - offsets.filter { $0 < destination }.count
        reordered.insert(contentsOf: moving, at: insert)
        applyOrder(reordered)
    }

    private func applyOrder(_ ordered: [StopChoice]) {
        let ids = stops.map(\.id)
        guard ordered.map(\.id) != ids else { return }
        let prior = Dictionary(uniqueKeysWithValues: zip(ids.dropFirst(), ids))
        stops = ordered
        for i in stops.indices {
            let previous: String? = i > 0 ? stops[i - 1].id : nil
            if prior[stops[i].id] != previous { invalidateIncoming(at: i) }
        }
        changed()
    }

    func suggestedOrder() throws -> StopOrderProposal {
        guard kind == .itinerary, !needsRealStart, (4...101).contains(stops.count),
              let first = stops.first, let last = stops.last else { throw StopOrderIssue.incomplete }
        guard stops.dropFirst().allSatisfy({ $0.stop.arriveByMillis == nil }) else { throw StopOrderIssue.scheduled }
        var remaining = Array(stops.dropFirst().dropLast()), order = [first]
        var cursor = first.point
        while !remaining.isEmpty {
            // A tie retains the earlier input stop, matching the Android nearest-neighbor proposal.
            var nearest = 0, distance = HikingTrail.distance(cursor, remaining[0].point)
            for i in remaining.indices.dropFirst() {
                let candidate = HikingTrail.distance(cursor, remaining[i].point)
                if candidate < distance { nearest = i; distance = candidate }
            }
            let next = remaining.remove(at: nearest)
            order.append(next); cursor = next.point
        }
        order.append(last)
        let before = HikingTrail.length(stops.map(\.point)), after = HikingTrail.length(order.map(\.point))
        return StopOrderProposal(revision: revision, stops: after < before ? order : stops,
                                 beforeMeters: before, afterMeters: min(before, after))
    }

    func apply(_ proposal: StopOrderProposal) throws {
        guard proposal.revision == revision, proposal.stops.first?.id == stops.first?.id,
              proposal.stops.last?.id == stops.last?.id, Set(proposal.stops.map(\.id)) == Set(stops.map(\.id)) else {
            throw PlannerIssue.edited
        }
        if proposal.improvesOrder { applyOrder(proposal.stops) }
    }

    func useEndpoint(_ item: SavedScenario, asStart: Bool) throws {
        guard var choice = StopChoice(saved: item) else { throw PlannerIssue.incomplete }
        choice.stop.mode = mode; choice.stop.avgMph = mode.plannerSpeed
        if kind == .place { kind = .route; original = nil; name = "" }
        if asStart { select(choice, for: .start); return }
        if stops.isEmpty { unresolvedRealStart = true }
        if kind == .route, let last = stops.last, stops.count >= (needsRealStart ? 1 : 2) {
            select(choice, for: .replace(last.id))
        } else { select(choice, for: .next) }
    }

    func compose(_ source: ContinuationSource, connect: Bool, real: Coordinate?) throws {
        var chosenStart: StopChoice?
        var missingStart = false
        if stops.isEmpty, !unresolvedRealStart {
            if let origin = source.fixedOrigin {
                chosenStart = StopChoice(name: source.originName, point: origin)
            } else if let real {
                var origin = StopChoice(name: "Current location", point: real)
                origin.realOrigin = true; chosenStart = origin
            } else { missingStart = true }
        }
        let additions: [StopChoice]
        if let origin = stops.last?.point ?? chosenStart?.point {
            additions = try source.block(from: origin, first: 0, single: false, connect: connect)
        } else {
            var rows = source.rows
            guard !rows.isEmpty else { throw PlannerIssue.incomplete }
            rows[0].stop.frozenRoute = nil
            additions = rows
        }
        let count = stops.count + (chosenStart == nil ? 0 : 1) + additions.count
        guard count <= (missingStart || unresolvedRealStart ? 100 : 101) else {
            throw ContinuationBuildError("The composed itinerary would exceed 100 destinations.")
        }
        if kind != .itinerary { original = nil; name = ""; kind = .itinerary }
        if let chosenStart { stops.append(chosenStart) }
        if missingStart { unresolvedRealStart = true }
        stops.append(contentsOf: additions.map { StopChoice($0.stop) })
        changed()
    }

    func addHike(_ additions: [SavedStop]) {
        guard !stops.isEmpty, stops.count + additions.count <= 101, !additions.isEmpty else { return }
        kind = .itinerary
        stops.append(contentsOf: additions.map(StopChoice.init))
        changed()
    }

    func clear() {
        stops = []; original = nil; name = ""; departure = nil; query = ""; picking = nil
        unresolvedRealStart = false; cancelSearch(); changed(); flushDraft()
    }

    private func changed() { revision += 1; archives = []; forecastLegs = []; forecastDeparture = nil; message = nil }
    private func invalidateIncoming(at i: Int) {
        if stops.indices.contains(i) { stops[i].stop.frozenRoute = nil }
    }

    func cancelSearch() {
        generation += 1; searchTask?.cancel(); searchTask = nil
        remoteMatches = []; searching = false; message = nil
    }

    func lookup(_ text: String) async throws -> [StopChoice] {
        if let point = Self.parseCoordinate(text) {
            return [StopChoice(name: "Map pin", address: text, point: point)]
        }
        if let searchProvider { return try await searchProvider(text) }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        let search = MKLocalSearch(request: request)
        let result = try await withTaskCancellationHandler { try await search.start() } onCancel: {
            Task { @MainActor in search.cancel() }
        }
        return result.mapItems.compactMap { item in
            let c = item.placemark.coordinate
            let p = Coordinate(lat: c.latitude, lng: c.longitude)
            guard p.isValid else { return nil }
            let base = item.name ?? "Place"
            let city = item.placemark.locality
            let label = city.flatMap { $0 == base ? nil : "\(base) (\($0))" } ?? base
            return StopChoice(name: label, address: item.placemark.title ?? "", point: p)
        }
    }

    static func parseCoordinate(_ text: String) -> Coordinate? {
        let words = text.split(separator: ",", omittingEmptySubsequences: false)
        guard words.count == 2,
              let lat = Double(words[0].trimmingCharacters(in: .whitespacesAndNewlines)),
              let lng = Double(words[1].trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let p = Coordinate(lat: lat, lng: lng); return p.isValid ? p : nil
    }

    func searchOtherPlaces() {
        InteractionReport.shared.event(.search, .request)
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        cancelSearch()
        guard words.count >= 2 else { message = "Enter a place, address or coordinates."; return }
        let current = generation; searching = true
        searchTask = Task { [weak self] in
            guard let self, !Task.isCancelled, generation == current else { return }
            do {
                let matches = try await lookup(words)
                guard !Task.isCancelled, generation == current else { return }
                remoteMatches = matches.filter { $0.point.isValid }
                message = remoteMatches.isEmpty ? "No matching places. Try a city or street address." : nil
            } catch {
                guard !Task.isCancelled, generation == current else { return }
                message = "Online search is unavailable. Choose a saved place or a map pin."
            }
            searching = false
        }
    }

    func liveLegs(from origin: Coordinate, stops destinations: [StopChoice], departure: Date = Date()) async throws -> [ItineraryLeg] {
        let paths = try await directions(from: origin, destinations: destinations, departure: departure)
        return zip(paths, destinations).map(leg)
    }

    private func directions(from origin: Coordinate, destinations: [StopChoice], departure: Date,
                            onForecast: (([TripForecast.Leg]) -> Void)? = nil) async throws -> [ArchivedRoute] {
        var current = origin, routes: [ArchivedRoute] = []
        var legDeparture: Date? = departure
        var timeline = TripForecast.Builder()
        for dest in destinations {
            try Task.checkCancellation()
            let archive: ArchivedRoute
            if dest.stop.mode == .transit, legDeparture == nil {
                throw PlannerIssue.unknownTransitDeparture
            }
            if let frozen = dest.stop.frozenRoute, dest.stop.mode != .transit, dest.stop.mode != .fly, let first = frozen.points.first, let last = frozen.points.last,
               current.plannerMeters(to: first) < 200, (dest.stop.entrance ?? dest.point).plannerMeters(to: last) < 200 {
                archive = try PlannerDirections.anchored(frozen, from: current)
            } else if let routeProvider {
                archive = try await routeProvider(current, dest.stop)
            } else {
                var routing = dest.stop
                if !routing.ownRoutingPreferences, routing.routingTransitPref == nil { routing.routingTransitPref = original?.transitPref }
                archive = try await PlannerDirections.route(from: current, to: routing, departure: legDeparture ?? departure)
            }
            let plannedLeg = leg((archive, dest))
            routes.append(archive); current = plannedLeg.endPoint ?? dest.point
            let entry = try timeline.add(plannedLeg)
            onForecast?(timeline.legs)
            if plannedLeg.stayUntilLeave { legDeparture = nil }
            else if let travel = entry.travel { legDeparture = legDeparture?.addingTimeInterval(travel + plannedLeg.dwellSeconds) }
            else { legDeparture = nil }
        }
        return routes
    }

    func prepare(refresh: Bool = false) async throws -> [ItineraryLeg] {
        InteractionReport.shared.event(.plan, .request)
        guard complete, kind != .place, let first = stops.first, !preparing else { throw PlannerIssue.incomplete }
        let edit = revision, dests = Array(stops.dropFirst())
        let containsTransit = dests.contains { $0.stop.mode == .transit }
        let missedTransit = containsTransit && forecast().rows.contains { $0.constraint == .outdatedTransit }
        let fresh = !containsTransit || (!missedTransit && (preparedAt?.timeIntervalSinceNow ?? -1000) > -60)
        if !refresh, archives.count == dests.count && fresh { return zip(archives, dests).map(leg) }
        preparing = true; defer { preparing = false }
        let now = Date(), begins = max(now, departure ?? now)
        forecastDeparture = begins
        forecastLegs = []
        if refresh { archives = []; preparedAt = nil }
        let paths = try await directions(from: first.point, destinations: dests, departure: begins) { rows in
            if self.revision == edit { self.forecastLegs = rows }
        }
        guard edit == revision else { throw PlannerIssue.edited }
        archives = paths; preparedAt = Date()
        return zip(paths, dests).map(leg)
    }

    private func leg(_ pair: (ArchivedRoute, StopChoice)) -> ItineraryLeg {
        let (archive, item) = pair, stop = item.stop
        let customTiming = stop.mode != .transit && stop.avgMph > 0 && stop.avgMph != stop.mode.plannerSpeed
        let seconds = customTiming && archive.distance > 0 ? archive.distance / (stop.avgMph * 0.44704) : archive.seconds
        var requested = stop
        requested.frozenRoute = nil
        return ItineraryLeg(name: item.name, points: archive.points, travelSeconds: max(1, archive.motion?.seconds ?? seconds),
                            dwellSeconds: Double(stop.dwellMinutes) * 60, stayUntilLeave: stop.stayUntilLeave,
                            mode: stop.mode, realism: stop.routingRealism ?? realism, segments: archive.segments,
                            arrivalActivity: stop.arrivalActivity, entrance: stop.entrance, destination: stop.point, motion: archive.motion, requestedStop: requested)
    }

    func load(_ item: SavedScenario, real: Coordinate?) {
        InteractionReport.shared.event(.plan, .load)
        clear(); original = item; kind = item.kind; name = item.name; mode = item.travelMode; realism = item.realism
        departure = item.departureMillis.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        if item.kind == .place {
            if let dest = StopChoice(saved: item) { stops = [dest] }
            return
        }
        let start = item.startIsReal ? real : (item.start ?? item.frozenRoute?.points.first)
        if let start {
            var choice = StopChoice(name: item.startIsReal ? "Current location" : (item.startName.isEmpty ? "Start" : item.startName), point: start)
            choice.realOrigin = item.startIsReal; stops = [choice]
        }
        else { unresolvedRealStart = true }
        if item.kind == .itinerary {
            stops.append(contentsOf: item.stops.map(StopChoice.init))
        } else if let dest = item.dest {
            stops.append(StopChoice(SavedStop(name: item.destName.isEmpty ? item.name : item.destName,
                point: dest, dwellMinutes: item.defaultStayMinutes, mode: item.travelMode,
                avgMph: item.speeds[item.travelMode] ?? item.travelMode.plannerSpeed, address: item.destAddress,
                placeId: item.destPlaceId, frozenRoute: item.frozenRoute,
                arriveByMillis: item.stops.first(where: { $0.point == dest })?.arriveByMillis, arrivalActivity: item.arrivalActivity,
                entrance: item.entrance, stayUntilLeave: item.stayUntilLeave)))
        }
    }

    func editableStop(for leg: ItineraryLeg) -> StopChoice? {
        guard let dest = leg.destination ?? leg.endPoint else { return nil }
        let matched = stops.first { $0.name == leg.name && $0.point == dest }
        var stop = leg.requestedStop ?? matched?.stop ?? SavedStop(name: leg.name, point: dest)
        stop.mode = leg.mode ?? .drive
        if leg.requestedStop == nil && matched == nil { stop.avgMph = stop.mode.plannerSpeed }
        stop.dwellMinutes = min(1440, max(0, Int((leg.dwellSeconds / 60).rounded())))
        stop.stayUntilLeave = leg.stayUntilLeave; stop.entrance = leg.entrance
        stop.arrivalActivity = leg.arrivalActivity ?? .outdoor; stop.routingRealism = leg.realism
        stop.ownRoutingPreferences = true
        let distance = zip(leg.points, leg.points.dropFirst()).reduce(0.0) { $0 + $1.0.plannerMeters(to: $1.1) }
        stop.frozenRoute = ArchivedRoute(points: leg.points, distance: distance, seconds: leg.travelSeconds, segments: leg.segments)
        return StopChoice(stop)
    }

    func scenario(forActive legs: [ItineraryLeg], named label: String) -> SavedScenario? {
        let title = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf16.count <= 160, !legs.isEmpty, legs.count <= 100,
              let start = legs.first?.points.first else { return nil }
        let archived = legs.compactMap { editableStop(for: $0)?.stop }
        guard archived.count == legs.count else { return nil }
        return SavedScenario(id: UUID().uuidString, name: title, kind: .itinerary,
            createdAt: Int64(Date().timeIntervalSince1970 * 1000), start: start,
            startName: stops.first?.point == start ? stops.first?.name ?? "Start" : "Trip start",
            dest: archived.last?.point, destName: archived.last?.name ?? "", stops: archived)
    }

    func scenario(named label: String) -> SavedScenario? {
        let title = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard complete, !title.isEmpty, title.utf16.count <= 160, let last = stops.last else { return nil }
        var item = original ?? SavedScenario(id: UUID().uuidString, name: title)
        item.id = UUID().uuidString; item.createdAt = Int64(Date().timeIntervalSince1970 * 1000)
        item.name = title; item.kind = kind; item.startIsReal = kind != .place && originUsesReal; item.start = kind == .place || originUsesReal ? nil : stops.first?.point
        item.startName = kind == .place ? "" : stops.first?.name ?? ""
        item.dest = last.point; item.destName = last.name; item.destAddress = last.address; item.destPlaceId = last.stop.placeId
        item.travelMode = kind == .route ? last.stop.mode : mode; item.speeds[item.travelMode] = last.stop.avgMph
        item.departureMillis = departure.map { Int64($0.timeIntervalSince1970 * 1000) }
        item.defaultStayMinutes = last.stop.dwellMinutes; item.arrivalActivity = last.stop.arrivalActivity
        item.stayUntilLeave = last.stop.stayUntilLeave; item.entrance = last.stop.entrance; item.realism = realism
        item.frozenRoute = kind == .route ? (archives.last ?? last.stop.frozenRoute) : nil
        item.stops = kind == .itinerary ? stops.dropFirst().enumerated().map { index, choice in
            var stop = choice.stop
            if archives.indices.contains(index) { stop.frozenRoute = archives[index] }
            return stop
        } : []
        // The Android backup schema stores arrival targets on stops. Preserve a single
        // route's target there without duplicating its potentially large route archive.
        if kind == .route, last.stop.arriveByMillis != nil {
            var destination = last.stop
            destination.frozenRoute = nil
            item.stops = [destination]
        }
        return item
    }
}
