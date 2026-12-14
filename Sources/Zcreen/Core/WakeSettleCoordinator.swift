import Foundation

/// Coordinates display changes and restore retries while the system settles after waking.
final class WakeSettleCoordinator {
    private let screenDetector: ScreenDetector
    private let scheduleAfter: (TimeInterval, @escaping () -> Void) -> Void
    private let restore: (String) -> Void
    private let onSettled: () -> Void

    // The wake-settle window has two stages:
    //
    //   awaitingFirstRestore — no restore yet. Each reconfig event re-arms the
    //     debounce timer; if a profile matching `expectedProfileKey`
    //     (= the pre-suspend profile) shows up, restore immediately. Otherwise we
    //     wait at most `wakeSettleDelay` of silence (shorter when a display that was
    //     not connected before suspend appears) before a best-effort restore against
    //     whatever the detector currently reports. If no display event happened at all
    //     and the topology is unchanged, macOS never moved anything: skip the restore.
    //
    //   awaitingExit (cooldown) — first restore has fired. Reconfig events are absorbed
    //     (re-arm cooldown only) unless the profile drifts back to expected. When the
    //     cooldown elapses we restore once more if the profile or the display geometry
    //     changed since the last restore, or if a begin pulse interrupted that restore
    //     before it finished; otherwise the window closes.
    private enum WakeSettleStage {
        case awaitingFirstRestore
        case awaitingExit
    }
    /// Generation token for the wake-settle scheduler closure. Each new event
    /// bumps it; queued closures only run if their captured generation still
    /// matches, which gives us free cancellation of stale timers.
    private var generation: UInt64 = 0
    private(set) var isActive = false
    private var stage: WakeSettleStage = .awaitingFirstRestore
    /// Profile key from before the suspend cycle, used as the heuristic target —
    /// matching it short-circuits the debounce wait.
    private var expectedProfileKey: String = ""
    /// Last profile / geometry we restored to inside this wake-settle window.
    private var lastRestoredKey: String = ""
    private var lastRestoredFingerprint: String = ""
    /// A begin pulse cancelled the cooldown restore (or its rule retries) before it finished.
    private var restoreInterrupted = false
    /// Display state captured when the system suspended.
    private var suspendProfileKey: String?
    private var suspendFingerprint: String?
    private var sawDisplayEventSinceSuspend = false

    init(screenDetector: ScreenDetector,
         scheduleAfter: @escaping (TimeInterval, @escaping () -> Void) -> Void,
         restore: @escaping (String) -> Void,
         onSettled: @escaping () -> Void) {
        self.screenDetector = screenDetector
        self.scheduleAfter = scheduleAfter
        self.restore = restore
        self.onSettled = onSettled
    }

    func suspend(interruptedRestore: Bool = false) {
        suspendProfileKey = screenDetector.profileKey
        suspendFingerprint = screenDetector.topologyFingerprint
        sawDisplayEventSinceSuspend = interruptedRestore
        generation &+= 1
        isActive = false
    }

    func noteDisplayEvent(isSuspended: Bool) {
        if isSuspended || isActive {
            sawDisplayEventSinceSuspend = true
        }
    }

    func noteRestoreInterrupted() {
        if isActive, stage == .awaitingExit {
            restoreInterrupted = true
        }
    }

    func begin(expected: String) {
        Log.screen.info("Power: resumed — entering wake-settle window (expected=\(expected))")
        isActive = true
        stage = .awaitingFirstRestore
        expectedProfileKey = expected
        lastRestoredKey = ""
        lastRestoredFingerprint = ""
        restoreInterrupted = false
        armWakeSettleTimer(delay: Constants.Timing.wakeSettleDelay)
    }

