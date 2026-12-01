import Foundation
import MirageCore

enum TransitDirections {
    static let preferenceKey = "mirageTransitPlanEndpoint"
    static var bundleEndpoint: String {
        guard let text = Bundle.main.object(forInfoDictionaryKey: "MirageTransitEndpoint") as? String,
              let url = try? endpoint(text) else { return "" }
        return url.absoluteString
    }

    static func endpoint(_ input: String) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: text), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil, let base = components.url else {
            throw TransitError("Enter the HTTPS address of a MOTIS v6 transit service.")
        }
        let parts = components.path.split(separator: "/")
        if parts.suffix(3) == ["api", "v6", "plan"] { return base }
        if parts.last == "api" { return base.appendingPathComponent("v6/plan") }
        return base.appendingPathComponent("api/v6/plan")
    }

    static func route(from origin: Coordinate, to destination: SavedStop, departure: Date = Date()) async throws -> ArchivedRoute {
        let target = destination.entrance ?? destination.point
        let raw = UserDefaults.standard.string(forKey: preferenceKey) ?? bundleEndpoint
        if raw.isEmpty { return try await RegionalTransit.route(from: origin, to: destination, departure: departure) }
        let url = try endpoint(raw)
        let effective = Date(timeIntervalSince1970: ceil(departure.timeIntervalSince1970 / 60) * 60)
        let deadline = destination.arriveByMillis.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        let arriveBy = deadline.map { $0 > effective } == true
        let date = arriveBy ? deadline! : effective
        var requestURL = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "fromPlace", value: "\(origin.lat),\(origin.lng)"),
            URLQueryItem(name: "toPlace", value: "\(target.lat),\(target.lng)"),
            URLQueryItem(name: "time", value: ISO8601DateFormatter().string(from: date)),
            URLQueryItem(name: "arriveBy", value: arriveBy ? "true" : "false"),
            URLQueryItem(name: "useRoutedTransfers", value: "true"),
            URLQueryItem(name: "detailedTransfers", value: "true"),
            URLQueryItem(name: "detailedLegs", value: "true"),
            URLQueryItem(name: "directModes", value: ""),
            URLQueryItem(name: "numItineraries", value: "3"),
            URLQueryItem(name: "maxItineraries", value: "3")
        ]
        let modes: [String: String] = [
            "BUS": "BUS,COACH,TROLLEYBUS", "SUBWAY": "SUBWAY", "TRAM": "TRAM", "LIGHT_RAIL": "TRAM",
            "TRAIN": "REGIONAL_RAIL,REGIONAL_FAST_RAIL,LONG_DISTANCE,HIGHSPEED_RAIL",
            "RAIL": "SUBWAY,SUBURBAN,TRAM,REGIONAL_RAIL,REGIONAL_FAST_RAIL,LONG_DISTANCE,HIGHSPEED_RAIL", "FERRY": "FERRY"
        ]
        if let pref = destination.routingTransitPref, let value = modes[pref.uppercased()] {
            items.append(URLQueryItem(name: "transitModes", value: value))
        }
        requestURL.queryItems = items
        guard let requestAddress = requestURL.url else { throw PlaybackError.invalidRoute }
        var request = URLRequest(url: requestAddress)
        request.timeoutInterval = 40
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "iOS"
        request.setValue("Mirage/\(version) (https://github.com/aviterima/Mirage)", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw TransitError("The transit service could not return a route. Check its address and coverage.")
        }
        guard response.expectedContentLength <= 4_000_000 else { throw TransitError("The transit response is too large.") }
        var data = Data()
        for try await byte in bytes {
            if data.count >= 4_000_000 { throw TransitError("The transit response is too large.") }
            data.append(byte)
        }
        try Task.checkCancellation()
        do { return try TransitResponse.parse(data, departure: departure, from: origin, to: target).archive() }
        catch let error as TransitError { throw error }
        catch { throw TransitError("The transit service returned an unreadable timetable. Check the MOTIS v6 service address.") }
    }
}
