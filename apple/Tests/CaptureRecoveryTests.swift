import AVFoundation
import AudioToolbox
import Foundation

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func require(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) throws {
    if !condition { throw Failure(description: "line \(line) \(message())") }
}

private struct Interruption {
    let began: Date
    let ended: Date
    let foreground: Date

    init(_ began: String, _ ended: String, _ foreground: String) throws {
        self.began = try Date(began, strategy: .iso8601)
        self.ended = try Date(ended, strategy: .iso8601)
        self.foreground = try Date(foreground, strategy: .iso8601)
    }
}

private func replay(_ events: [Interruption], prolonged: Bool) throws {
    let origin = ContinuousClock.now
    var recovery = CaptureRecovery()
    recovery.started(at: origin)
    recovery.check(at: origin, lastFrame: origin)
    for (index, event) in events.enumerated() {
        let began = origin + .seconds(event.began.timeIntervalSince(events[0].began))
        let ended = began + .seconds(event.ended.timeIntervalSince(event.began))
        let hold = prolonged ? Int(event.foreground.timeIntervalSince(event.ended)) : 10
        recovery.check(at: began, lastFrame: began)
        try require(recovery.phase == .recording && recovery.attempts == 0, "bad state before interruption")
        recovery.pause(at: began, waitForSystem: true)
        recovery.pause(at: began, waitForSystem: true)
        recovery.pause(at: began, waitForSystem: false)
        recovery.check(at: ended, lastFrame: began)
        try require(recovery.phase == .awaitingSystem && recovery.deadline == nil, "duplicate pause lost system wait")
        try require(!recovery.tryActivation(at: ended), "activated before permission")
        try require(recovery.recommendation(true, at: ended), "system permission ignored")
        try require(!recovery.recommendation(true, at: ended), "duplicate recommendation accepted")

        let delays = [1, 3, 6, 12, 24, 30]
        var elapsed = 0
        var attempt = 0
        while true {
            let now = ended + .seconds(elapsed)
            attempt += 1
            try require(recovery.phase == .retry && recovery.deadline == now, "wrong deadline for attempt \(attempt)")
            if attempt > 1 {
                try require(!recovery.tryActivation(at: now - .nanoseconds(1)), "early retry \(attempt)")
            }
            try require(recovery.tryActivation(at: now), "lost retry \(attempt)")
            recovery.offer(at: now, from: .foreground)
            recovery.check(at: now, lastFrame: nil)
            try require(!recovery.tryActivation(at: now), "duplicate activation \(attempt)")
            try require(recovery.phase == .checking && recovery.attempts == attempt, "activation counted as PCM")
            if elapsed >= hold {
                try require(attempt >= 4 && elapsed < hold + 30, "recovery outside retry budget")
                recovery.check(at: now + .milliseconds(50), lastFrame: now + .milliseconds(40))
                recovery.offer(at: now + .milliseconds(60), from: .foreground)
                try require(recovery.phase == .recording && recovery.attempts == 0, "PCM did not reset retries")
                try require(!recovery.tryActivation(at: now + .seconds(1)), "retry while recording")
                print("  history \(index + 1) failed_at_s=[0,1,4] hold_s=\(hold) activation=\(attempt) elapsed_s=\(elapsed)")
                break
            }
            recovery.failed(at: now)
            recovery.failed(at: now + .milliseconds(1))
            elapsed += delays[min(attempt, delays.count) - 1]
        }
    }
}

private func backgroundWithoutAdvice(_ events: [Interruption]) throws {
    for (index, event) in events.enumerated() {
        let began = ContinuousClock.now
        let ended = began + .seconds(event.ended.timeIntervalSince(event.began))
        let wait = Int(event.foreground.timeIntervalSince(event.ended))
        let foreground = ended + .seconds(wait)
        var recovery = CaptureRecovery()
        recovery.started(at: began)
        recovery.check(at: began, lastFrame: began)
        recovery.pause(at: began, waitForSystem: true)
        recovery.offer(at: ended, from: .system)
        var backoff = recovery
        for offset in [0, 1, 4, 10, 22, 46] {
            let now = ended + .seconds(offset)
            try require(backoff.tryActivation(at: now), "allowed retry missing")
            backoff.failed(at: now)
        }
        for (offset, pending) in [(0, recovery), (76, backoff)] {
            var watch = pending
            let attempts = watch.attempts
            let due = ended + .seconds(offset)
            try require(watch.deadline == due, "unexpected pre-background deadline")
            try require(!watch.tryActivation(at: due, application: .background), "activated in background")
            try require(watch.phase == .awaitingSystem && watch.deadline == nil, "background retained retry timer")
            watch.offer(at: due, from: .system)
            for second in stride(from: offset, to: wait, by: 30) {
                let now = ended + .seconds(second)
                watch.check(at: now, lastFrame: nil)
                try require(!watch.tryActivation(at: now, application: .background), "background reactivated")
                try require(watch.phase == .awaitingSystem && watch.deadline == nil && watch.attempts == attempts,
                            "background consumed attempt or scheduled timer")
            }
            try require(!watch.tryActivation(at: foreground), "activated without foreground offer")
            watch.offer(at: foreground, from: .foreground)
            try require(watch.tryActivation(at: foreground), "foreground offer did not activate")
            watch.check(at: foreground, lastFrame: nil)
            try require(watch.phase == .checking && watch.attempts == attempts + 1, "false foreground recovery")
            let fresh = foreground + .milliseconds(100)
            watch.check(at: fresh, lastFrame: fresh)
            try require(watch.phase == .recording && watch.attempts == 0, "foreground PCM ignored")
        }
        print("  watch \(index + 1) wait_s=\(wait) without_advice_activations=0 foreground_pcm=true")
    }
}

