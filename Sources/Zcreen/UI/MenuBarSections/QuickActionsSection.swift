import SwiftUI

struct QuickActionsSection: View {
    @ObservedObject var orchestrator: Orchestrator

    @State private var showingHistory = false
    @State private var showingRules = false

    var body: some View {
        VStack(spacing: 0) {
            MenuBarHelpers.sectionDivider

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    actionButton(
                        title: "Save Layout",
                        icon: "square.and.arrow.down"
                    ) {
                        orchestrator.saveCurrentLayout()
                    }

                    actionButton(
                        title: "Restore",
                        icon: "arrow.counterclockwise"
                    ) {
                        orchestrator.restoreCurrentLayout()
                    }
                }

                HStack(spacing: 8) {
                    actionButton(title: "Previous", icon: "clock.arrow.circlepath") {
                        orchestrator.restorePreviousLayout()
                    }
                    .help("Restore the previous layout")
                    actionButton(title: "History", icon: "clock") { showingHistory = true }
                        .popover(isPresented: $showingHistory) {
                            LayoutHistoryView(orchestrator: orchestrator)
                        }
                }
                if orchestrator.canUndo || orchestrator.canRetry {
                    HStack(spacing: 8) {
                        if orchestrator.canUndo {
                            actionButton(title: "Undo", icon: "arrow.uturn.backward") {
                                orchestrator.undoLastAction()
                            }
                            .help("Undo the last layout change, skipping windows you moved afterwards")
                        }
                        if orchestrator.canRetry {
                            actionButton(title: "Retry Unconfirmed", icon: "arrow.clockwise") {
                                orchestrator.retryUnconfirmedWindows()
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    actionButton(
                        title: "Config File",
                        icon: "slider.horizontal.3"
                    ) {
                        orchestrator.configManager.openConfigInEditor()
                    }

                    actionButton(
                        title: "Snapshots",
                        icon: "folder"
                    ) {
                        orchestrator.configManager.openSnapshotsDirectory()
                    }
                }
                HStack(spacing: 8) {
                    if !orchestrator.configManager.configuration.effectiveRules.isEmpty {
                        actionButton(title: "Rules…", icon: "list.bullet") { showingRules = true }
                            .popover(isPresented: $showingRules) {
                                RulePreviewView(orchestrator: orchestrator) {
                                    showingRules = false
                                }
                            }
                    }
                    actionButton(title: "Feedback", icon: "bubble.left.and.bubble.right") {
                        FeedbackController.shared.present()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    private func actionButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
    }
}

struct RulePreviewView: View {
    @ObservedObject var orchestrator: Orchestrator
    let onDismiss: () -> Void

    var body: some View {
        let rules = orchestrator.rulePreview()
        return VStack(alignment: .leading, spacing: 10) {
            Text("App Rules").font(.headline)
            Text("The first matching rule with a connected screen wins. Window filters apply when moving.")
                .font(.caption).foregroundStyle(.secondary)
            if rules.isEmpty {
                Text("No app rules configured.").font(.callout)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(rules.indices, id: \.self) { index in
                            let rule = rules[index]
                            Divider()
                            Text("\(index + 1). \(rule.matcher) → \(rule.target)").font(.callout.weight(.medium))
                            if let screen = rule.screenName {
                                Text(screen).font(.caption)
                                Text(rule.apps.isEmpty ? "No assigned running apps" : rule.apps.joined(separator: ", "))
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("Display offline").font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .frame(height: min(300, CGFloat(rules.count) * 82))
            }
            HStack {
                Button("Cancel") { onDismiss() }
                Spacer()
                Button("Apply Rules") {
                    onDismiss()
                    orchestrator.applyAllRules()
                }
                .disabled(!rules.contains { !$0.apps.isEmpty })
            }
        }
        .padding(14)
        .frame(width: 310)
    }
}
