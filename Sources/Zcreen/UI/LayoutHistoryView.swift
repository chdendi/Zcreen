import SwiftUI

struct LayoutHistoryView: View {
    @ObservedObject var orchestrator: Orchestrator
    @Environment(\.dismiss) private var dismiss
    @State private var versions: [LayoutSnapshot]

    init(orchestrator: Orchestrator) {
        self.orchestrator = orchestrator
        self._versions = State(
            initialValue: orchestrator.snapshotStore.versions(for: orchestrator.screenDetector.profileKey)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Layout History").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            Text(orchestrator.screenDetector.profileLabel)
                .font(.caption).foregroundStyle(.secondary)
            if versions.isEmpty {
                Text("No earlier layouts for these displays.").font(.callout)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(versions.indices, id: \.self) { index in
                            let version = versions[index]
                            Divider()
                            HStack(spacing: 10) {
                                preview(version)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(version.timestamp.formatted(date: .abbreviated, time: .standard))
                                        .font(.caption.weight(.medium))
                                    Text("\(version.windows.count) windows").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Restore") {
                                    dismiss()
                                    orchestrator.restorePreviousLayout(selected: version)
                                }
                                .accessibilityLabel("Restore layout from \(version.timestamp.formatted())")
                            }
                            .padding(.vertical, 8)
                        }
                    }
                }
                .frame(height: min(320, CGFloat(versions.count) * 64))
            }
        }
        .padding(14)
        .frame(width: 350)
        .onAppear {
            versions = orchestrator.snapshotStore.versions(for: orchestrator.screenDetector.profileKey)
        }
        .onChange(of: orchestrator.screenDetector.topologyFingerprint) { _ in dismiss() }
    }

    private func preview(_ version: LayoutSnapshot) -> some View {
        let screens = orchestrator.screenDetector.screens
        let displays = screens.compactMap { CoordinateConverter.accessibilityScreenFrame(for: $0, screens: screens) }
        let frames = version.windows.map { $0.resolvedFrame(using: screens) }
        return Canvas { context, size in
            let bounds = displays.reduce(CGRect.null) { $0.union($1) }
            guard !bounds.isEmpty else { return }
            let scale = min(size.width / bounds.width, size.height / bounds.height)
            context.translateBy(x: size.width / 2 - bounds.midX * scale, y: size.height / 2 - bounds.midY * scale)
            context.scaleBy(x: scale, y: scale)
            for display in displays {
                context.stroke(Path(display), with: .color(.secondary), lineWidth: 1 / scale)
            }
            for frame in frames where frame.intersects(bounds) {
                context.fill(Path(frame), with: .color(.accentColor.opacity(0.15)))
                context.stroke(Path(frame), with: .color(.accentColor), lineWidth: 0.7 / scale)
            }
        }
        .frame(width: 84, height: 46)
        .clipped()
        .accessibilityHidden(true)
    }
}