private func interruptedWatch(at now: CaptureRecovery.Instant) -> CaptureRecovery {
    var recovery = CaptureRecovery()
    recovery.started(at: now)
    recovery.check(at: now, lastFrame: now)
    recovery.pause(at: now, waitForSystem: true)
    return recovery
}

private func backgroundResume() throws {
    let start = ContinuousClock.now
    let end = start + .seconds(2)
    for state in [CaptureRecovery.ApplicationState.background, .inactive] {
        var watch = interruptedWatch(at: start)
        try require(watch.recommendation(true, at: end), "lost positive recommendation")
        for offset in [0, 1, 4, 10] {
            let now = end + .seconds(offset)
            try require(!watch.tryActivation(at: now - .nanoseconds(1), application: state), "retry before deadline")
            try require(watch.tryActivation(at: now, application: state), "no automatic attempt in \(state)")
            watch.check(at: now, lastFrame: start)
            try require(watch.phase == .checking, "stale frame confirmed automatic recovery")
            if offset < 10 { watch.failed(at: now) }
        }
        let fresh = end + .milliseconds(10_120)
        watch.check(at: fresh, lastFrame: fresh)
        try require(watch.phase == .recording && watch.attempts == 0, "fresh background PCM ignored")
        watch.pause(at: fresh, waitForSystem: true)
        try require(!watch.tryActivation(at: fresh, application: state), "prior advice leaked into second interruption")
        try require(watch.recommendation(false, at: fresh), "missing second recommendation")
        watch.offer(at: fresh, from: .system)
        try require(watch.phase == .needsUser && !watch.tryActivation(at: fresh, application: state),
                    "automatic resume overrode refusal")
    }
}

private func backgroundGates() throws {
    let start = ContinuousClock.now
    var unconfirmed = CaptureRecovery()
    unconfirmed.started(at: start)
    unconfirmed.pause(at: start, waitForSystem: true)
    try require(unconfirmed.recommendation(true, at: start), "missing recommendation")
    try require(!unconfirmed.tryActivation(at: start, application: .background), "cold background recording")
    var denied = interruptedWatch(at: start)
    try require(denied.recommendation(true, at: start) && denied.tryActivation(at: start, application: .background),
                "no attempt after system release")
    var stopped = denied
    stopped.stop()
    stopped.failed(at: start)
    stopped.check(at: start, lastFrame: start)
    stopped.offer(at: start, from: .system)
    try require(stopped.phase == .off && stopped.deadline == nil, "background callback after stop")
    var transient = denied
    transient.failed(at: start)
    let raised = start + .milliseconds(50)
    transient.offer(at: raised, from: .foreground)
    try require(transient.tryActivation(at: raised), "foreground stayed behind background delay")
    transient.failed(at: raised)
    transient.offer(at: raised, from: .foreground)
    try require(!transient.tryActivation(at: raised), "duplicate foreground bypassed backoff")
    denied.failed(at: start, backgroundDenied: true, permanent: true)
    let later = start + .seconds(300)
    try require(denied.phase == .awaitingSystem && denied.deadline == nil, "kept polling after OS rejection")
    denied.offer(at: later, from: .system)
    try require(!denied.tryActivation(at: later, application: .background), "old signal overrode OS rejection")
    denied.offer(at: later, from: .foreground)
    try require(denied.tryActivation(at: later), "foreground failed to retry after background rejection")
}

private func backgroundRetryAfterAdvice() throws {
    let now = ContinuousClock.now
    var watch = interruptedWatch(at: now)
    try require(watch.recommendation(true, at: now) && watch.tryActivation(at: now, application: .background),
                "first system release ignored")
    watch.failed(at: now, backgroundDenied: true)
    var denied = watch
    try require(denied.recommendation(false, at: now) && denied.phase == .needsUser, "missed late denial")
    try require(!denied.tryActivation(at: now, application: .background), "overrode late denial")
    var stopped = watch
    stopped.stop()
    try require(!stopped.recommendation(true, at: now) && stopped.phase == .off, "reopened stopped session")
    try require(watch.deadline == now + .seconds(1) && watch.recommendation(true, at: now), "new advice was ignored")
    try require(!watch.tryActivation(at: now, application: .background), "advice caused a retry loop")
    let due = now + .seconds(1)
    try require(watch.tryActivation(at: due, application: .background), "missing fresh background attempt")
    watch.check(at: due, lastFrame: due)
    try require(watch.phase == .recording && !watch.recommendation(false, at: due), "old advice affected new input")
}

