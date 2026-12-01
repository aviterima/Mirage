import SwiftUI
import MapKit
import MirageCore

@MainActor
struct HikingSheet: View {
    let origin: Coordinate
    let location: Coordinate?
    let simulated: Bool
    let onAdd: ([SavedStop]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var area = ""
    @State private var areas: [MKMapItem] = []
    @State private var selectedArea: MKMapItem?
    @State private var choices: [HikingTrail] = []
    @State private var trail: HikingTrail?
    @State private var parkingOptions: [HikingParking] = []
    @State private var parking: HikingParking?
    @State private var miles = ""
    @State private var whole = true
    @State private var minutes = 2
    @State private var prepared: [SavedStop] = []
    @State private var message = ""
    @State private var working = false
    @State private var job: Task<Void, Never>?

    private func label(_ distance: Double) -> String { String(format: "%.2f mi", distance / HikingTrail.metersPerMile) }
    private func mapPoint(_ p: Coordinate) -> CLLocationCoordinate2D { .init(latitude: p.lat, longitude: p.lng) }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        job?.cancel()
        working = true
        message = ""
        job = Task { @MainActor in
            do { try await work() } catch { if !Task.isCancelled { message = error.localizedDescription } }
            if !Task.isCancelled { working = false }
        }
    }

    private func resetResults() {
        choices = []
        trail = nil
        prepared = []
        parkingOptions = []
        parking = nil
        message = ""
    }

    private func findTrails(near center: Coordinate) async throws {
        let found = try await HikingSource.shared.trails(named: name, near: center)
        try Task.checkCancellation()
        choices = found
        if found.isEmpty { message = "No mapped trails found within 31 miles of the search area." }
    }

    private func point(for item: MKMapItem) -> Coordinate {
        let p = item.placemark.coordinate
        return Coordinate(lat: p.latitude, lng: p.longitude)
    }

