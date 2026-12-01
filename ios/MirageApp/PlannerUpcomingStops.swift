import SwiftUI
import MirageCore

struct UpcomingStopEdit: Identifiable {
    let id = UUID()
    let session: UUID
    let boundary: Int
    let revision: UInt64
    let anchor: Coordinate
    let currentName: String
    let rows: [StopChoice]
    let previous: [String: ItineraryLeg]

    @MainActor init?(planner: SavedStopPlanner, session: UUID, revision: UInt64, legs: [ItineraryLeg], after boundary: Int) {
        guard legs.indices.contains(boundary), let end = legs[boundary].endPoint else { return nil }
        self.session = session; self.revision = revision; self.boundary = boundary
        anchor = end; currentName = legs[boundary].name
        let future = Array(legs.dropFirst(boundary + 1))
        rows = future.compactMap { planner.editableStop(for: $0) }
        guard rows.count == future.count else { return nil }
        previous = Dictionary(uniqueKeysWithValues: zip(rows.map(\.id), future))
    }

    @MainActor
    func prepare(_ edited: [StopChoice], planner: SavedStopPlanner, departure: Date?,
                 scale: Double = 1) async throws -> [ItineraryLeg] {
        guard edited.count <= rows.count, Set(edited.map(\.id)).count == edited.count else { throw PlannerIssue.edited }
        var origin = anchor, projected = departure
        let rate = max(1, scale)
        var timingChanged = false
        var result: [ItineraryLeg] = []
        for (index, item) in edited.enumerated() {
            try Task.checkCancellation()
            guard let saved = previous[item.id], let before = rows.first(where: { $0.id == item.id }) else {
                throw PlannerIssue.edited
            }
            let sameOrigin = saved.points.first == origin
            if rows[index].id != item.id { timingChanged = true }
            let sameTravel = sameOrigin && item.stop.mode == before.stop.mode &&
                item.point == before.point && item.stop.entrance == before.stop.entrance &&
                item.stop.avgMph == before.stop.avgMph && item.stop.arriveByMillis == before.stop.arriveByMillis &&
                item.stop.routingTransitPref == before.stop.routingTransitPref
            let compiled: ItineraryLeg
            if sameTravel && (item.stop.mode != .transit || !timingChanged) {
                if item == before { compiled = saved }
                else {
                    var request = item.stop; request.frozenRoute = nil
                    compiled = ItineraryLeg(name: item.name, points: saved.points, travelSeconds: saved.travelSeconds,
                        dwellSeconds: Double(item.dwellMinutes) * 60, stayUntilLeave: item.stop.stayUntilLeave,
                        mode: item.stop.mode, realism: item.stop.routingRealism ?? saved.realism, segments: saved.segments,
                        arrivalActivity: item.stop.arrivalActivity, entrance: item.stop.entrance, destination: item.point,
                        motion: saved.motion, requestedStop: request)
                }
            } else {
                var input = item
                if !sameOrigin || item.point != before.point || item.stop.entrance != before.stop.entrance ||
                    item.stop.mode != before.stop.mode || item.stop.arriveByMillis != before.stop.arriveByMillis {
                    input.stop.frozenRoute = nil
                }
                if item.stop.mode == .transit && projected == nil {
                    throw UpcomingStopError("Resume playback or leave the indefinite stay before replanning a scheduled transit leg.")
                }
                guard let routed = try await planner.liveLegs(from: origin, stops: [input], departure: projected ?? Date()).first,
                      routed.points.first == origin else { throw PlannerIssue.unusableGeometry }
                compiled = routed
            }
            if compiled != saved { timingChanged = true }
            result.append(compiled)
            guard let end = compiled.endPoint else { throw PlannerIssue.unusableGeometry }
            origin = end
            projected = compiled.stayUntilLeave ? nil : projected?.addingTimeInterval((compiled.travelSeconds + compiled.dwellSeconds) / rate)
        }
        return result
    }
}

private struct UpcomingStopError: LocalizedError {
    var errorDescription: String? { reason }
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

@MainActor
struct PlannerUpcomingStops: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var planner: SavedStopPlanner
    @ObservedObject var model: ProofModel
    let snapshot: UpcomingStopEdit
    @State private var items: [StopChoice]
    @State private var editing: StopChoice?
    @State private var preparing = false
    @State private var message: String?
    @State private var work: Task<Void, Never>?

    init(planner: SavedStopPlanner, model: ProofModel, snapshot: UpcomingStopEdit) {
        self.planner = planner; self.model = model; self.snapshot = snapshot
        _items = State(initialValue: snapshot.rows)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Current leg") { Text(snapshot.currentName) }
                Section("Upcoming stops") {
                    if items.isEmpty { Text("The trip will finish at the current destination.").foregroundStyle(.secondary) }
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(item.name)
                                Text(item.stop.mode.plannerTitle + " · " + (item.stop.stayUntilLeave ? "Stay until I leave" : "\(item.dwellMinutes) min stay"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Menu {
                                Button("Change place or settings") { editing = item }
                                Button("Move up") { items.swapAt(index, index - 1) }.disabled(index == 0)
                                Button("Move down") { items.swapAt(index, index + 1) }.disabled(index + 1 == items.count)
                                Button("Remove", role: .destructive) { items.remove(at: index) }
                            } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                            .accessibilityLabel("Edit upcoming \(item.name)")
                        }
                    }
                    .onMove { items.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { items.remove(atOffsets: $0) }
                }.disabled(preparing || !current)
                if !current { Text("The trip advanced or another edit was applied. Close and reopen upcoming stops to edit the current route.") }
                if let message { Text(message).foregroundStyle(.secondary) }
                if preparing { ProgressView("Preparing changes…") }
            }
            .navigationTitle("Upcoming stops").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { work?.cancel(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply() }.disabled(items == snapshot.rows || !current || preparing)
                }
            }
            .sheet(item: $editing) { choice in
                PlannerStopEditor(choice: choice, editCoordinates: true) { updated in
                    if let i = items.firstIndex(where: { $0.id == updated.id }) { items[i] = updated }
                    editing = nil
                }
            }
            .onDisappear { work?.cancel() }
        }
    }

    private var current: Bool {
        model.canEditLiveItinerary && model.liveItineraryID == snapshot.session &&
        model.liveEditBoundary == snapshot.boundary && model.livePlanRevision == snapshot.revision
    }

    private func apply() {
        guard current, !preparing else { return }
        let edit = items
        preparing = true; message = nil
        work = Task {
            defer { preparing = false }
            do {
                let legs = try await snapshot.prepare(edit, planner: planner, departure: model.liveNextDeparture, scale: model.liveScale)
                try Task.checkCancellation()
                guard current, model.updateUpcomingItinerary(legs, after: snapshot.boundary, revision: snapshot.revision) else {
                    throw PlannerIssue.edited
                }
                dismiss()
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
