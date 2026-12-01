import ScreenShieldCore
import SwiftUI

public struct ContentView: View {
    @ObservedObject var vm: ShieldViewModel

    public init(vm: ShieldViewModel) {
        self.vm = vm
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            tabBar
            if let banner = vm.statusBannerMessage {
                HStack {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.accentColor)
                    Text(banner)
                        .font(.caption)
                    Spacer()
                    Button("Dismiss") { vm.statusBannerMessage = nil }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.12))
            }

            Divider()

            Group {
                switch vm.activeTab {
                case .all, .allowed, .blocked:
                    catalogView
                case .history:
                    historyView
                case .settings:
                    settingsView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 860, minHeight: 580)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(red: 0.20, green: 0.83, blue: 0.60), Color(red: 0.06, green: 0.72, blue: 0.51)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Text("ScreenShield")
                    .font(.system(size: 15, weight: .semibold))
            }

            Button {
                if vm.isSnoozed {
                    vm.resumeFromSnooze(expired: false)
                } else {
                    vm.toggleCaptureExclusion()
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(shieldPillColor)
                        .frame(width: 7, height: 7)
                    Text(shieldPillTitle)
                        .font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(shieldPillColor.opacity(0.16), in: Capsule())
                .foregroundColor(shieldPillColor)
            }
            .buttonStyle(.plain)
            .help("Toggle screenshot exclusion on ScreenShield")

            Menu {
                Button("Snooze 15 minutes") { vm.snoozeProtection(minutes: 15) }
                Button("Snooze 30 minutes") { vm.snoozeProtection(minutes: 30) }
                Button("Snooze 1 hour") { vm.snoozeProtection(minutes: 60) }
                Divider()
                Button("Resume Protection Now") { vm.resumeFromSnooze(expired: false) }
                    .disabled(!vm.isSnoozed)
            } label: {
                Text("Snooze")
                    .font(.system(size: 12, weight: .medium))
            }
            .menuStyle(.borderedButton)
            .fixedSize()

            Text(vm.guardStatusLine)
                .font(.system(size: 11.5))
                .foregroundColor(vm.upworkRunning && vm.exposedCount > 0 ? .red : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 4)

            Button {
                vm.refreshCatalog()
                vm.triggerGuardSweep()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .keyboardShortcut("r", modifiers: .command)

            Button {
                vm.runLiveVerification()
            } label: {
                Label("Verify", systemImage: "checkmark.circle")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private var shieldPillTitle: String {
        if vm.isSnoozed { return "Snoozed \(vm.snoozeCountdownText)" }
        return vm.settings.excludeSelfFromCapture ? "Protected" : "Paused"
    }

    private var shieldPillColor: Color {
        if vm.isSnoozed || !vm.settings.excludeSelfFromCapture { return .orange }
        return .green
    }

    // MARK: - 5-Tab Bar

    private var tabBar: some View {
        HStack(spacing: 6) {
            tabPill(.all, label: "All Apps & Sites (\(vm.totalCatalogCount))", icon: "square.grid.2x2")
            tabPill(.allowed, label: "Allowed (\(vm.allowedCatalogCount))", icon: "checkmark.circle")
            tabPill(.blocked, label: "Blocked (\(vm.blockedCatalogCount))", icon: "nosign")
            tabPill(.history, label: "History (\(vm.totalHistoryCount))", icon: "clock")
            tabPill(.settings, label: "Settings", icon: "gearshape")
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private func tabPill(_ tab: ShieldFilterTab, label: String, icon: String) -> some View {
        let isSelected = vm.activeTab == tab
        return Button {
            vm.activeTab = tab
            if tab == .history { vm.refreshHistoryView() }
        } label: {
            Label(label, systemImage: icon)
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                )
                .foregroundColor(isSelected ? .accentColor : .primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Catalog Page (All / Allowed / Blocked)

    private var catalogView: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("Search apps or websites...", text: $vm.searchQuery)
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.22), lineWidth: 1))

                HStack(spacing: 6) {
                    Image(systemName: "plus").foregroundColor(.secondary)
                    TextField("Add domain to block (e.g. whatsapp.com)", text: $vm.newSiteInput)
                        .textFieldStyle(.plain)
                        .onSubmit { vm.addCustomBlockedSite() }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.22), lineWidth: 1))

                Button("+ Block Site") { vm.addCustomBlockedSite() }
                    .buttonStyle(.bordered)

                Button("Block Selected") { vm.bulkUpdateSelected(block: true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.selectedEntryIDs.isEmpty)

                Button("Allow Selected") { vm.bulkUpdateSelected(block: false) }
                    .buttonStyle(.bordered)
                    .disabled(vm.selectedEntryIDs.isEmpty)
            }

            let items = vm.filteredCatalogEntries
            if items.isEmpty {
                VStack(spacing: 6) {
                    Text("No matching apps or websites right now.")
                        .font(.headline)
                    Text("Try another search, switch tabs, or add a domain above.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { entry in
                            catalogRow(entry)
                            Divider().padding(.leading, 52)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18), lineWidth: 1))
            }

            Text("Click any switch to Block or Allow instantly · Check rows for bulk actions · Unblocked items stay Allowed.")
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func catalogRow(_ entry: CatalogEntry) -> some View {
        let isSelected = vm.selectedEntryIDs.contains(entry.id)
        return HStack(spacing: 12) {
            Button {
                if isSelected { vm.selectedEntryIDs.remove(entry.id) }
                else { vm.selectedEntryIDs.insert(entry.id) }
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 16))
                    .foregroundColor(isSelected ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)

            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(badgeColor(for: entry.key).opacity(0.20))
                    .frame(width: 34, height: 34)
                Text(String(entry.displayName.prefix(1)).uppercased())
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(badgeColor(for: entry.key))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.displayName)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Text(entry.kind.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                        .foregroundColor(.secondary)
                }
                Text(entry.detail)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Text(entry.isBlocked ? "Blocked" : "Allowed")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(entry.isBlocked ? .red : .green)
                .frame(width: 58, alignment: .trailing)

            Toggle("", isOn: Binding(
                get: { entry.isBlocked },
                set: { _ in vm.toggleSingleItem(entry) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(.red)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)
    }

    private func badgeColor(for key: String) -> Color {
        let k = key.lowercased()
        if k.contains("discord") { return Color(red: 0.35, green: 0.40, blue: 0.95) }
        if k.contains("whatsapp") { return .green }
        if k.contains("slack") { return .pink }
        if k.contains("youtube") { return .red }
        if k.contains("upwork") { return Color(red: 0.08, green: 0.66, blue: 0.0) }
        if k.contains("chrome") || k.contains("safari") || k.contains("arc") { return .blue }
        return .indigo
    }

    // MARK: - History Page

    private var historyView: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Picker("", selection: Binding(
                    get: { vm.historyFilter },
                    set: { vm.historyFilter = $0; vm.refreshHistoryView() }
                )) {
                    ForEach(HistoryFilterCategory.allCases) { cat in
                        Text(cat.rawValue).tag(cat)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 340)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("Search history...", text: Binding(
                        get: { vm.historySearch },
                        set: { vm.historySearch = $0; vm.refreshHistoryView() }
                    ))
                    .textFieldStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.22), lineWidth: 1))

                Button("Export CSV") { vm.exportHistoryCSVWithDialog() }.buttonStyle(.bordered)
                Button("Copy") { vm.copyFilteredHistoryCSV() }.buttonStyle(.bordered)
                Button("Clear") { vm.clearHistory() }.buttonStyle(.bordered)
            }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    sortHeader("Date & Time", col: .timestamp, width: 160)
                    sortHeader("Type", col: .type, width: 100)
                    sortHeader("Target", col: .target, width: 140)
                    sortHeader("Details / Outcome", col: .details, width: nil)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.secondary.opacity(0.08))

                Divider()

                if vm.visibleHistoryEntries.isEmpty {
                    Text("No history events match this filter yet.")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(vm.visibleHistoryEntries) { row in
                                HStack(spacing: 10) {
                                    Text(formatDate(row.timestamp))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .frame(width: 160, alignment: .leading)

                                    Text(row.type.displayLabel)
                                        .font(.system(size: 11, weight: .semibold))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                        .frame(width: 100, alignment: .leading)

                                    Text(row.target)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .lineLimit(1)
                                        .frame(width: 140, alignment: .leading)

                                    Text(row.details)
                                        .font(.system(size: 12))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                Divider()
                            }
                        }
                    }
                }
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18), lineWidth: 1))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func sortHeader(_ title: String, col: HistorySortColumn, width: CGFloat?) -> some View {
        let active = vm.historySortBy == col
        let label = active ? "\(title) \(vm.historySortAsc ? "▲" : "▼")" : title
        return Button {
            vm.toggleHistorySort(col)
        } label: {
            Text(label)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(active ? .primary : .secondary)
                .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
                .frame(width: width, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func formatDate(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt.string(from: date)
    }

    // MARK: - Settings Page

    private var settingsView: some View {
        ScrollView {
            VStack(spacing: 14) {
                // Card 1: Protection
                settingsCard {
                    HStack {
                        Text("Protection").font(.headline)
                        Spacer()
                        Text(vm.updateService.currentVersion)
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                        Button(vm.isCheckingUpdates ? "Checking..." : "Check Update") {
                            Task { await vm.checkForUpdatesInteractive() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(vm.isCheckingUpdates)
                    }

                    Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 10) {
                        GridRow {
                            alignedToggle("Hide ScreenShield from screenshots", isOn: Binding(
                                get: { vm.settings.excludeSelfFromCapture },
                                set: { v in vm.updateSettings({ $0.excludeSelfFromCapture = v }, logTarget: "Hide ScreenShield", logDetail: v ? "On" : "Off") }
                            ))
                            alignedToggle("Auto-hide macOS Dock when blocked open", isOn: Binding(
                                get: { vm.settings.alwaysHideDockWhenBlockedOpen },
                                set: { v in vm.updateSettings({ $0.alwaysHideDockWhenBlockedOpen = v }, logTarget: "Auto-hide Dock", logDetail: v ? "On" : "Off") }
                            ))
                        }
                        GridRow {
                            alignedToggle("Watch for blocked apps & sites", isOn: Binding(
                                get: { vm.settings.nativeGuardEnabled },
                                set: { v in vm.updateSettings({ $0.nativeGuardEnabled = v }, logTarget: "Watch Blocked", logDetail: v ? "On" : "Off") }
                            ))
                            alignedToggle("Only protect while Upwork is running", isOn: Binding(
                                get: { vm.settings.onlyActWhenUpworkRunning },
                                set: { v in vm.updateSettings({ $0.onlyActWhenUpworkRunning = v }, logTarget: "Only When Upwork", logDetail: v ? "On" : "Off") }
                            ))
                        }
                    }
                }

                // Card 2: Behavior, Shortcuts & macOS Permissions
                settingsCard {
                    Text("Behavior & Shortcuts").font(.headline)

                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("When a blocked app or site is open").font(.caption).foregroundColor(.secondary)
                            Picker("", selection: Binding(
                                get: { vm.settings.nativeGuardAction },
                                set: { v in vm.updateSettings({ $0.nativeGuardAction = v }, logTarget: "Guard Action", logDetail: v.rawValue) }
                            )) {
                                ForEach(NativeGuardAction.allCases, id: \.self) { action in
                                    Text(action.label).tag(action)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Cooldown (seconds)").font(.caption).foregroundColor(.secondary)
                            Stepper("\(vm.settings.guardCooldownSeconds)s", value: Binding(
                                get: { vm.settings.guardCooldownSeconds },
                                set: { v in vm.updateSettings({ $0.guardCooldownSeconds = v }, logTarget: "Cooldown", logDetail: "\(v)s") }
                            ), in: 1...300, step: 5)
                            .fixedSize()
                        }
                    }

                    Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 10) {
                        GridRow {
                            alignedToggle("Keep running in menu bar when closed", isOn: Binding(
                                get: { vm.settings.minimizeToMenuBarOnClose },
                                set: { v in vm.updateSettings({ $0.minimizeToMenuBarOnClose = v }, logTarget: "Menu Bar Close", logDetail: v ? "On" : "Off") }
                            ))
                            alignedToggle("Quick show/hide shortcut (Cmd + Shift + H)", isOn: Binding(
                                get: { vm.settings.enableGlobalHotkey },
                                set: { v in vm.updateSettings({ $0.enableGlobalHotkey = v }, logTarget: "Global Hotkey", logDetail: v ? "On" : "Off") }
                            ))
                        }
                        GridRow {
                            alignedToggle("Start quietly in menu bar at login", isOn: Binding(
                                get: { vm.settings.runAtLogin },
                                set: { v in vm.updateSettings({ $0.runAtLogin = v }, logTarget: "Login Item", logDetail: v ? "Enabled" : "Disabled") }
                            ))
                            Color.clear.frame(height: 1)
                        }
                    }

                    Divider()

                    HStack(spacing: 12) {
                        Text("Optional macOS Permissions:")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)

                        Button(vm.permissions.accessibilityGranted ? "Accessibility: Granted" : "Grant Accessibility (2nd Screen / Pause)") {
                            MacPermissionsHelper.openAccessibilitySettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(vm.permissions.screenRecordingGranted ? "Screen Recording: Granted" : "Grant Screen Recording (Verify / Tab Titles)") {
                            MacPermissionsHelper.openScreenRecordingSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("Browser Automation") {
                            MacPermissionsHelper.openAutomationSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                // Card 3: Activity Log
                settingsCard {
                    HStack {
                        Text("Activity Log").font(.headline)
                        Spacer()
                        Button("Copy Log") { vm.copyActivityLog() }.buttonStyle(.bordered).controlSize(.small)
                        Button("Clear") { vm.clearActivityLog() }.buttonStyle(.bordered).controlSize(.small)
                    }

                    ScrollView {
                        Text(vm.activityLogLines.joined(separator: "\n"))
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 150)
                    .padding(8)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    private func alignedToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
            Spacer(minLength: 12)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .frame(maxWidth: .infinity)
    }

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18), lineWidth: 1))
    }
}