private func boundedBackgroundFailures() throws {
    let start = ContinuousClock.now
    for state in [CaptureRecovery.ApplicationState.background, .inactive] {
        for rejected in [true, false] {
            var watch = interruptedWatch(at: start)
            try require(watch.recommendation(true, at: start), "missing permission")
            for offset in [0, 1, 4, 10] {
                let instant = start + .seconds(offset)
                try require(watch.tryActivation(at: instant, application: state), "lost retry \(offset)")
                watch.failed(at: instant, backgroundDenied: rejected)
                for _ in 0..<20 {
                    watch.offer(at: instant, from: .system)
                    try require(!watch.tryActivation(at: instant, application: state), "notification bypassed delay")
                }
            }
            let later = start + .seconds(600)
            try require(watch.phase == .awaitingSystem && watch.deadline == nil && watch.attempts == 4,
                        "exhausted background budget kept polling")
            try require(!watch.tryActivation(at: later, application: state), "timer revived exhausted session")
            watch.offer(at: later, from: .foreground)
            try require(watch.tryActivation(at: later), "real foreground could not retry")
        }
    }
}

private func stalledBackgroundBudget() throws {
    let start = ContinuousClock.now
    var watch = interruptedWatch(at: start)
    try require(watch.recommendation(true, at: start), "no advice")
    for offset in [0, 5] {
        let instant = start + .seconds(offset)
        try require(watch.tryActivation(at: instant, application: .background), "missing engine attempt")
        watch.check(at: instant + .seconds(4), lastFrame: nil)
    }
    try require(watch.deadline == nil && watch.phase == .awaitingSystem, "silent engine kept polling")
    var late = interruptedWatch(at: start)
    try require(late.recommendation(true, at: start) && late.tryActivation(at: start, application: .background),
                "missing first attempt")
    late.failed(at: start)
    try require(!late.tryActivation(at: start + .seconds(90), application: .background) && late.deadline == nil,
                "suspended timer restarted expired retry window")
    try require(late.recommendation(true, at: start + .seconds(91)), "fresh system opportunity lost")
    try require(late.tryActivation(at: start + .seconds(91), application: .background), "fresh retry not accepted")
}

private func revisedAdvice() throws {
    let start = ContinuousClock.now
    let later = start + .seconds(6)
    var watch = interruptedWatch(at: start)
    try require(watch.recommendation(false, at: start), "denial lost")
    for trigger in [CaptureRecovery.Trigger.foreground, .system] {
        watch.offer(at: later, from: trigger)
        try require(!watch.tryActivation(at: later), "generic event overrode negative advice")
    }
    var reset = watch
    reset.pause(at: start, waitForSystem: false, requiresAction: true)
    reset.pause(at: start, waitForSystem: true)
    try require(!reset.recommendation(true, at: later) && reset.phase == .needsUser, "service reset bypassed")
    var ended = watch
    ended.stop()
    try require(!ended.recommendation(true, at: later) && ended.phase == .off, "stop bypassed")
    try require(watch.recommendation(true, at: later), "new system recommendation discarded")
    try require(watch.tryActivation(at: later, application: .background), "new permission did not allow recovery")
    watch.check(at: later, lastFrame: start)
    try require(watch.phase == .checking, "stale frame recovered stalled capture")
    watch.check(at: later, lastFrame: later)
    try require(watch.phase == .recording, "revised advice did not reach actual PCM")
}

private func delayedActivationNotice() throws {
    let now = ContinuousClock.now
    var watch = interruptedWatch(at: now)
    try require(watch.canUseActivationNotice, "ignored fresh session activation")
    watch.offer(at: now, from: .system)
    try require(watch.tryActivation(at: now, application: .inactive), "initial inactive offer missing")
    watch.failed(at: now)
    try require(!watch.canUseActivationNotice, "own activation could rearm failed engine")
    let retry = now + .seconds(1)
    try require(!watch.tryActivation(at: retry, application: .background) && !watch.canUseActivationNotice,
                "delayed engine notification could reopen background wait")
    try require(watch.recommendation(true, at: retry) && watch.tryActivation(at: retry, application: .background),
                "real system advice did not supersede waiting")
    watch.stop()
    try require(!watch.canUseActivationNotice, "activation notice after stop")
}

private func engineStopAndForegroundEntry() throws {
    let now = ContinuousClock.now
    var watch = CaptureRecovery()
    watch.started(at: now)
    watch.check(at: now, lastFrame: now)
    watch.pause(at: now, waitForSystem: false)
    try require(watch.canRepairInput, "stopped engine lost its one local repair")
    for offset in [0, 1, 4, 10] {
        let instant = now + .seconds(offset)
        try require(watch.tryActivation(at: instant, application: .background), "engine failure lost retry")
        watch.failed(at: instant)
        try require(!watch.canRepairInput, "failed engine was retained for another local repair")
    }
    try require(watch.phase == .awaitingSystem && watch.deadline == nil, "engine kept retrying")
    let entry = now + .seconds(11)
    watch.offer(at: entry, from: .foreground)
    try require(!watch.tryActivation(at: entry, application: .inactive), "activated on an inactive transition")
    let due = entry + .milliseconds(200)
    try require(watch.deadline == due, "foreground entry slept through its activation window")
    try require(watch.tryActivation(at: due), "missed activation after entry without active notification")
    watch.check(at: due, lastFrame: now)
    try require(watch.phase == .checking, "old stream counted after engine stop")
    watch.check(at: due, lastFrame: due)
    try require(watch.phase == .recording, "foreground restart not confirmed")
}

