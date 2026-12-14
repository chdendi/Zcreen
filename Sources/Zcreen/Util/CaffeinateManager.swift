import Foundation
import Combine

final class CaffeinateManager: ObservableObject {
    @Published private(set) var failureMessage: String?
    @Published private(set) var isActive = false
    @Published private(set) var isIndefinite = false
    @Published private(set) var remainingMinutes = 0

    private let caffeinateExecutableURL: URL
    private let ownerPID: pid_t
    private let now: () -> Date
    private var process: Process?
    private var countdownTimer: Timer?
    private var endDate: Date?

    static let durations: [(label: String, minutes: Int)] = [
        ("1h", 60),
        ("2h", 120),
        ("4h", 240),
    ]

    init(
        caffeinateExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/caffeinate"),
        ownerPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        now: @escaping () -> Date = Date.init
    ) {
        self.caffeinateExecutableURL = caffeinateExecutableURL
        self.ownerPID = ownerPID
        self.now = now
    }

    static func arguments(minutes: Int?, ownerPID: pid_t) -> [String] {
        if let minutes {
            return ["-d", "-i", "-t", "\(minutes * 60)", "-w", "\(ownerPID)"]
        }
        return ["-d", "-i", "-w", "\(ownerPID)"]
    }

    func activate(minutes: Int) {
        guard minutes > 0 else { return }
        start(arguments: Self.arguments(minutes: minutes, ownerPID: ownerPID), minutes: minutes, indefinite: false)
    }

    func activateIndefinitely() {
        start(arguments: Self.arguments(minutes: nil, ownerPID: ownerPID), minutes: 0, indefinite: true)
    }

    func refreshRemainingTime() {
        guard isActive, !isIndefinite, let endDate else { return }
        let remaining = Int(ceil(endDate.timeIntervalSince(now()) / 60))
        if remaining <= 0 {
            deactivate()
        } else {
            remainingMinutes = remaining
        }
    }

    private func start(arguments: [String], minutes: Int, indefinite: Bool) {
        deactivate()
        failureMessage = nil

        let proc = Process()
        proc.executableURL = caffeinateExecutableURL
        proc.arguments = arguments
        proc.terminationHandler = { [weak self] terminated in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === terminated else { return }
                self.clearState()
                if terminated.terminationStatus != 0 { self.failureMessage = "Caffeinate stopped unexpectedly." }
                Log.general.info("Caffeinate process exited (status \(terminated.terminationStatus))")
            }
        }

        do {
            try proc.run()
            process = proc
            isActive = true
            isIndefinite = indefinite
            remainingMinutes = minutes
            endDate = indefinite ? nil : now().addingTimeInterval(TimeInterval(minutes * 60))

            if !indefinite {
                let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
                    self?.refreshRemainingTime()
                }
                RunLoop.main.add(timer, forMode: .common)
                countdownTimer = timer
            }

            let duration = indefinite ? "until stopped" : "for \(minutes) minutes"
            Log.general.info("Caffeinate started \(duration)")
        } catch {
            proc.terminationHandler = nil
            failureMessage = "Could not start Caffeinate. Check the logs and retry."
            Log.general.error("Failed to start caffeinate: \(error.localizedDescription)")
        }
    }

    func deactivate() {
        let runningProcess = process
        runningProcess?.terminationHandler = nil
        clearState()
        if runningProcess?.isRunning == true {
            runningProcess?.terminate()
        }
    }

    private func clearState() {
        process = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        endDate = nil
        isActive = false
        isIndefinite = false
        remainingMinutes = 0
    }

    deinit {
        deactivate()
    }
}