    func handleScreenChange(newProfileKey: String) {
        switch stage {
        case .awaitingFirstRestore:
            if !expectedProfileKey.isEmpty, newProfileKey == expectedProfileKey {
                Log.screen.info("Wake-settle: matched expected profile, restoring early (profile=\(newProfileKey))")
                restoreInWakeSettle(profileKey: newProfileKey)
            } else if hasDisplayMissingFromExpected(newProfileKey) {
                // A display that was not there before suspend: a different desk, so the
                // expected profile is not coming back. No point waiting the full timeout.
                Log.screen.info("Wake-settle: new display set (have=\(newProfileKey) want=\(self.expectedProfileKey)) — short wait")
                armWakeSettleTimer(delay: Constants.Timing.wakeSettleForeignDisplayDelay)
            } else {
                Log.screen.info("Wake-settle: awaiting expected (have=\(newProfileKey) want=\(self.expectedProfileKey)) — re-arm")
                armWakeSettleTimer(delay: Constants.Timing.wakeSettleDelay)
            }

        case .awaitingExit:
            // Drift back to the heuristic target → re-restore. The expected key
            // can't be empty here (otherwise we never set lastRestoredKey to it),
            // but the comparison still has to gate on lastRestored to avoid a
            // pointless second restore to the same target.
            if !expectedProfileKey.isEmpty,
               newProfileKey == expectedProfileKey,
               lastRestoredKey != expectedProfileKey {
                Log.screen.info("Wake-settle cooldown: profile drifted back to expected — re-restoring")
                restoreInWakeSettle(profileKey: newProfileKey)
            } else {
                // An echo or a transient flicker; absorb it. The cooldown exit check below
                // catches geometry changes and interrupted restores once events stop.
                Log.screen.info("Wake-settle cooldown: absorbing event (profile=\(newProfileKey) lastRestored=\(self.lastRestoredKey))")
                armWakeSettleTimer(delay: Constants.Timing.wakeSettleCooldownDelay)
            }
        }
    }

    private func hasDisplayMissingFromExpected(_ profileKey: String) -> Bool {
        guard !expectedProfileKey.isEmpty else { return false }
        let expected = Set(expectedProfileKey.split(separator: "+"))
        return profileKey.split(separator: "+").contains { !expected.contains($0) }
    }

    private func restoreInWakeSettle(profileKey: String) {
        restore(profileKey)
        lastRestoredKey = profileKey
        lastRestoredFingerprint = screenDetector.topologyFingerprint
        restoreInterrupted = false
        stage = .awaitingExit
        armWakeSettleTimer(delay: Constants.Timing.wakeSettleCooldownDelay)
    }

    private func armWakeSettleTimer(delay: TimeInterval) {
        generation &+= 1
        let myGeneration = generation
        let scheduledStage = stage

        scheduleAfter(delay) { [weak self] in
            guard let self else { return }
            // Stale generation? A newer event re-armed; this closure is dead.
            guard self.generation == myGeneration else { return }

            switch scheduledStage {
            case .awaitingFirstRestore:
                let key = self.screenDetector.profileKey
                if !self.sawDisplayEventSinceSuspend,
                   key == self.suspendProfileKey,
                   self.screenDetector.topologyFingerprint == self.suspendFingerprint {
                    // Lock / unlock without any display change: windows never moved, and a
                    // restore would only undo what the user did since unlocking.
                    Log.screen.info("Wake-settle: displays unchanged since suspend — skipping restore")
                    self.finish()
                    return
                }
                // Heuristic never matched within the timeout — best-effort restore
                // against whatever the detector currently reports.
                Log.screen.info("Wake-settle timeout: restoring against current profile=\(key)")
                self.restoreInWakeSettle(profileKey: key)
            case .awaitingExit:
                // Cooldown may have absorbed a genuine change (a display plugged in, or the
                // same displays settling on a different mode or arrangement), or a begin
                // pulse may have cut the last restore short. Restore once more instead of
                // exiting with a stale or half-finished layout.
                let current = self.screenDetector.profileKey
                let fingerprint = self.screenDetector.topologyFingerprint
                let reason: String?
                if current != self.lastRestoredKey {
                    reason = "profile drifted to \(current)"
                } else if fingerprint != self.lastRestoredFingerprint {
                    reason = "display geometry changed"
                } else if self.restoreInterrupted {
                    reason = "previous restore was interrupted"
                } else {
                    reason = nil
                }
                if !current.isEmpty, let reason {
                    Log.screen.info("Wake-settle cooldown elapsed (\(reason)) — restoring before exit")
                    self.restoreInWakeSettle(profileKey: current)
                } else {
                    Log.screen.info("Wake-settle cooldown elapsed — exiting wake-settle window")
                    self.finish()
                }
            }
        }
    }

    private func finish() {
        isActive = false
        onSettled()
    }
}