private func foregroundThenStall() throws {
    let start = ContinuousClock.now
    var watch = interruptedWatch(at: start)
    let active = start + .seconds(10)
    watch.offer(at: active, from: .foreground)
    try require(watch.tryActivation(at: active), "foreground activation missing")
    for second in 0...6 {
        let instant = active + .seconds(second)
        watch.check(at: instant, lastFrame: instant)
    }
    let stall = active + .seconds(10)
    watch.check(at: stall, lastFrame: active + .seconds(6))
    try require(watch.canRepairInput && watch.tryActivation(at: stall, application: .background),
                "missing earlier advice disabled live stream repair")
    try require(watch.recommendation(false, at: stall) && watch.phase == .needsUser,
                "repair discarded outstanding denial")
}

private func backgroundStall() throws {
    let start = ContinuousClock.now
    var watch = CaptureRecovery()
    watch.started(at: start)
    watch.check(at: start, lastFrame: start)
    let stall = start + .seconds(4)
    watch.check(at: stall, lastFrame: start)
    try require(watch.canRepairInput, "active engine was discarded on first timeout")
    try require(watch.tryActivation(at: stall, application: .background), "stalled active input was abandoned")
    let timeout = stall + .seconds(4)
    watch.check(at: timeout, lastFrame: nil)
    try require(!watch.canRepairInput, "repeated tap repair without PCM")
    try require(watch.deadline == timeout + .seconds(1), "no-PCM retry missing")
    watch.pause(at: timeout, waitForSystem: true)
    try require(!watch.tryActivation(at: timeout + .seconds(1), application: .background), "interruption lost")
    watch.pause(at: timeout, waitForSystem: false, requiresAction: true)
    try require(!watch.recommendation(true, at: timeout) && watch.phase == .needsUser, "media reset lost")
}

private func foregroundRace() throws {
    let start = ContinuousClock.now
    let scene = start + .seconds(1)
    for state in [CaptureRecovery.ApplicationState.inactive, .background] {
        var watch = interruptedWatch(at: start)
        watch.offer(at: scene, from: .foreground)
        try require(!watch.tryActivation(at: scene, application: state), "scene forced activation in \(state)")
        let first = scene + .milliseconds(200)
        try require(watch.deadline == first && watch.attempts == 0, "early scene lost its recheck")
        let native = scene + .milliseconds(50)
        watch.offer(at: native, from: .foreground)
        try require(!watch.tryActivation(at: native, application: state) && watch.deadline == first,
                    "duplicate scene consumed a recheck")
        var notified = watch
        try require(notified.tryActivation(at: native), "native active waited for the poll")
        notified.offer(at: native, from: .foreground)
        try require(!notified.tryActivation(at: native), "duplicate foreground started two engines")
        notified.check(at: first, lastFrame: start)
        try require(notified.phase == .checking && notified.attempts == 1, "stale PCM after native activation")
        notified.check(at: first, lastFrame: first)
        try require(notified.phase == .recording && notified.attempts == 0, "new PCM did not confirm recovery")

        var polled = watch
        try require(polled.tryActivation(at: first), "missed active state without a second notification")
        for elapsed in [200, 700, 1_700, 3_700] {
            let due = scene + .milliseconds(elapsed)
            try require(watch.deadline == due, "wrong foreground check deadline at \(elapsed) ms")
            try require(!watch.tryActivation(at: due, application: state), "poll activated while \(state)")
        }
        try require(watch.phase == .awaitingSystem && watch.deadline == nil && watch.attempts == 0,
                    "foreground checks did not stop")
        let late = scene + .seconds(60)
        watch.offer(at: late, from: .foreground)
        try require(watch.tryActivation(at: late), "late native active did not restart recovery")
    }
}

private func inactiveResume() throws {
    let now = ContinuousClock.now
    for trigger in [CaptureRecovery.Trigger.user, .system] {
        var watch = interruptedWatch(at: now)
        if trigger == .user {
            watch.pause(at: now, waitForSystem: false, requiresAction: true)
        }
        var background = watch
        background.offer(at: now, from: trigger)
        try require(!background.tryActivation(at: now, application: .background) && background.deadline == nil,
                    "\(trigger) forced background activation")
        watch.offer(at: now, from: trigger)
        try require(watch.tryActivation(at: now, application: .inactive), "\(trigger) lost while inactive")
        watch.offer(at: now, from: .foreground)
        watch.check(at: now, lastFrame: nil)
        try require(watch.phase == .checking && watch.attempts == 1, "inactive attempt counted as input")
        let timeout = now + .seconds(4)
        watch.check(at: timeout, lastFrame: nil)
        let retry = timeout + .seconds(1)
        try require(watch.deadline == retry, "missing first frame bypassed retry delay")
        try require(!watch.tryActivation(at: retry, application: .inactive) && watch.attempts == 1,
                    "inactive permission survived a failed attempt")
        try require(!watch.tryActivation(at: retry + .milliseconds(200), application: .background)
                    && watch.deadline == nil, "background kept checking after timeout")
    }
    var pending = interruptedWatch(at: now)
    pending.offer(at: now, from: .foreground)
    try require(!pending.tryActivation(at: now, application: .inactive), "expected pending foreground")
    let allowed = now + .milliseconds(20)
    pending.offer(at: allowed, from: .system)
    try require(pending.tryActivation(at: allowed, application: .inactive), "system release lost during recheck")
}

