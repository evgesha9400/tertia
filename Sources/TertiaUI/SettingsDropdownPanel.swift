import SwiftUI
import TertiaCore

struct SettingsDropdownPanel: View {
    @ObservedObject var model: ScheduleViewModel
    let activeScheme: ColorScheme
    let palette: TertiaPalette
    var frozen = false
    let onOpenWeb: () -> Void
    let onQuit: (() -> Void)?
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            actionRow(icon: activeScheme == .dark ? "sun.max" : "moon",
                      title: activeScheme == .dark ? "Switch to Light Mode" : "Switch to Dark Mode") { model.toggleTheme() }
            actionRow(icon: "arrow.up.right.square", title: "Open on thirdspace.london") { onOpenWeb(); onDismiss() }
            sectionDivider
            Button {
                let next = !model.preferences.calendarSyncEnabled
                model.setCalendarSyncEnabled(next)
                if next && model.calendarAccessState == .notDetermined { Task { await model.connectCalendarAccess() } }
            } label: {
                rowContent(icon: "calendar", title: "Add Bookings to Calendar", tint: palette.ink) {
                    if model.preferences.calendarSyncEnabled {
                        Image(systemName: "checkmark").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(palette.openStatus)
                    }
                }
            }.buttonStyle(.plain)
            if model.preferences.calendarSyncEnabled { calendarStatusSection }
            sectionDivider
            cliSection
            if let onQuit { sectionDivider; actionRow(icon: "power", title: "Quit Tertia", action: onQuit) }
        }
        .padding(6).frame(width: 264)
        .tertiaSurface(fill: palette.card, border: palette.border, radius: TertiaMetrics.cardRadius)
        .shadow(color: .black.opacity(0.28), radius: 14, x: 0, y: 6)
    }

    private var sectionDivider: some View {
        Divider().overlay(palette.border).padding(.vertical, 4).padding(.horizontal, 6)
    }

    @ViewBuilder
    private var calendarStatusSection: some View {
        switch model.calendarAccessState {
        case .authorized:
            Button { withAnimation(.easeOut(duration: 0.14)) { model.isCalendarPickerOpen.toggle() } } label: {
                HStack(spacing: 6) {
                    Circle().fill(palette.openStatus).frame(width: 6, height: 6)
                    Text("Connected").font(.system(size: 11.5, weight: .medium)).foregroundStyle(palette.ink)
                    Spacer(minLength: 6)
                    Text(model.selectedCalendarLabel).font(.system(size: 11.5)).foregroundStyle(palette.muted).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(palette.faint)
                        .rotationEffect(.degrees(model.isCalendarPickerOpen ? 180 : 0))
                }
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(model.isCalendarPickerOpen ? palette.pillSurface : .clear))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            if model.isCalendarPickerOpen { calendarPickerList }
        case .notDetermined:
            statusActionRow(dot: palette.faint, text: "Not connected", textColor: palette.muted, button: "Connect",
                            fg: palette.pillSelectedText, bg: palette.pillSelected, border: .clear) { Task { await model.connectCalendarAccess() } }
        case .denied:
            statusActionRow(dot: palette.warningStatus, text: "Access denied", textColor: palette.warningStatus, button: "Open Settings",
                            fg: palette.warningStatus, bg: palette.warningStatus.opacity(0.14), border: palette.warningStatus.opacity(0.4)) { model.openCalendarSettingsScreen(); onDismiss() }
        case .unavailable:
            Text("Open Tertia.app to connect").font(.system(size: 11.5)).foregroundStyle(palette.faint)
                .padding(.horizontal, 11).padding(.vertical, 5)
        }
    }

    private func statusActionRow(dot: Color, text: String, textColor: Color, button: String, fg: Color, bg: Color, border: Color,
                                 action: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Circle().fill(dot).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11.5)).foregroundStyle(textColor)
            Spacer(minLength: 6)
            Button(action: action) {
                Text(button).font(.system(size: 11, weight: .semibold)).foregroundStyle(fg)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .tertiaSurface(fill: bg, border: border, radius: 6)
            }.buttonStyle(.plain)
        }.padding(.horizontal, 11).padding(.vertical, 5)
    }

    private var calendarPickerList: some View {
        let rowHeight = min(CGFloat(model.availableCalendars.count + 1) * 30 + 6, 136)
        return PreviewableScroll(axis: .vertical, frozen: frozen) {
            VStack(spacing: 2) {
                calendarOptionRow(title: "System Default", meta: nil, selected: model.preferences.calendarIdentifier == nil) {
                    model.selectCalendar(identifier: nil); withAnimation(.easeOut(duration: 0.14)) { model.isCalendarPickerOpen = false }
                }
                ForEach(model.availableCalendars) { cal in
                    calendarOptionRow(title: cal.title, meta: cal.sourceTitle, selected: model.preferences.calendarIdentifier == cal.id) {
                        model.selectCalendar(identifier: cal.id); withAnimation(.easeOut(duration: 0.14)) { model.isCalendarPickerOpen = false }
                    }
                }
            }.padding(3)
        }
        .frame(height: rowHeight).tertiaSurface(fill: palette.pillSurface, border: palette.border, radius: 7)
        .padding(.horizontal, 5).padding(.vertical, 2)
    }

    private func calendarOptionRow(title: String, meta: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 11.5, weight: selected ? .semibold : .regular)).foregroundStyle(palette.ink).lineLimit(1)
                Spacer(minLength: 6)
                if let meta { Text(meta).font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(palette.faint).lineLimit(1) }
                if selected { Image(systemName: "checkmark").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(palette.openStatus) }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(selected ? palette.card : .clear))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    @ViewBuilder
    private var cliSection: some View {
        let status = model.cliInstallStatus
        let label = status.isCurrent ? "CLI installed in PATH" : (status.isInstalled ? "Update 'tertia' in PATH" : "Install 'tertia' in PATH")
        Button { model.installCLI() } label: {
            rowContent(icon: "terminal", title: label, tint: status.isCurrent ? palette.muted : palette.ink) {
                if status.isCurrent { Image(systemName: "checkmark").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(palette.openStatus) }
            }
        }.buttonStyle(.plain).disabled(status.isCurrent)
        if status.isInstalled { actionRow(icon: "trash", title: "Remove 'tertia' from PATH", tint: palette.warningStatus, action: model.uninstallCLI) }
    }

    private func actionRow(icon: String, title: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) { rowContent(icon: icon, title: title, tint: tint ?? palette.ink) { EmptyView() } }.buttonStyle(.plain)
    }

    private func rowContent<Trailing: View>(icon: String, title: String, tint: Color, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 12, weight: .medium)).foregroundStyle(tint == palette.ink ? palette.muted : tint).frame(width: 16)
            Text(title).font(.system(size: 13, weight: .regular)).foregroundStyle(tint).lineLimit(1)
            Spacer(minLength: 6)
            trailing()
        }.padding(.horizontal, 11).padding(.vertical, 7).contentShape(Rectangle())
    }
}
