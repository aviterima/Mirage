import Foundation

extension RegionalTimetable {
    private struct Ride {
        let trip: Int, from: Int, to: Int, base: Double
    }
    private struct Label { let time: Double, rides: [Ride] }

    /// Searches fixed timetables in either direction. Changes occur on the same
    /// platform, so this path needs no pedestrian street network or network service.
    public func journey(from start: Coordinate, to end: Coordinate, departure: Date,
                        arriveBy: Date? = nil, preference: String? = nil) throws -> TransitJourney {
        guard start.isValid, end.isValid, arriveBy.map({ $0 >= departure }) ?? true else {
            throw TransitError("Choose valid stop coordinates and a future arrival deadline.")
        }
        let forward = arriveBy == nil, sign = forward ? 1.0 : -1.0
        let date = arriveBy ?? departure, anchor = sign * date.timeIntervalSince1970
        let access = try near(forward ? start : end), exit = try near(forward ? end : start)
        let horizon = anchor + 36 * 3600, serviceDays = days(around: date)
        let vehicles: Set<TransitVehicle>?
        switch preference?.uppercased() {
        case "BUS": vehicles = [.bus]
        case "TRAM","LIGHT_RAIL": vehicles = [.tram]
        case "RAIL": vehicles = [.rail,.subway,.tram,.train]
        case "TRAIN": vehicles = [.train]
        case "SUBWAY": vehicles = [.subway]
        case "FERRY": vehicles = [.ferry]
        default: vehicles = nil
        }
        var frontier = access.mapValues { Label(time: anchor + $0, rides: []) }, best: Label?
        for _ in 0..<3 {
            var next: [Int: Label] = [:]
            let candidates = Set(frontier.keys.flatMap { tripsAt[$0] })
            for (number, t) in candidates.enumerated() {
                if number % 128 == 0 { try Task.checkCancellation() }
                let trip = trips[t]
                guard vehicles?.contains(trip.line.vehicle) ?? true, let dates = serviceDays[trip.service] else { continue }
                let bases = trip.fixedStarts.map { times in dates.flatMap { date in times.map { date + Double($0 - trip.calls[0].departure) } } } ?? dates
                for base in bases {
                    var board: Int?, prefix: Label?
                    for step in trip.calls.indices {
                        let i = forward ? step : trip.calls.count - 1 - step, call = trip.calls[i], stop = Int(call.station)
                        let reach = sign * (base + Double(forward ? call.arrival : call.departure))
                        if reach > horizon || (best.map { reach >= $0.time } ?? false) { break }
                        if let b = board, let previous = prefix, (forward ? call.dropoff : call.pickup),
                           reach < (next[stop]?.time ?? .infinity) {
                            let ride = Ride(trip: t, from: min(b,i), to: max(b,i), base: base)
                            let rides = previous.rides + [ride]
                            next[stop] = Label(time: reach, rides: rides)
                            if let walk = exit[stop] {
                                let finish = reach + walk
                                if finish < (best?.time ?? .infinity), forward || -finish >= departure.timeIntervalSince1970 {
                                    best = Label(time: finish, rides: rides)
                                }
                            }
                        }
                        guard board == nil, (forward ? call.pickup : call.dropoff),
                              let entry = frontier[stop], entry.rides.last?.trip != t else { continue }
                        let delay = entry.rides.isEmpty ? 0 : (changes[stop] ?? 120)
                        let boardTime = sign * (base + Double(forward ? call.departure : call.arrival))
                        if delay >= 0 && entry.time + Double(delay) <= boardTime {
                            board = i; prefix = entry
                        }
                    }
                }
            }
            if next.isEmpty { break }; frontier = next
        }
        guard let result = best else {
            throw TransitError("No scheduled journey between these stops within 36 hours and two same-stop changes. Check the service date, feed coverage or transit preference.")
        }
        let rides = forward ? result.rides : Array(result.rides.reversed())
        var sections = [TransitSection]()
        for ride in rides { try append(ride, into: &sections) }
        guard let first = sections.first, let last = sections.last,
              let a = first.points.first, let b = last.points.last else { throw PlaybackError.invalidRoute }
        if start != a {
            let duration = linkSeconds(start, a)
            let time = forward ? departure : first.departure.addingTimeInterval(-duration)
            sections.insert(TransitSection(points: [start,a], departure: time, arrival: time.addingTimeInterval(duration),
                label: "Approximate access to stop", vehicle: nil, originName: first.originName), at: 0)
        }
        if b != end {
            sections.append(TransitSection(points: [b,end], departure: last.arrival, arrival: last.arrival.addingTimeInterval(linkSeconds(b,end)),
                label: "Approximate exit from stop", vehicle: nil, originName: "Arrival stop"))
        }
        return try TransitJourney(startsAt: departure, sections: sections)
    }