private func interruptedBeforePCM() throws {
    let now = ContinuousClock.now
    var watch = interruptedWatch(at: now)
    watch.offer(at: now, from: .foreground)
    try require(watch.tryActivation(at: now), "initial recovery missing")
    let interrupted = now + .milliseconds(10)
    watch.pause(at: interrupted, waitForSystem: true)
    let retry = interrupted + .seconds(1)
    for offset in [0, 100, 500, 999] {
        let early = interrupted + .milliseconds(offset)
        watch.pause(at: early, waitForSystem: true)
        watch.failed(at: early)
        watch.check(at: early, lastFrame: early)
        try require(watch.phase == .awaitingSystem && watch.deadline == nil, "late callback escaped interruption")
        watch.offer(at: early, from: .system)
        watch.offer(at: early, from: .foreground)
        try require(watch.deadline == retry && !watch.tryActivation(at: early), "interruption bypassed backoff")
    }
    try require(watch.tryActivation(at: retry) && watch.attempts == 2, "lost retry after reentrant interruption")
    watch.check(at: retry, lastFrame: interrupted)
    try require(watch.phase == .checking, "previous attempt supplied first frame")
    watch.pause(at: retry, waitForSystem: true)
    watch.offer(at: retry, from: .system)
    try require(watch.deadline == retry + .seconds(3), "second interruption reset backoff")
    let next = retry + .seconds(3)
    try require(watch.tryActivation(at: next), "second retry missing")
    watch.check(at: next, lastFrame: next)
    try require(watch.phase == .recording && watch.attempts == 0, "fresh PCM failed to clear backoff")
}

private func lateDenial() throws {
    let start = ContinuousClock.now
    let active = start + .seconds(1)
    let fresh = active + .milliseconds(100)
    for trigger in [CaptureRecovery.Trigger.system, .foreground] {
        var watch = interruptedWatch(at: start)
        watch.offer(at: active, from: trigger)
        try require(watch.tryActivation(at: active), "missing ended locked foreground recovery")
        watch.check(at: active, lastFrame: start)
        try require(watch.phase == .checking, "old input counted during pending interruption")
        var checking = watch
        try require(checking.recommendation(false, at: fresh), "denial ignored before first PCM")
        checking.check(at: fresh, lastFrame: fresh)
        try require(checking.phase == .needsUser, "PCM overrode denial")
        watch.check(at: fresh, lastFrame: fresh)
        try require(watch.phase == .recording, "missing ended blocked fresh PCM")
        var permitted = watch
        try require(permitted.recommendation(true, at: fresh) && permitted.phase == .recording,
                    "late permission interrupted recording")
        try require(!permitted.recommendation(false, at: fresh), "resolved interruption accepted stale denial")
        let late = fresh + .seconds(1)
        try require(watch.recommendation(false, at: late), "lost denial after automatic PCM")
        watch.offer(at: late, from: .foreground)
        watch.offer(at: late, from: .system)
        watch.check(at: late, lastFrame: late)
        try require(watch.phase == .needsUser && watch.deadline == nil && !watch.tryActivation(at: late),
                    "active notification bypassed late denial")
        watch.offer(at: late, from: .user)
        try require(watch.tryActivation(at: late) && watch.phase == .checking, "explicit resume rejected")
    }
}

private func manualResumeBeforeRecommendation() throws {
    let start = ContinuousClock.now
    let active = start + .seconds(1)
    let fresh = active + .milliseconds(100)
    for trigger in [CaptureRecovery.Trigger.user, .foreground] {
        var watch = interruptedWatch(at: start)
        watch.offer(at: active, from: trigger)
        try require(watch.tryActivation(at: active), "missing activation for \(trigger)")
        if trigger == .foreground { watch.offer(at: active, from: .user) }
        var checking = watch
        try require(!checking.recommendation(false, at: active) && checking.phase == .checking,
                    "old denial cancelled manual start before PCM")
        watch.check(at: fresh, lastFrame: fresh)
        try require(!watch.recommendation(false, at: fresh) && watch.phase == .recording,
                    "old denial paused manual recording")
        watch.pause(at: fresh, waitForSystem: true)
        try require(watch.recommendation(false, at: fresh) && watch.phase == .needsUser,
                    "manual action suppressed the next interruption")
    }
}

private func stoppedBeforeRecommendation() throws {
    let start = ContinuousClock.now
    let late = start + .seconds(10)
    for allowed in [false, true] {
        var watch = interruptedWatch(at: start)
        watch.stop()
        try require(!watch.recommendation(allowed, at: late), "stopped session consumed recommendation")
        watch.offer(at: late, from: .foreground)
        try require(watch.phase == .off && watch.deadline == nil && !watch.tryActivation(at: late),
                    "late recommendation revived stopped session")
    }
}

private func missingFrames() throws {
    var now = ContinuousClock.now
    var recovery = CaptureRecovery()
    recovery.started(at: now)
    for (attempt, delay) in [0, 1, 3, 6, 12].enumerated() {
        let timeout = now + .seconds(4)
        recovery.check(at: timeout - .nanoseconds(1), lastFrame: nil)
        try require(recovery.phase == .checking && recovery.deadline == timeout, "missing input treated as progress")
        recovery.check(at: timeout, lastFrame: nil)
        let due = timeout + .seconds(delay)
        try require(recovery.phase == .retry && recovery.deadline == due && recovery.attempts == attempt,
                    "no-PCM timeout did not preserve backoff")
        try require(recovery.tryActivation(at: due), "timeout did not rearm")
        now = due
    }
    recovery.check(at: now, lastFrame: now - .seconds(4))
    try require(recovery.phase == .checking, "expired frame confirmed recovery")
    let fresh = now + .milliseconds(100)
    recovery.check(at: fresh, lastFrame: fresh)
    try require(recovery.phase == .recording && recovery.attempts == 0, "fresh frame ignored")
    recovery.check(at: fresh + .milliseconds(3999), lastFrame: fresh)
    try require(recovery.phase == .recording, "stalled too soon")
    recovery.check(at: fresh + .seconds(4), lastFrame: fresh)
    try require(recovery.phase == .retry && recovery.deadline == fresh + .seconds(4), "stalled input went undetected")
}

