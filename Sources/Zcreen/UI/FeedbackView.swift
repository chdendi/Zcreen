import SwiftUI
import AppKit

final class FeedbackController: NSObject, ObservableObject, NSSharingServiceDelegate, NSWindowDelegate {
    static let shared = FeedbackController()
    @Published var descriptionText = "" { didSet { if oldValue != descriptionText { invalidateDraft() } } }
    @Published var includeLogs = false { didSet { if oldValue != includeLogs { invalidateDraft() } } }
    @Published private(set) var isPreparing = false
    @Published private(set) var message = ""
    @Published private(set) var report: FeedbackReport?
    private var window: NSWindow?
    private var generation = 0
    private var sharingService: NSSharingService?
    typealias Prepare = (String, Bool, @escaping (Result<FeedbackReport, Error>) -> Void) -> Void
    private let prepare: Prepare
    private let composeEmail: () -> NSSharingService?

    init(prepare: @escaping Prepare = FeedbackController.prepareReport,
         composeEmail: @escaping () -> NSSharingService? = { NSSharingService(named: .composeEmail) }) {
        self.prepare = prepare
        self.composeEmail = composeEmail
        super.init()
    }

    func present() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 440),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.delegate = self
            window.title = "Zcreen Feedback"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: FeedbackView(controller: self))
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func createDraft() {
        guard !isPreparing else { return }
        invalidateDraft()
        let request = generation
        isPreparing = true
        prepare(descriptionText, includeLogs) { [weak self] result in
            guard let self, self.generation == request else {
                if case .success(let report) = result {
                    try? FileManager.default.removeItem(at: report.directory)
                }
                return
            }
            self.isPreparing = false
            switch result {
            case .failure(let error):
                self.message = "Could not create feedback: \(error.localizedDescription)"
            case .success(let report):
                self.report = report
                let items: [Any] = [report.body, report.archive]
                guard let service = self.composeEmail(), service.canPerform(withItems: items) else {
                    self.message = "No compatible mail app is available. Open the package below to send it manually."
                    return
                }
                service.recipients = [FeedbackReport.recipient]
                service.subject = report.subject
                service.delegate = self
                self.sharingService = service
                service.perform(withItems: items)
                self.message = "Email draft opened. Review the attachment and click Send in your mail app."
            }
        }
    }

    private static func prepareReport(description: String, logs: Bool,
                                      completion: @escaping (Result<FeedbackReport, Error>) -> Void) {
        let builder = FeedbackReportBuilder(logsDirectory: FileLogSink.shared.directoryURL,
            outputDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("ZcreenFeedback"),
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString)
        FileLogSink.shared.flush {
            DispatchQueue.global(qos: .utility).async {
                let result = Result { try builder.build(description: description, includeLogs: logs) }
                DispatchQueue.main.async { completion(result) }
            }
        }
    }

    private func invalidateDraft() {
        generation &+= 1
        sharingService?.delegate = nil
        sharingService = nil
        isPreparing = false
        report = nil
        message = ""
    }

    func windowWillClose(_ notification: Notification) {
        invalidateDraft()
        includeLogs = false
    }

    func dismiss() {
        invalidateDraft()
        window?.close()
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard self?.sharingService === sharingService else { return }
            self?.message = "Could not open the mail draft. Open the package below and send it manually."
            self?.sharingService = nil
        }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        if self.sharingService === sharingService { self.sharingService = nil }
    }
}

struct FeedbackView: View {
    @ObservedObject var controller: FeedbackController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send Feedback").font(.title2.weight(.semibold))
            Text("To: \(FeedbackReport.recipient)").foregroundStyle(.secondary)
            Text("What happened? Include what you expected and how to reproduce it.").font(.callout)
            TextEditor(text: $controller.descriptionText)
                .font(.body)
                .frame(minHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.secondary.opacity(0.3)))
                .accessibilityLabel("Feedback description")
                .disabled(controller.isPreparing)
            Toggle("Attach recent Zcreen logs (up to 2 days, 4 MB)", isOn: $controller.includeLogs)
                .disabled(controller.isPreparing)
            Text("Optional logs may include app names, display details and older window titles. Review the draft before sending.")
                .font(.caption).foregroundStyle(.secondary)
            if !controller.message.isEmpty {
                Text(controller.message).font(.callout).textSelection(.enabled)
            }
            HStack {
                if let report = controller.report {
                    Button("Open Package") { NSWorkspace.shared.activateFileViewerSelecting([report.archive]) }
                }
                Spacer()
                Button("Cancel") { controller.dismiss() }.keyboardShortcut(.cancelAction)
                if controller.isPreparing { ProgressView().controlSize(.small) }
                Button("Create Email Draft") { controller.createDraft() }
                    .disabled(controller.isPreparing || controller.descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}
