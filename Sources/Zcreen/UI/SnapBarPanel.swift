import SwiftUI
import Cocoa

// MARK: - State

final class SnapBarState: ObservableObject {
    struct Selection: Equatable {
        let group: Int
        let zone: Int
    }

    @Published private(set) var selection: Selection?
    let groups: [PresetGroup]
    var highlightedGroupIndex: Int? { selection?.group }
    var highlightedZoneIndex: Int? { selection?.zone }

    init(groups: [PresetGroup]) {
        self.groups = groups
    }

    func select(_ next: Selection?) {
        if selection != next { selection = next }
    }

    func preset(at selection: Selection?) -> LayoutPreset? {
        guard let selection else { return nil }
        return groups[selection.group].zones[selection.zone].preset
    }

    var highlightedPreset: LayoutPreset? { preset(at: selection) }

    func hitTest(_ pt: NSPoint, in frame: NSRect) -> Selection? {
        guard frame.contains(pt) else { return nil }
        let y = frame.maxY - Constants.Panel.verticalPadding - pt.y
        guard y >= 0, pt.y >= frame.minY + Constants.Panel.verticalPadding else { return nil }
        var x = pt.x - frame.minX - Constants.Panel.horizontalPadding
        for (index, group) in groups.enumerated() {
            defer { x -= group.iconWidth + Constants.Panel.groupGap }
            guard x >= -4, x < group.iconWidth + 4 else { continue }
            // CGRect excludes its max edges. Keep labels and extended edges inside the final zone.
            let point = CGPoint(x: max(0, min(CGFloat(1).nextDown, x / group.iconWidth)),
                                y: min(CGFloat(1).nextDown, y / group.iconHeight))
            if let zone = group.zones.firstIndex(where: { $0.hitRect.contains(point) }) {
                return Selection(group: index, zone: zone)
            }
        }
        return nil
    }
}

// MARK: - Panel

final class SnapBarPanel {
    let panel: NSPanel
    let state: SnapBarState

    static var groupGap: CGFloat { Constants.Panel.groupGap }
    static var panelPadding: CGFloat { Constants.Panel.horizontalPadding }
    static var verticalPadding: CGFloat { Constants.Panel.verticalPadding }
    static var labelHeight: CGFloat { Constants.Panel.labelHeight }
    static var iconLabelGap: CGFloat { Constants.Panel.iconLabelGap }

    private var preview: NSPanel?

    init(groups: [PresetGroup]) {
        state = SnapBarState(groups: groups)
        let panelWidth = groups.reduce(CGFloat.zero) { $0 + $1.iconWidth }
            + CGFloat(max(groups.count - 1, 0)) * Self.groupGap + Self.panelPadding * 2
        let panelHeight = (groups.map(\.iconHeight).max() ?? 0)
            + Self.labelHeight + Self.iconLabelGap + Self.verticalPadding * 2

        let rect = NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight)
        panel = NSPanel(
            contentRect: rect,
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isMovableByWindowBackground = false
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.ignoresMouseEvents = true

        let hostingView = NSHostingView(rootView: SnapBarContentView(state: state))
        hostingView.frame = rect
        panel.contentView = hostingView
    }

    func show(on screen: NSScreen) {
        let w = panel.frame.width
        let sf = screen.frame
        let vf = screen.visibleFrame
        let x = sf.origin.x + (sf.width - w) / 2
        let y = vf.maxY - panel.frame.height - 8
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.orderFront(nil)
    }

    func hide() {
        preview?.orderOut(nil)
        panel.orderOut(nil)
        state.select(nil)
    }

    func presetAt(_ point: NSPoint) -> LayoutPreset? {
        state.preset(at: state.hitTest(point, in: panel.frame))
    }

    func updateHighlight(at point: NSPoint, on screen: NSScreen) {
        let selection = state.hitTest(point, in: panel.frame)
        guard selection != state.selection else { return }
        state.select(selection)
        guard let preset = state.highlightedPreset else {
            preview?.orderOut(nil)
            return
        }
        let visible = screen.visibleFrame
        // Presets measure from the top. Mirror the local Y axis to draw in AppKit.
        let target = preset.frame(for: CGRect(origin: .zero, size: visible.size))
        let rect = CGRect(x: visible.minX + target.minX, y: visible.maxY - target.maxY,
                          width: target.width, height: target.height)
        let overlay = preview ?? makePreview()
        preview = overlay
        overlay.setFrame(rect, display: false)
        overlay.order(.below, relativeTo: panel.windowNumber)
    }

    private func makePreview() -> NSPanel {
        let overlay = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        overlay.level = panel.level
        overlay.collectionBehavior = panel.collectionBehavior
        overlay.ignoresMouseEvents = true
        overlay.isOpaque = false
        overlay.hasShadow = false
        overlay.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18)
        return overlay
    }
}

// MARK: - SwiftUI

struct SnapBarContentView: View {
    @ObservedObject var state: SnapBarState

    var body: some View {
        HStack(spacing: SnapBarPanel.groupGap) {
            ForEach(Array(state.groups.enumerated()), id: \.element.id) { gi, group in
                GroupCellView(
                    group: group,
                    isGroupHighlighted: state.highlightedGroupIndex == gi,
                    activeZoneIndex: state.highlightedGroupIndex == gi ? state.highlightedZoneIndex : nil
                )
            }
        }
        .padding(.horizontal, SnapBarPanel.panelPadding)
        .padding(.vertical, SnapBarPanel.verticalPadding)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
    }
}

struct GroupCellView: View {
    let group: PresetGroup
    let isGroupHighlighted: Bool
    let activeZoneIndex: Int?

    var body: some View {
        VStack(spacing: SnapBarPanel.iconLabelGap) {
            ZStack {
                ForEach(Array(group.rects.enumerated()), id: \.offset) { ri, rect in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(rectFill(ri))
                        .frame(width: rect.width * group.iconWidth,
                               height: rect.height * group.iconHeight)
                        .position(x: rect.midX * group.iconWidth,
                                  y: rect.midY * group.iconHeight)
                }
            }
            .frame(width: group.iconWidth, height: group.iconHeight)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(isGroupHighlighted ? Color.blue.opacity(0.4) : Color.primary.opacity(0.1), lineWidth: 0.5)
            )
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isGroupHighlighted ? Color.blue.opacity(0.06) : Color.clear)
            )

            // Label — fixed height must match SnapBarPanel.labelHeight
            Text(group.label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isGroupHighlighted ? .primary : .secondary)
                .frame(height: SnapBarPanel.labelHeight)
        }
        .frame(width: group.iconWidth)  // match hit testing layout
        .scaleEffect(isGroupHighlighted ? 1.05 : 1.0)
        .animation(.easeOut(duration: 0.1), value: isGroupHighlighted)
        .animation(.easeOut(duration: 0.1), value: activeZoneIndex)
    }

    private func rectFill(_ index: Int) -> Color {
        if let azi = activeZoneIndex {
            let zone = group.zones[azi]
            if index == zone.activeRectIndex {
                return .blue
            }
        }
        return Color.primary.opacity(isGroupHighlighted ? 0.12 : 0.08)
    }
}