private func repeatedEngineChanges() throws {
    let start = ContinuousClock.now
    var recovery = CaptureRecovery()
    recovery.started(at: start)
    recovery.check(at: start, lastFrame: start)
    recovery.pause(at: start, waitForSystem: false)
    var instant = start
    for delay in [1, 3, 6, 12, 24, 30, 30] {
        try require(recovery.tryActivation(at: instant), "missing activation after engine change")
        recovery.pause(at: instant, waitForSystem: false)
        let next = instant + .seconds(delay)
        for offset in 1...8 {
            let early = instant + .milliseconds(offset * 100)
            recovery.pause(at: early, waitForSystem: false)
            recovery.offer(at: early, from: .foreground)
            try require(recovery.deadline == next && !recovery.tryActivation(at: early),
                        "engine stopped before PCM and bypassed backoff")
        }
        instant = next
    }
    recovery.pause(at: instant, waitForSystem: true)
    recovery.pause(at: instant, waitForSystem: false)
    try require(recovery.phase == .awaitingSystem && recovery.deadline == nil, "configuration overrode system hold")
    recovery.offer(at: instant, from: .system)
    try require(recovery.tryActivation(at: instant), "no activation after system released hold")
    recovery.check(at: instant, lastFrame: instant)
    try require(recovery.phase == .recording && recovery.attempts == 0, "PCM did not reset engine failures")
}

private func stopAndDenial() throws {
    let now = ContinuousClock.now
    let later = now + .seconds(43_200)
    var recovery = CaptureRecovery()
    func verifyStop(_ source: CaptureRecovery) throws {
        var stopped = source
        stopped.stop()
        stopped.stop()
        stopped.pause(at: later, waitForSystem: true)
        stopped.pause(at: later, waitForSystem: false, requiresAction: true)
        stopped.failed(at: later)
        stopped.offer(at: later, from: .foreground)
        stopped.offer(at: later, from: .system)
        stopped.offer(at: later, from: .user)
        stopped.check(at: later, lastFrame: later)
        try require(!stopped.tryActivation(at: later), "stop bypassed from \(source.phase)")
        try require(stopped.phase == .off && stopped.deadline == nil && stopped.attempts == 0,
                    "event resurrected \(source.phase) after stop")
    }
    recovery.started(at: now)
    recovery.check(at: now, lastFrame: now)
    try verifyStop(recovery)
    recovery.pause(at: now, waitForSystem: true)
    try verifyStop(recovery)
    recovery.offer(at: now, from: .foreground)
    try require(!recovery.tryActivation(at: now, application: .inactive), "expected pending foreground")
    try verifyStop(recovery)
    recovery.pause(at: now, waitForSystem: false, requiresAction: true)
    recovery.pause(at: now, waitForSystem: true)
    recovery.pause(at: now, waitForSystem: false)
    for instant in [now, later] {
        recovery.offer(at: instant, from: .foreground)
        recovery.offer(at: instant, from: .system)
        recovery.check(at: instant, lastFrame: instant)
        try require(!recovery.tryActivation(at: instant), "automatic activation after denial")
        try require(recovery.phase == .needsUser && recovery.deadline == nil, "lost user-only gate")
    }
    try verifyStop(recovery)
    recovery.offer(at: later, from: .user)
    try require(recovery.tryActivation(at: later, application: .inactive), "explicit action was rejected")
    recovery.offer(at: later, from: .user)
    try require(!recovery.tryActivation(at: later) && recovery.phase == .checking, "duplicate user activation")
    try verifyStop(recovery)
    var reset = recovery
    reset.pause(at: later, waitForSystem: false, requiresAction: true)
    reset.failed(at: later)
    reset.offer(at: later, from: .foreground)
    reset.offer(at: later, from: .system)
    reset.check(at: later, lastFrame: later)
    try require(reset.phase == .needsUser && !reset.tryActivation(at: later), "media reset lost user gate")
    recovery.failed(at: later)
    try verifyStop(recovery)
}

private func probeBoundaries() throws {
    let start = ContinuousClock.now
    var recovery = CaptureRecovery()
    recovery.started(at: start)
    recovery.check(at: start, lastFrame: start)
    recovery.pause(at: start + .milliseconds(10), waitForSystem: true)
    let end = start + .milliseconds(100)
    recovery.offer(at: end, from: .system)
    try require(recovery.tryActivation(at: end), "could not start boundary probe")
    var stale = recovery
    stale.check(at: end, lastFrame: start)
    try require(stale.phase == .checking, "accepted input before activation")
    print("PROBE pre-interruption timestamp age_ms=100 phase=\(stale.phase) (injected without writer)")

    recovery.failed(at: end)
    for offset in [1, 4, 10, 22, 46] {
        let now = end + .seconds(offset)
        try require(recovery.tryActivation(at: now), "could not reach stable backoff")
        recovery.failed(at: now)
    }
    try require(recovery.deadline == end + .seconds(76), "expected stable backoff")
    var early = 0
    for signal in 1...10 {
        let now = end + .seconds(46) + .milliseconds(signal * 100)
        recovery.offer(at: now, from: .foreground)
        if recovery.tryActivation(at: now) {
            early += 1
            recovery.failed(at: now)
        }
    }
    print("PROBE automatic offers=10 in 1s during 30s backoff, early activations=\(early)")
    try require(early == 0, "automatic alerts bypassed backoff")
}