    private func linkSeconds(_ a: Coordinate, _ b: Coordinate) -> Double {
        a == b ? 0 : max(1, ceil(RoutePlayback.distance(a,b) / 1.3))
    }

    private func near(_ point: Coordinate) throws -> [Int: Double] {
        var nearby = [Int: Double](), closest: (index: Int, meters: Double)?
        for i in stops.indices where !tripsAt[i].isEmpty {
            let d = RoutePlayback.distance(point, stops[i].point)
            if closest == nil || d < closest!.meters { closest = (i,d) }
            if d <= 100 { nearby[i] = linkSeconds(point, stops[i].point) }
        }
        if nearby.isEmpty, let nearest = closest {
            throw TransitError("Place the endpoint within 100 m of a transit stop. Nearest stop: " + stops[nearest.index].name +
                               " (" + String(Int(nearest.meters.rounded())) + " m).")
        }
        return nearby
    }

    private func days(around date: Date) -> [String: [Double]] {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timezone
        var result: [String: [Double]] = [:]
        for offset in -3...2 {
            guard let local = calendar.date(byAdding: .day, value: offset, to: date),
                  let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: local) else { continue }
            let components = calendar.dateComponents([.year,.month,.day,.weekday], from: noon)
            let key = components.year! * 10000 + components.month! * 100 + components.day!
            // GTFS measures time from "noon minus 12h" including on DST transition days.
            let base = noon.timeIntervalSince1970 - 43200
            for (id, service) in services where service.runs(on: key, weekday: components.weekday! - 1) { result[id, default: []].append(base) }
        }
        return result
    }

    private func append(_ ride: Ride, into sections: inout [TransitSection]) throws {
        let trip = trips[ride.trip], calls = trip.calls
        guard let path = shapes[trip.shape], ride.from < ride.to else { throw PlaybackError.invalidRoute }
        let measured = path.allSatisfy { $0.distance?.isFinite == true } &&
                       zip(path,path.dropFirst()).allSatisfy { $0.distance! <= $1.distance! }
        var lastIndex = 0, indexes = [Int]()
        for i in 0...ride.to {
            let stop = stops[Int(calls[i].station)].point
            var winner = lastIndex
            if measured, let d = calls[i].distance, d.isFinite {
                var low = lastIndex, high = path.count - 1
                while low < high {
                    let middle = (low + high) / 2
                    if path[middle].distance! < d { low = middle + 1 } else { high = middle }
                }
                winner = low
                if low > lastIndex, abs(path[low-1].distance! - d) <= abs(path[low].distance! - d) { winner -= 1 }
            } else {
                var minDistance = Double.infinity
                for j in lastIndex..<path.count {
                    let delta = RoutePlayback.distance(stop, path[j].point)
                    if delta < minDistance { minDistance = delta; winner = j }
                }
            }
            indexes.append(winner); lastIndex = winner
        }
        var from = ride.from
        for to in (ride.from + 1)...ride.to {
            guard calls[to].arrival > calls[from].departure else { continue }
            // Equal final arrival timestamps can occur at adjacent stops. Include
            // their shape points in the preceding timed section.
            if to < ride.to && calls[to].arrival == calls[ride.to].arrival { continue }
            let origin = stops[Int(calls[from].station)], destination = stops[Int(calls[to].station)]
            let first = indexes[from], last = indexes[to]
            var geometry = [origin.point]
            for i in first...last where path[i].point != geometry.last { geometry.append(path[i].point) }
            if geometry.last != destination.point || geometry.count < 2 { geometry.append(destination.point) }
            sections.append(TransitSection(points: geometry, departure: Date(timeIntervalSince1970: ride.base + Double(calls[from].departure)),
                arrival: Date(timeIntervalSince1970: ride.base + Double(calls[to].arrival)),
                label: trip.line.name + " · scheduled to " + destination.name, vehicle: trip.line.vehicle, originName: origin.name))
            from = to
        }
        guard from == ride.to else { throw TransitError("This ride is missing usable scheduled travel times.") }
    }
}