    private func search() {
        resetResults()
        run {
            areas = []
            if let selectedArea { try await findTrails(near: point(for: selectedArea)) }
            else if !area.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let req = MKLocalSearch.Request()
                req.naturalLanguageQuery = area
                req.region = MKCoordinateRegion(center: mapPoint(location ?? origin), latitudinalMeters: 100000, longitudinalMeters: 100000)
                let results = try await MKLocalSearch(request: req).start().mapItems
                try Task.checkCancellation()
                guard let found = results.first else {
                    throw HikingError("Area not found. Enter a city and state or a park.")
                }
                if results.count > 1 {
                    areas = results
                } else {
                    selectedArea = found
                    try await findTrails(near: point(for: found))
                }
            } else {
                try await findTrails(near: location ?? origin)
            }
        }
    }

    private func select(_ selected: HikingTrail) {
        trail = selected
        parking = nil
        prepared = []
        parkingOptions = []
        whole = true
        miles = String(format: "%.2f", selected.maximumMiles)
        run {
            let options = try await HikingSource.shared.parking(for: selected)
            try Task.checkCancellation()
            parkingOptions = options
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Find a trail") {
                    TextField("Trail name or browse nearby", text: $name)
                        .voiceInput($name, field: "trail name")
                    TextField("City or park (optional)", text: $area)
                        .voiceInput($area, field: "city or park")
                    Button(name.isEmpty ? "Browse nearby trails" : "Find trails", action: search)
                }.disabled(working)
                if !areas.isEmpty {
                    Section("Choose the city or park") {
                        ForEach(areas.indices, id: \.self) { i in
                            let item = areas[i]
                            Button {
                                selectedArea = item
                                areas = []
                                run { try await findTrails(near: point(for: item)) }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(item.name ?? "Search area")
                                    if let address = item.placemark.title { Text(address).font(.caption) }
                                }
                            }
                        }
                    }
                }
                if !choices.isEmpty {
                    Section(selectedArea?.name.map { "Mapped trails near \($0)" } ?? "Mapped trails") {
                        ForEach(choices) { result in
                            Button { select(result) } label: {
                                VStack(alignment: .leading) {
                                    Text(result.name).font(.headline)
                                    Text("\(label(result.meters)) · \(result.isLoop ? "loop" : "one way")")
                                    if result.section { Text("Mapped section").font(.caption) }
                                    if let location {
                                        Text("\(label(result.accessDistance(from: location))) straight-line from \(simulated ? "simulated" : "real") location to trail access").font(.caption)
                                    }
                                }
                            }
                        }
                    }.disabled(working)
                }
                if let trail {
                    Section(trail.name) {
                        if let url = URL(string: "https://www.openstreetmap.org/\(trail.id)") {
                            Link("View source trail", destination: url)
                        }
                        Text("Choose parking below or tap the map to place a parking pin.")
                        trailMap(trail)
                        ForEach(parkingOptions) { p in
                            Button { parking = p } label: {
                                Label("\(p.name) · \(label(trail.accessDistance(from: p.point))) to trail access",
                                      systemImage: parking?.id == p.id ? "checkmark.circle.fill" : "parkingsign.circle")
                            }
                        }
                        if let parking { Text("Parking: \(parking.name)") }
                        Toggle(trail.isLoop ? "Full loop" : "Full out-and-back", isOn: $whole)
                        if !whole {
                            TextField("Miles including return", text: $miles).keyboardType(.decimalPad)
                                .voiceInput($miles, field: "hiking distance", input: .quantity)
                        }
                        Text(String(format: "Maximum %.2f mi on trail", trail.maximumMiles))
                        Stepper("Park for \(minutes) min", value: $minutes, in: 0...60)
                        if let parking {
                            Button("Preview drive and hike") {
                                run {
                                    let stops = try await prepare(trail, parking: parking)
                                    try Task.checkCancellation()
                                    prepared = stops
                                }
                            }
                        }
                    }.disabled(working)
                }
                if !prepared.isEmpty {
                    Section("Hiking itinerary") {
                        ForEach(prepared.indices, id: \.self) { index in
                            let stop = prepared[index]
                            Text("\(stop.name) · \(label(stop.frozenRoute?.distance ?? 0))")
                        }
                        Button("Add hike to itinerary") { onAdd(prepared); dismiss() }
                    }
                }
                if working { ProgressView("Preparing hiking options…") }
                if !message.isEmpty { Text(message) }
                Link("Trail data © OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
            }
            .onChange(of: parking) { _, _ in prepared = [] }
            .onChange(of: minutes) { _, _ in prepared = [] }
            .onChange(of: miles) { _, _ in prepared = [] }
            .onChange(of: whole) { _, _ in prepared = [] }
            .onChange(of: name) { _, _ in areas = []; resetResults() }
            .onChange(of: area) { _, _ in selectedArea = nil; areas = []; resetResults() }
            .navigationTitle("Hiking trail").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .onDisappear { job?.cancel() }
        }
    }

    private func trailMap(_ trail: HikingTrail) -> some View {
        MapReader { proxy in
            Map {
                MapPolyline(coordinates: trail.points.map(mapPoint)).stroke(.green, lineWidth: 4)
                if let parking { Marker(parking.name, coordinate: mapPoint(parking.point)) }
            }.onTapGesture(coordinateSpace: .local) { spot in
                if let pin = proxy.convert(spot, from: .local) {
                    parking = HikingParking(id: "pin", name: "Parking pin", point: Coordinate(lat: pin.latitude, lng: pin.longitude))
                }
            }
        }.frame(height: 220).id(trail.id)
    }

    private func directions(_ from: Coordinate, _ to: Coordinate, walk: Bool) async throws -> ArchivedRoute {
        let req = MKDirections.Request()
        req.source = MKMapItem(placemark: MKPlacemark(coordinate: mapPoint(from)))
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: mapPoint(to)))
        req.transportType = walk ? .walking : .automobile
        guard let route = try await MKDirections(request: req).calculate().routes.first,
              route.polyline.pointCount > 1 else {
            throw HikingError("No directions to this parking area or trailhead. Try a different parking location.")
        }
        let line = route.polyline
        let points = (0..<line.pointCount).map { i in
            let p = line.points()[i].coordinate
            return Coordinate(lat: p.latitude, lng: p.longitude)
        }
        return ArchivedRoute(points: points, distance: route.distance, seconds: route.expectedTravelTime)
    }

    private func prepare(_ trail: HikingTrail, parking: HikingParking) async throws -> [SavedStop] {
        let requested = whole ? trail.maximumMiles : Double(miles.replacingOccurrences(of: ",", with: ".")) ?? .nan
        let drive: ArchivedRoute
        if HikingTrail.distance(origin, parking.point) < 1 {
            drive = ArchivedRoute(points: [origin, parking.point], distance: 0, seconds: 0)
        } else {
            drive = try await directions(origin, parking.point, walk: false)
        }
        guard let car = drive.points.last, HikingTrail.distance(car, parking.point) <= 150 else {
            throw HikingError("Driving directions end too far from parking. Try another parking area.")
        }
        let hike = try trail.hike(from: parking.point, miles: requested)
        let head = hike.points[0]
        var stops = [SavedStop(name: "Park · \(parking.name)", point: car, dwellMinutes: minutes, frozenRoute: drive, arrivalActivity: .parked)]
        var connection: ArchivedRoute?
        if HikingTrail.distance(car, head) >= 1 {
            var walk = try await directions(car, head, walk: true)
            guard HikingTrail.distance(car, walk.points[0]) <= 5, HikingTrail.distance(head, walk.points.last!) <= 5 else {
                throw HikingError("No continuous walking route from parking to the trailhead. Choose another parking location.")
            }
            walk.points = [car] + walk.points + [head]
            walk.distance = HikingTrail.length(walk.points)
            walk.seconds = walk.distance / (2.5 * 0.44704)
            connection = walk
            stops.append(SavedStop(name: "Walk to \(trail.name) trailhead", point: head, dwellMinutes: 0, mode: .walk, avgMph: 2.5, frozenRoute: walk, arrivalActivity: .trailhead))
        }
        stops.append(SavedStop(name: "Hike \(trail.name) · \(label(hike.distance))", point: head, dwellMinutes: 0, mode: .walk, avgMph: 2.5,
                               address: "Trail © OpenStreetMap contributors · https://www.openstreetmap.org/\(trail.id)",
                               frozenRoute: hike, arrivalActivity: connection == nil ? .parked : .trailhead))
        if var walk = connection {
            walk.points.reverse()
            stops.append(SavedStop(name: "Return to parking · \(parking.name)", point: car, dwellMinutes: 0, mode: .walk, avgMph: 2.5, frozenRoute: walk, arrivalActivity: .parked))
        }
        return stops
    }
}