private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = [ClosedSegment]()
    private var errors = [String]()
    private var samples = [Float]()

    func receive(_ segment: ClosedSegment) { lock.withLock { closed.append(segment) } }
    func report(_ error: String) { lock.withLock { errors.append(error) } }

    func write(_ file: AVAudioFile, _ buffer: AVAudioPCMBuffer) throws {
        try file.write(from: buffer)
        let input = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        lock.withLock { samples.append(contentsOf: input) }
    }

    func verify(_ expected: [Float], scale: Int) throws -> [ClosedSegment] {
        try lock.withLock {
            try require(errors.isEmpty, "writer errors \(errors)")
            try require(samples.count * scale == expected.count, "PCM count mismatch (\(samples.count)/\(expected.count))")
            if scale == 1 { try require(samples == expected, "PCM lost, reordered or duplicated") }
            return closed
        }
    }
}

private let rate = 16_000.0

private func verifyAAC(_ url: URL, frames: Int, silent: Bool) throws {
    var audio: AudioFileID?
    let status = AudioFileOpenURL(url as CFURL, .readPermission, 0, &audio)
    guard status == noErr, let audio else { throw Failure(description: "AudioFileOpenURL \(status)") }
    defer { AudioFileClose(audio) }
    var table = AudioFilePacketTableInfo()
    var size = UInt32(MemoryLayout.size(ofValue: table))
    let result = AudioFileGetProperty(audio, kAudioFilePropertyPacketTableInfo, &size, &table)
    try require(result == noErr && table.mNumberValidFrames == frames,
                "AAC packet table status \(result), valid frames \(table.mNumberValidFrames)/\(frames)")
    let reader = try AVAudioFile(forReading: url)
    defer { reader.close() }
    let format = reader.fileFormat
    try require(format.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC &&
                format.sampleRate == rate && format.channelCount == 1, "unexpected audio format")
    try require(reader.length == frames, "AAC length \(reader.length)/\(frames)")
    let pcm = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: UInt32(frames))!
    try reader.read(into: pcm, frameCount: UInt32(frames))
    try require(pcm.frameLength == frames, "short AAC decode")
    let samples = UnsafeBufferPointer(start: pcm.floatChannelData![0], count: frames)
    let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
    try require(silent ? peak < 0.001 : peak > 0.05, "unexpected decoded peak \(peak)")
}

private func segments(_ directory: URL, event: Interruption, count: Int, scale: Int = 1) throws {
    let output = Output()
    let session = UUID()
    let lengths = (0..<count).map { 4_103 + $0 * 173 }
    let first = event.began.addingTimeInterval(-Double(lengths[0]) / rate)
    let writer = SegmentWriter(directory: directory, sessionID: session, startedAt: first,
                               writePCM: output.write, onSegmentClosed: output.receive, onError: output.report)
    defer { writer.finish() }
    let inputRate = rate * Double(scale)
    let format = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
    let empty = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
    var expected = [Float]()
    var starts = [first]
    var retired = [UInt64]()
    var recovery = CaptureRecovery()
    recovery.started(at: .now)
    for (index, length) in lengths.enumerated() {
        let frames = length * scale
        if index == 1 { starts.append(event.foreground) }
        if index > 1 { starts.append(starts[index - 1].addingTimeInterval(2.25)) }
        let stream = writer.streamID
        try require(!writer.append(empty, streamID: stream, at: starts[index]), "empty callback accepted")
        try require(writer.lastFrame == nil, "phantom PCM before first frame")
        let now = ContinuousClock.now
        if index > 0 {
            recovery.offer(at: now, from: .foreground)
            try require(recovery.tryActivation(at: now), "stream did not restart")
        }
        recovery.check(at: now, lastFrame: writer.lastFrame)
        try require(recovery.phase == .checking, "unconfirmed stream marked recording")
        var offset = 0
        while offset < frames {
            let size = min(4096, frames - offset)
            buffer.frameLength = UInt32(size)
            for position in 0..<size {
                let angle = Double(expected.count) * 0.13
                let sample: Float = index == 1 ? 0 : Float(sin(angle) * 0.3)
                buffer.floatChannelData![0][position] = sample
                expected.append(sample)
            }
            offset += size
            let end = starts[index].addingTimeInterval(Double(offset) / inputRate)
            try require(writer.append(buffer, streamID: stream, at: end), "new stream rejected \(index)")
            guard let last = writer.lastFrame else { throw Failure(description: "PCM did not refresh timestamp") }
            recovery.check(at: last, lastFrame: last)
            try require(recovery.phase == .recording, "valid PCM, including silence, must count")
            if let stale = retired.first {
                try require(!writer.append(buffer, streamID: stale, at: end), "old callback entered new segment")
                try require(writer.lastFrame == last, "old callback refreshed timestamp")
            }
        }
        recovery.pause(at: .now, waitForSystem: true)
        for _ in 0..<3 {
            retired.append(writer.streamID)
            writer.sealInterruption()
            try require(!retired.contains(writer.streamID), "sealed stream reused")
            try require(!writer.append(buffer, streamID: stream, at: event.foreground), "late callback accepted")
            try require(writer.lastFrame == nil, "seal retained or revived stale PCM")
        }
    }
    let finished = writer.finish()
    writer.sealInterruption()
    try require(!writer.append(buffer, streamID: writer.streamID), "input accepted after finish")
    try require(writer.finish() == finished, "finish was not idempotent")
    let closed = try output.verify(expected, scale: scale)
    try require(finished == count && closed.count == count, "expected \(count) segments, got \(finished)/\(closed.count)")
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    try require(files.sorted() == closed.map { $0.url.lastPathComponent }.sorted(), "stray or missing files")
    for (index, segment) in closed.enumerated() {
        let name = "\(session.uuidString.lowercased())-\(String(format: "%03d", index)).m4a"
        try require(segment.index == index && segment.url.lastPathComponent == name, "wrong delivery order or name")
        let actual = segment.endedAt.timeIntervalSince(segment.startedAt)
        try require(abs(segment.startedAt.timeIntervalSince(starts[index])) < 1e-6, "wrong start \(index)")
        try require(abs(actual - Double(lengths[index]) / rate) < 1e-6, "wrong duration \(index)")
        try verifyAAC(segment.url, frames: lengths[index], silent: index == 1)
    }
    let gap = closed[1].startedAt.timeIntervalSince(closed[0].endedAt)
    try require(abs(gap - event.foreground.timeIntervalSince(event.began)) < 1e-6, "gap collapsed or padded")
    print("  AAC input_Hz=\(Int(inputRate)) segments=\(count) seals=\(count * 3) valid_frames=\(lengths) first_gap_s=\(gap) silent_index=1")
}

