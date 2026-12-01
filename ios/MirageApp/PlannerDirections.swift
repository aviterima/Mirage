import Foundation
import MapKit
import MirageCore

enum PlannerIssue: LocalizedError {
    case incomplete, edited, noDirections(String), unusableGeometry, unknownTransitDeparture
    var errorDescription: String? {
        switch self {
        case .incomplete: return "Choose a start and a destination first."
        case .edited: return "The plan changed during routing. Calculate the updated route."
        case .noDirections(let mode): return "No \(mode.lowercased()) directions are available for this leg. Choose another stop or travel mode."
        case .unknownTransitDeparture: return "The next transit departure depends on an open-ended stay. Set a stay duration or add transit when you leave."
        case .unusableGeometry: return "The route provider returned incomplete geometry."
        }
    }
}

extension Coordinate {
    var plannerLocation: CLLocationCoordinate2D { .init(latitude: lat, longitude: lng) }
    func plannerMeters(to target: Coordinate) -> Double {
        CLLocation(latitude: lat, longitude: lng).distance(from: CLLocation(latitude: target.lat, longitude: target.lng))
    }
}

@MainActor
enum PlannerDirections {
    static func route(from origin: Coordinate, to destination: SavedStop, departure: Date) async throws -> ArchivedRoute {
        let target = destination.mode == .fly ? destination.point : (destination.entrance ?? destination.point)
        guard origin.isValid, target.isValid else { throw PlannerIssue.unusableGeometry }
        if origin == target {
            return ArchivedRoute(points: [origin, target], distance: 0, seconds: 1)
        }
        if destination.mode == .fly {
            return try FlightProfile(from: origin, to: target).archive()
        }
        if destination.mode == .transit {
            return try await TransitDirections.route(from: origin, to: destination, departure: departure)
        }
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: origin.plannerLocation))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: target.plannerLocation))
        switch destination.mode {
        case .drive: request.transportType = .automobile
        case .walk: request.transportType = .walking
        // The documented cycling flag is available to the iOS 14+ runtime, including
        // when the app is built with an SDK that predates its Swift symbol.
        case .bike: request.transportType = MKDirectionsTransportType(rawValue: 8)
        case .transit: request.transportType = .transit
        case .fly: preconditionFailure("Flights use a geodesic")
        }
        if departure > Date() { request.departureDate = departure }
        if let arrival = destination.arriveByMillis {
            let date = Date(timeIntervalSince1970: Double(arrival) / 1000)
            if date > Date() { request.departureDate = nil; request.arrivalDate = date }
        }
        let directions = MKDirections(request: request)
        let result: MKDirections.Response
        do {
            result = try await withTaskCancellationHandler { try await directions.calculate() }
                onCancel: { Task { @MainActor in directions.cancel() } }
        } catch is CancellationError { throw CancellationError() }
        catch { throw PlannerIssue.noDirections(destination.mode.plannerTitle) }
        guard let route = result.routes.first else { throw PlannerIssue.noDirections(destination.mode.plannerTitle) }
        let steps = route.steps.filter { $0.distance > 0 }.map { step in
            RouteSegment(points: coordinates(of: step.polyline), distance: step.distance,
                         seconds: route.distance > 0 ? route.expectedTravelTime * step.distance / route.distance : 0,
                         instruction: step.instructions)
        }
        let archive = ArchivedRoute(points: coordinates(of: route.polyline), distance: route.distance,
            seconds: route.expectedTravelTime, fetched: Int64(Date().timeIntervalSince1970 * 1000), segments: steps)
        return try anchored(archive, from: origin)
    }

    static func anchored(_ source: ArchivedRoute, from origin: Coordinate) throws -> ArchivedRoute {
        guard !source.points.isEmpty, source.points.allSatisfy(\.isValid), source.distance.isFinite,
              source.seconds.isFinite, source.seconds >= 0 else { throw PlannerIssue.unusableGeometry }
        var result = source
        if result.points.first != origin { result.points.insert(origin, at: 0) }
        if result.points.count == 1 { result.points.append(result.points[0]) }
        return result
    }

    private static func coordinates(of line: MKPolyline) -> [Coordinate] {
        var result = [CLLocationCoordinate2D](repeating: .init(latitude: 0, longitude: 0), count: line.pointCount)
        line.getCoordinates(&result, range: NSRange(location: 0, length: line.pointCount))
        return result.map { Coordinate(lat: $0.latitude, lng: $0.longitude) }
    }
}
