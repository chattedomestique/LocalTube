import Foundation

// How the shell treats each DownloadEvent (PLAN D13, PS-09, PL-05).

func runDownloadEventPlanTests() {
    let id = UUID()

    suite("DownloadEventPlan: progress stays a single cheap tick")
    do {
        let plan = DownloadEventPlan(.progress(id, 0.42))
        checkEqual(plan.immediate, .progress(videoId: id, progress: 0.42))
        check(plan.refreshVideoId == nil, "no per-video refresh for a tick")
        check(plan.countsChanged)
    }

    suite("DownloadEventPlan: completion refreshes only that video (no full snapshot)")
    do {
        let plan = DownloadEventPlan(.completed(id))
        checkEqual(plan.immediate, .completed(videoId: id))
        checkEqual(plan.refreshVideoId, id)
        check(plan.countsChanged)
    }

    suite("DownloadEventPlan: error refreshes that video too")
    do {
        let plan = DownloadEventPlan(.error(id, "Video unavailable"))
        checkEqual(plan.immediate, .error(videoId: id, message: "Video unavailable"))
        checkEqual(plan.refreshVideoId, id)
        check(plan.countsChanged)
    }

    suite("DownloadEventPlan: paused is NEVER an error and never a toast")
    do {
        let plan = DownloadEventPlan(.paused(id))
        check(plan.immediate == nil, "no downloadError / downloadCompleted / progress event at all")
        checkEqual(plan.refreshVideoId, id, "the UI is refreshed (queued, progress kept)")
        check(plan.countsChanged)
        // Whatever the event, only `.error` produces an error event.
        let events: [DownloadEvent] = [.progress(id, 0), .completed(id), .paused(id), .error(id, "x")]
        let errorEvents = events.map(DownloadEventPlan.init).filter {
            if case .error? = $0.immediate { return true } else { return false }
        }
        checkEqual(errorEvents.count, 1)
    }
}