@main
struct CaptureRecoveryTests {
    static func main() {
        var failed = 0
        var total = 0
        func run(_ name: String, _ body: () throws -> Void) {
            total += 1
            do {
                try body()
                print("PASS \(name)")
            } catch {
                failed += 1
                print("FAIL \(name) \(error)")
            }
        }
        do {
            let history = [
                try Interruption("2025-01-01T00:00:00Z", "2025-01-01T00:00:06Z", "2025-01-01T03:31:42Z"),
                try Interruption("2025-01-02T00:00:00Z", "2025-01-02T00:00:06Z", "2025-01-02T10:36:35Z")
            ]
            run("activation allowed, fourth attempt after both interruptions") { try replay(history, prolonged: false) }
            run("activation allowed, bounded retries over hours") { try replay(history, prolonged: true) }
            run("watch with no recommendation waits for foreground and PCM") { try backgroundWithoutAdvice(history) }
            run("background and inactive resume after positive advice and fresh input") { try backgroundResume() }
            run("background denial, foreground fallback, cold capture and stop") { try backgroundGates() }
            run("new advice after background rejection respects backoff, stop and denial") { try backgroundRetryAfterAdvice() }
            run("background input stall, interruption and media reset") { try backgroundStall() }
            run("bounded background activation errors and repeated notices") { try boundedBackgroundFailures() }
            run("no PCM and suspended timers exhaust the background budget") { try stalledBackgroundBudget() }
            run("only revised advice lifts system pause, never reset or stop") { try revisedAdvice() }
            run("delayed self-activation cannot rearm an engine") { try delayedActivationNotice() }
            run("stopped engine, exhausted budget and early foreground entry") { try engineStopAndForegroundEntry() }
            run("missing advice does not disable a later background tap repair") { try foregroundThenStall() }
            run("early scene, native active, bounded foreground checks and late active") { try foregroundRace() }
            run("inactive Action Button and system event without recommendation") { try inactiveResume() }
            run("interruption before first PCM and reentrant events preserve backoff") { try interruptedBeforePCM() }
            run("late denial after automatic activation and fresh PCM, missing ended") { try lateDenial() }
            run("manual resume supersedes old advice but respects new interruptions") { try manualResumeBeforeRecommendation() }
            run("stop discards pending positive and negative recommendations") { try stoppedBeforeRecommendation() }
            run("no PCM, expired input, stall and retry") { try missingFrames() }
            run("engine changes before PCM preserve backoff and system hold") { try repeatedEngineChanges() }
            run("system denial, explicit resume, duplicate events and stop") { try stopAndDenial() }
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                .appending(path: "tmp/synthetic-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            for (index, event) in history.enumerated() {
                run("AAC before and after interruption \(index + 1)") {
                    try segments(root.appending(path: "pair-\(index)"), event: event, count: 2)
                }
            }
            run("queued seals, stale taps and silent PCM") {
                try segments(root.appending(path: "burst"), event: history[0], count: 16)
            }
            run("48 kHz converter flush on consecutive seals") {
                try segments(root.appending(path: "converted"), event: history[1], count: 4, scale: 3)
            }
            run("pre-interruption frames and repeated automatic alerts") { try probeBoundaries() }
        } catch {
            print("FAIL setup \(error)")
            exit(1)
        }
        print("RESULT \(total - failed)/\(total) passed")
        if failed > 0 { exit(1) }
    }
}
