import Foundation
import MirageCore

private func matchingVoicePlaces(_ name: String, in saved: [SavedScenario]) -> [SavedScenario] {
    saved.filter { item in
        item.kind == .place && item.dest?.isValid == true && ([item.name, item.destName] + item.aliases).contains {
            $0.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
    }
}

@MainActor
func handlePlannerVoice(_ command: TripVoiceCommand, planner: SavedStopPlanner, model: ProofModel) async -> String {
    InteractionReport.shared.event(.voice, .request)
    if command == .status { return model.playbackStatus + ". " + model.status }
    if command == .help {
        return "Add saved Home. Search for an address. Walk to Home then stay for ten minutes then drive to Work. Move stop two to position one. Remove stop two. Reverse stops. Save trip as Weekend. Pause. Resume. Leave now. Speed up to five times. Extend stay by two minutes. Undo last change. Stop simulation."
    }
    guard !model.busy, !model.stopping else { return "Wait for the current operation to finish." }

    switch command {
    case .status, .help: return model.playbackStatus
    case .saveAs(let title):
        let item = model.running ? planner.scenario(forActive: model.activeItineraryLegs, named: title) : planner.scenario(named: title)
        guard let item else { return "Finish planning the trip before saving it." }
        _ = await model.saveScenario(item)
        return model.status
    case .journey(let stops):
        return await appendVoiceJourney(stops, planner: planner, model: model)
    case .stop:
        guard model.canStop else { return "No output session to stop." }
        await model.stop()
        return model.status
    case .pause, .resume:
        guard model.running, model.canPause else { return "This session cannot pause or resume now." }
        if model.paused != (command == .pause) { model.pauseOrResume() }
        return model.playbackStatus
    case .leave:
        guard model.canLeaveStop else { return "There is no active stay to leave." }
        model.leaveStop()
        return model.playbackStatus
    case .skip:
        if model.canSkipTravel { model.skipTravel() }
        else if model.canLeaveStop { model.leaveStop() }
        else { return "There is no active leg to advance." }
        return model.playbackStatus
    case .extend(let minutes):
        if model.isPlayingItinerary {
            guard model.canLeaveStop else { return "There is no active stay to extend." }
            model.adjustStay(by: Double(minutes * 60))
            return model.playbackStatus
        }
        guard !model.running, let last = planner.stops.last, planner.stops.count >= 2 else { return "Add a destination or begin a stay first." }
        guard last.dwellMinutes + minutes <= 1440 else { return "A stay can be at most 24 hours." }
        planner.setDwell(last.dwellMinutes + minutes, at: planner.stops.count - 1)
        return "Stay extended at " + last.name
    case .stay(let minutes):
        guard !model.running, let last = planner.stops.last, planner.stops.count >= 2 else {
            return "Set a stay on a planned destination, or use Extend during a live stay."
        }
        planner.setDwell(minutes, at: planner.stops.count - 1)
        return "Stay set at " + last.name
    case .scale(let factor):
        guard model.canEditLiveItinerary else { return "Start an itinerary to change its speed." }
        model.setTimeScale(Double(factor))
        return "Playback speed: " + String(model.liveScale) + "×"
    case .undo:
        guard model.canUndoItineraryEdit else { return "There is no live itinerary edit to undo." }
        model.undoItineraryEdit()
        return model.playbackStatus
    case .reverse:
        guard !model.running, planner.stops.count >= 2 else { return "Reverse needs at least two planned stops and stopped playback." }
        planner.reverseStops()
        return "Stop order reversed."
    case .removeStop(let number):
        let index = number - 1
        guard !model.running, planner.stops.indices.contains(index) else { return "Choose a stop in the idle planner." }
        let removed = planner.stops[index]
        planner.remove(removed.id)
        return "Removed " + removed.name
    case .moveStop(let from, let to):
        let start = from - 1, end = to - 1
        guard !model.running, planner.stops.indices.contains(start), planner.stops.indices.contains(end) else { return "Choose two positions in the idle planner." }
        let stop = planner.stops[start]
        let increment = start < end ? 1 : -1
        for _ in 0..<abs(end - start) { planner.move(stop.id, by: increment) }
        return "Moved " + stop.name + " to position " + String(to)
    case .addPlace(let query):
        // Keep discovery and selecting an actual address separate. Never silently
        // pick the first remote candidate or append one to a live trip.
        guard !model.running else { return "A live trip accepts a saved place by name. Say “add saved” followed by its name." }
        planner.picking = planner.stops.isEmpty || planner.needsRealStart ? .start : .next
        planner.query = query
        planner.searchOtherPlaces()
        return "Choose the matching address."
    case .addSaved(let name):
        let matches = matchingVoicePlaces(name, in: model.saved)
        if matches.count != 1 {
            guard !model.running else { return "Use a unique saved place name or alias." }
            planner.picking = planner.stops.isEmpty || planner.needsRealStart ? .start : .next
            planner.query = name
            return matches.isEmpty ? "Choose a matching saved place." : "Select which saved place you mean."
        }
        let saved = matches[0]
        guard let choice = StopChoice(saved: saved) else { return "That place has no usable location." }
        if !model.running {
            guard planner.stops.count < 101 else { return "This plan already contains 100 destinations." }
            if planner.needsRealStart { planner.select(choice, for: .start) }
            else { planner.add(saved) }
            return "Added " + choice.name
        }
        return await appendToLiveTrip([choice], planner: planner, model: model)
    }
}

@MainActor
private func appendVoiceJourney(_ requests: [VoiceJourneyStop], planner: SavedStopPlanner, model: ProofModel) async -> String {
    guard !requests.isEmpty else { return "Name a destination." }
    let live = model.isPlayingItinerary
    guard live || (!model.running && !planner.stops.isEmpty && !planner.needsRealStart) else {
        return "Choose a starting point before adding a journey."
    }
    guard live || planner.stops.count + requests.count <= 101 else { return "A plan supports up to 100 destinations." }
    var choices: [StopChoice] = []
    for request in requests {
        let matches = matchingVoicePlaces(request.name, in: model.saved)
        var choice: StopChoice
        if matches.count == 1, let saved = StopChoice(saved: matches[0]) { choice = saved }
        else if matches.isEmpty, let point = SavedStopPlanner.parseCoordinate(request.name) {
            choice = StopChoice(name: request.name, point: point)
        } else {
            return matches.isEmpty ? "Save “\(request.name)” as a place first, or use its coordinates. The trip is unchanged."
                                 : "Several saved places match “\(request.name)”. Use a unique name or alias."
        }
        if choice.stop.mode != request.mode { choice.stop.frozenRoute = nil }
        choice.stop.mode = request.mode
        choice.stop.avgMph = request.mode.plannerSpeed
        choice.stop.ownRoutingPreferences = true
        if let minutes = request.minutes { choice.stop.dwellMinutes = minutes; choice.stop.stayUntilLeave = false }
        choices.append(choice)
    }
    if live {
        return await appendToLiveTrip(choices, planner: planner, model: model)
    }
    for choice in choices { planner.append(choice) }
    return "Added " + choices.map(\.name).joined(separator: " → ")
}

@MainActor
private func appendToLiveTrip(_ choices: [StopChoice], planner: SavedStopPlanner, model: ProofModel) async -> String {
    guard model.canEditLiveItinerary, let id = model.liveItineraryID, let origin = model.endOfItinerary else {
        return "This session cannot add destinations now."
    }
    do {
        let legs = try await planner.liveLegs(from: origin, stops: choices)
        guard model.canEditLiveItinerary, model.liveItineraryID == id, model.endOfItinerary == origin else {
            return "The trip changed. Review the destinations again."
        }
        model.appendItinerary(legs)
        return model.playbackStatus
    } catch { return "Could not route the journey. " + error.localizedDescription }
}
