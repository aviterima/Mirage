import SwiftUI
import MirageCore

@MainActor
struct TripForecastView: View {
    @ObservedObject var planner: SavedStopPlanner
    let model: ProofModel
    let live: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: TripForecast?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                let forecast = live ? snapshot : planner.forecast()
                if let forecast {
                    Section("Trip times") {
                        if let start = forecast.start { LabeledContent(live ? "Forecast from" : "Departure", value: clock(start)) }
                        if live { LabeledContent("Playback speed", value: forecast.scale.formatted() + "×") }
                        if let travel = forecast.totalTravel { LabeledContent(live ? "Remaining travel" : "Travel", value: duration(travel)) }
                        if let stay = forecast.totalStay { LabeledContent(live ? "Remaining stays" : "Stays", value: duration(stay)) }
                        LabeledContent("Estimated finish", value: forecast.finish.map(clock) ?? "Undetermined")
                    }
                    ForEach(Array(forecast.rows.enumerated()), id: \.offset) { _, row in
                        Section(row.leg.name) { details(row) }
                    }
                }
                if let error { Text(error).foregroundStyle(.secondary) }
                if !live {
                    Button(planner.preparing ? "Calculating…" : "Recalculate schedule") {
                        Task { await calculate(refresh: true) }
                    }.disabled(planner.preparing || !planner.complete || planner.kind == .place)
                }
            }.navigationTitle(live ? "Remaining schedule" : "Trip schedule")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { dismiss() } }
                .task {
                    if live {
                        while !Task.isCancelled {
                            guard model.running else { dismiss(); return }
                            snapshot = model.currentForecast()
                            do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        }
                    } else if planner.complete, !planner.preparing { await calculate(refresh: false) }
                }
        }
    }

    @ViewBuilder private func details(_ row: TripForecast.Row) -> some View {
        if let travel = row.travel, !row.atStop {
            let miles = row.leg.distance.map { " · " + String(format: "%.1f mi", $0 / 1609.344) } ?? ""
            LabeledContent("Travel", value: duration(travel) + miles)
        }
        if let arrival = row.arrival {
            LabeledContent(row.atStop ? "Playback arrival" : "Estimated arrival", value: clock(arrival))
        } else if row.atStop {
            Text("Playback is at this stop")
        }
        if row.leg.pinUnreachable { Text("The route ends too far from the destination pin to walk there.").foregroundStyle(.secondary) }
        if let target = row.leg.deadline {
            LabeledContent("Arrival target", value: clock(target))
            switch row.target {
            case .late(let seconds):
                Label((row.atStop ? "Playback arrived " : "Estimated ") + duration(seconds) + " late", systemImage: "clock.badge.exclamationmark")
                    .foregroundStyle(.orange)
            case .onTime: Text(row.atStop ? "Playback arrived on time" : "Estimated on time").foregroundStyle(.secondary)
            case .unknown, .pinUnreachable, .noTarget: EmptyView()
            }
        }
        if let stay = row.stay { LabeledContent(row.atStop ? "Remaining stay" : "Stay", value: duration(stay)) }
        else { Text("Stay until you leave") }
        if let leave = row.leave { LabeledContent("Estimated departure", value: clock(leave)) }
        if let constraint = row.constraint {
            switch constraint {
            case .routeNeeded: Text("Calculate the route to estimate this arrival.")
            case .openStay: Text("Arrival depends on when you leave the preceding stay.")
            case .paused: Text("Resume playback to estimate the remaining times.")
            case .outdatedTransit: Text("The scheduled connection has passed. Recalculate for a new departure.")
            }
        }
    }

    private func calculate(refresh: Bool) async {
        error = nil
        do { _ = try await planner.prepare(refresh: refresh) }
        catch is CancellationError { return }
        catch { self.error = error.localizedDescription }
    }
    private func clock(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
    private func duration(_ seconds: Double) -> String {
        if seconds > 0, seconds < 60 { return "<1 min" }
        let minutes = Int(ceil(max(0,seconds) / 60))
        if minutes >= 60 { return "\(minutes / 60) hr \(minutes % 60) min" }
        return "\(minutes) min"
    }
}
