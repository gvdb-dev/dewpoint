import AppKit
import ArchiveCore
import Photos
import SwiftUI

/// The tabs of Settings, each with its symbol.
enum SettingsTab: String, CaseIterable, Identifiable {
    case sources, destinations, schedule, general

    var id: Self { self }

    var title: String {
        switch self {
        case .sources: return "Sources"
        case .destinations: return "Destinations"
        case .schedule: return "Schedule"
        case .general: return "General"
        }
    }

    /// Command-1 to Command-4.
    var shortcut: KeyEquivalent {
        KeyEquivalent(Character(String((Self.allCases.firstIndex(of: self) ?? 0) + 1)))
    }

    var symbol: String {
        switch self {
        case .sources: return "tray.full"
        case .destinations: return "externaldrive"
        case .schedule: return "clock"
        case .general: return "gearshape"
        }
    }
}

struct SettingsView: View {
    let model: AppModel
    @State private var tab: SettingsTab = .sources
    @State private var contentHeight: CGFloat = 420

    var body: some View {
        VStack(spacing: 0) {
            SettingsTabBar(selection: $tab)
            ScrollView {
                SettingsPage(model: model, tab: tab)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            // The window fits each tab, up to a height; a longer tab scrolls.
            .frame(height: min(max(contentHeight, 200), 620))
        }
        .frame(width: SettingsPage.width)
        .onAppear {
            takeWantedTab()
            model.refreshPhotosAccess()
            // An Ask to Buy may have been declined, which sends nothing back.
            model.pro.allowBuyingAgain()
        }
        // Already open: Needs a look brings it forward at the tab that fixes the cause.
        .onChange(of: model.settingsTabWanted) { takeWantedTab() }
    }

    private func takeWantedTab() {
        guard let wanted = model.settingsTabWanted else { return }
        tab = wanted
        model.settingsTabWanted = nil
    }
}

/// A row of tabs with a symbol over each name, as in the settings of Mac apps.
struct SettingsTabBar: View {
    @Binding var selection: SettingsTab

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SettingsTab.allCases) { tab in
                let selected = tab == selection
                Button { selection = tab } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 18, weight: .regular))
                            .symbolVariant(selected ? .fill : .none)
                            .frame(height: 22)
                        Text(tab.title).font(.system(size: 11, weight: selected ? .semibold : .regular))
                    }
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 92, height: 48)
                    .background(selected ? Color.primary.opacity(0.07) : .clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(tab.shortcut, modifiers: .command)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// One tab's content, unscrolled (the screenshots draw it whole).
struct SettingsPage: View {
    static let width: CGFloat = 600
    let model: AppModel
    let tab: SettingsTab

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            switch tab {
            case .sources: SourcesSection(model: model)
            case .destinations: DestinationsSection(model: model)
            case .schedule: ScheduleSection(model: model)
            case .general: GeneralSection(model: model)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 24)
        .frame(width: Self.width, alignment: .topLeading)
    }
}

extension AppModel {
    /// A binding to one setting; `rebuild` for anything the engine uses.
    func setting<T>(_ path: WritableKeyPath<AppSettings, T>, rebuild: Bool) -> Binding<T> {
        Binding(get: { self.settings[keyPath: path] },
                set: { value in self.update(rebuild: rebuild) { $0[keyPath: path] = value } })
    }

    /// The text under a button after picking: the Pro offer, or why the pick was refused.
    func notice(for result: PickResult) -> String? {
        switch result {
        case .needsPro: return pro.pitch
        case .refused(let reason): return reason
        case .done, .cancelled: return nil
        }
    }
}

// MARK: Sources

struct SourcesSection: View {
    let model: AppModel

    var body: some View {
        SettingsGroup(title: "Photos") { PhotosRows(model: model) }
        SettingsGroup(title: "iCloud Drive") { DriveRows(model: model) }
        SettingsGroup(title: "Other Folders") { FolderRows(model: model) }
    }
}

/// Copy Photos, Photos access and Shared Albums, as rows of a card.
struct PhotosRows: View {
    let model: AppModel

    var body: some View {
        TileRow("Copy Photos", tile: .source("photos")) {
            RowSwitch("Copy Photos", isOn: model.setting(\.photosOn, rebuild: true))
        }
        PhotosAccessRow(model: model).underRow()
        RowDivider()
        TileRow("Include Shared Albums",
                subtitle: "Copied at the reduced size Apple keeps them in, in their own folder.",
                tile: IconTile("person.2.fill", color: Palette.photos)) {
            RowSwitch("Include Shared Albums", isOn: model.setting(\.sharedAlbumsOn, rebuild: true))
        }
        .disabled(!model.settings.photosOn)
    }
}

/// iCloud Drive, chosen or still to choose, as rows of a card.
struct DriveRows: View {
    let model: AppModel
    @State private var result: PickResult?

    var body: some View {
        if let path = model.settings.pickedPaths["drive"], model.settings.drive != nil {
            TileRow("Copy iCloud Drive", subtitle: path, tile: .source("drive")) {
                RowSwitch("Copy iCloud Drive", isOn: model.setting(\.driveOn, rebuild: true))
            }
            Button("Choose iCloud Drive Again…") { result = model.chooseDrive() }
                .buttonStyle(.link)
                .font(.caption)
                .underRow()
        } else {
            TileRow("iCloud Drive",
                    subtitle: "In the window that opens, iCloud Drive is already open: click Choose.",
                    tile: .source("drive")) {
                Button("Choose iCloud Drive…") { result = model.chooseDrive() }
            }
        }
        if let notice = result.flatMap(model.notice(for:)) {
            NoteLine(symbol: "exclamationmark.triangle.fill", text: notice, tint: .orange).underRow()
        }
    }
}

/// Each other folder with its switch, and the button to add one, as rows of a card.
struct FolderRows: View {
    let model: AppModel
    @State private var result: PickResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.settings.folders) { folder in
                TileRow(folder.name, subtitle: model.settings.pickedPaths[folder.id], tile: .source("folder:\(folder.name)")) {
                    HStack(spacing: 12) {
                        // Taking a folder out stays possible without Pro; only adding is Pro.
                        Button("Remove") { model.removeFolder(folder.id) }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .font(.system(size: 12))
                        RowSwitch(folder.name, isOn: folderBinding(folder.id))
                            .disabled(!model.isPro)
                    }
                }
                RowDivider()
            }
            AddRow(title: "Add a Folder…") { result = model.addFolder() }
            if let notice = result.flatMap(model.notice(for:)) {
                NoteLine(symbol: result == .needsPro ? "sparkles" : "exclamationmark.triangle.fill", text: notice, tint: .orange).underRow()
            }
            if result == .needsPro { BuyProButton(model: model).underRow() }
            if !model.isPro, !model.settings.folders.isEmpty {
                NoteLine(symbol: "lock.fill", text: "These folders aren't copied without Pro.").underRow()
            }
        }
        .onChange(of: model.isPro) { result = nil }
    }

    private func folderBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { model.settings.folders.first { $0.id == id }?.isOn ?? false },
                set: { on in
                    model.update(rebuild: true) { settings in
                        if let index = settings.folders.firstIndex(where: { $0.id == id }) {
                            settings.folders[index].isOn = on
                        }
                    }
                })
    }
}

/// The last row of a card, for adding to it: a plus and the words, in the accent colour.
struct AddRow: View {
    let title: String
    /// The width of the tiles in the rows above, so the plus lines up with them.
    var tile: CGFloat = 26
    let action: () -> Void

    var body: some View {
        HStack {
            Button(action: action) {
                HStack(spacing: 11) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 17))
                        .frame(width: tile)
                    Text(title).font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(Color.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .rowPadding()
    }
}

struct PhotosAccessRow: View {
    let model: AppModel

    var body: some View {
        switch model.photosAccess {
        case .authorized:
            NoteLine(symbol: "checkmark.circle.fill", text: "Photos access is on.", tint: .green)
                .foregroundStyle(.secondary)
        case .limited:
            VStack(alignment: .leading, spacing: 6) {
                NoteLine(symbol: "exclamationmark.triangle.fill",
                         text: "Photos access is limited to some photos, so DewPoint doesn't copy Photos. Allow full access in System Settings.",
                         tint: .orange)
                openSettingsButton
            }
        case .notDetermined:
            Button("Allow Access to Photos…") { Task { await model.requestPhotosAccess() } }
        default:
            VStack(alignment: .leading, spacing: 6) {
                NoteLine(symbol: "exclamationmark.triangle.fill",
                         text: "Photos access is off. Turn it on in System Settings to copy your photos.",
                         tint: .orange)
                openSettingsButton
            }
        }
    }

    private var openSettingsButton: some View {
        Button("Open System Settings") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
        }
    }
}

// MARK: Destinations

struct DestinationsSection: View {
    let model: AppModel

    var body: some View {
        SettingsGroup(footer: "A folder on your NAS, or any disk your Mac can mount. DewPoint never deletes anything there.") {
            DestinationRows(model: model)
        }
    }
}

/// Each destination, and the button to add one, as rows of a card.
struct DestinationRows: View {
    let model: AppModel
    @State private var result: PickResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.settings.destinations) { destination in
                DestinationSettingsRow(model: model, destination: destination)
                RowDivider(tile: 30)
            }
            AddRow(title: model.settings.destinations.isEmpty ? "Choose a Destination…" : "Add a Destination…", tile: 30) {
                result = model.addDestination()
            }
            if let notice = result.flatMap(model.notice(for:)) {
                NoteLine(symbol: result == .needsPro ? "sparkles" : "exclamationmark.triangle.fill", text: notice, tint: .orange)
                    .underRow(tile: 30)
            }
            if result == .needsPro { BuyProButton(model: model).underRow(tile: 30) }
        }
        .onChange(of: model.isPro) { result = nil }
    }
}

struct DestinationSettingsRow: View {
    let model: AppModel
    let destination: Destination
    @State private var name = ""
    @State private var notice: String?
    @State private var confirmRemove = false
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                IconTile.destination(active: !locked, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Name", text: $name)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                        .focused($editing)
                        .onSubmit { model.renameDestination(destination.id, to: name) }
                        .onChange(of: editing) { _, now in
                            if !now { model.renameDestination(destination.id, to: name) }
                        }
                        .help("Click to rename")
                    if let path = model.settings.pickedPaths[destination.id] {
                        Text(path).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 12)
                Button("Choose Again…") { notice = model.notice(for: model.chooseDestinationAgain(destination.id)) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.accentColor)
                    .font(.system(size: 12))
                    .help("For a folder that was moved or renamed. What was copied to it still counts.")
                Button("Remove") { confirmRemove = true }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))
            }
            .rowPadding()
            if locked {
                NoteLine(symbol: "lock.fill", text: ProLimits.lockedDestination).underRow(tile: 30)
            }
            if let notice {
                NoteLine(symbol: "exclamationmark.triangle.fill", text: notice, tint: .orange).underRow(tile: 30)
            }
        }
        .onAppear { name = destination.name }
        .onChange(of: destination.name) { _, new in name = new }
        .confirmationDialog("Stop copying to \(destination.name)?", isPresented: $confirmRemove) {
            Button("Stop Copying to \(destination.name)", role: .destructive) { model.removeDestination(destination.id) }
        } message: {
            Text("Nothing on it is deleted. If you add it again later, DewPoint copies everything to it again.")
        }
    }

    private var locked: Bool {
        !model.isActive(destination) && model.settings.setupDone
    }
}

// MARK: Schedule

private enum ScheduleKind: Hashable {
    case manual, hourly, everySixHours, daily
}

struct ScheduleSection: View {
    let model: AppModel

    var body: some View {
        SettingsGroup(title: "Backups",
                      footer: model.settings.schedule == .manual
                          ? "DewPoint copies only when you ask."
                          : "DewPoint also starts copying as soon as a destination is there again.") {
            TileRow("Back up", tile: IconTile("clock.fill", color: Palette.schedule)) {
                Picker("Back up", selection: kind) {
                    Text("Every hour").tag(ScheduleKind.hourly)
                    Text("Every 6 hours").tag(ScheduleKind.everySixHours)
                    Text("Once a day").tag(ScheduleKind.daily)
                    Text("Only when I click Back Up Now").tag(ScheduleKind.manual)
                }
                .labelsHidden()
                .fixedSize()
            }
            if case .daily = model.settings.schedule {
                RowDivider()
                TileRow("At", tile: IconTile("alarm.fill", color: Palette.schedule)) {
                    DatePicker("At", selection: dailyTime, displayedComponents: .hourAndMinute)
                        .labelsHidden()
                        .fixedSize()
                }
            }
        }
        SettingsGroup(title: "Reminders and Disk Space") {
            TileRow("Remind me after \(model.settings.reminderDays) \(model.settings.reminderDays == 1 ? "day" : "days")",
                    subtitle: "When a destination hasn't been seen for this long and something is waiting for it. Days the Mac was asleep don't count.",
                    tile: IconTile("bell.fill", color: Palette.reminders)) {
                Stepper("Remind me after \(model.settings.reminderDays) \(model.settings.reminderDays == 1 ? "day" : "days")",
                        value: model.setting(\.reminderDays, rebuild: false), in: 1...60)
                    .labelsHidden()
            }
            RowDivider()
            TileRow("Pause when the Mac has less than \(model.settings.diskFloorGB) GB free",
                    subtitle: "Files are fetched to the Mac before they are copied.",
                    tile: IconTile("internaldrive.fill", color: Palette.lowDisk)) {
                Stepper("Pause when the Mac has less than \(model.settings.diskFloorGB) GB free",
                        value: Binding(get: { model.settings.diskFloorGB }, set: { model.setDiskFloor($0) }),
                        in: 5...500, step: 5)
                    .labelsHidden()
            }
        }
    }

    private var kind: Binding<ScheduleKind> {
        Binding(get: {
            switch model.settings.schedule {
            case .manual: return .manual
            case .hourly: return .hourly
            case .everySixHours: return .everySixHours
            case .daily: return .daily
            }
        }, set: { kind in
            let schedule: RunSchedule
            switch kind {
            case .manual: schedule = .manual
            case .hourly: schedule = .hourly
            case .everySixHours: schedule = .everySixHours
            case .daily: schedule = .daily(hour: 2, minute: 0)
            }
            model.update(rebuild: false) { $0.schedule = schedule }
            model.log.write("Schedule: \(schedule)")
        })
    }

    private var dailyTime: Binding<Date> {
        Binding(get: {
            guard case let .daily(hour, minute) = model.settings.schedule else { return .now }
            return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? .now
        }, set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            model.update(rebuild: false) { $0.schedule = .daily(hour: parts.hour ?? 2, minute: parts.minute ?? 0) }
        })
    }
}

// MARK: General

struct GeneralSection: View {
    let model: AppModel

    var body: some View {
        SettingsGroup {
            TileRow("Open DewPoint when you log in", tile: IconTile("power", color: Palette.login)) {
                RowSwitch("Open DewPoint when you log in",
                          isOn: Binding(get: { model.openAtLogin }, set: { model.openAtLogin = $0 }))
            }
            if model.loginNeedsApproval {
                NoteLine(symbol: "exclamationmark.triangle.fill",
                         text: "Allow DewPoint in System Settings, General, Login Items.", tint: .orange).underRow()
            }
            if let error = model.loginError {
                NoteLine(symbol: "xmark.octagon.fill", text: error, tint: .red).underRow()
            }
        }
        SettingsGroup {
            TileRow("Activity log", subtitle: "Every copy and check, with any errors. Useful to send when asking for help.",
                    tile: IconTile("doc.text", color: Palette.lowDisk)) {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.log.url]) }
            }
        }
        if model.pro.canPurchase { ProSection(model: model) }
        AboutCard()
    }
}

/// The app's icon, name and version, and what it does.
struct AboutCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                AppIcon(size: 64)
                VStack(alignment: .leading, spacing: 2) {
                    Text("DewPoint").font(.system(size: 17, weight: .semibold))
                    Text(version).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("DewPoint copies your photos and files to your own NAS, one file at a time, newest first. Every copy is read back and checked before it counts, and checked again every 30 days. It never changes or deletes anything in your library, and never deletes anything at a destination.")
                .font(.system(size: 12.5))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Each destination has a SHA256SUMS file, so you can check the copy without DewPoint:")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("shasum -a 256 -c SHA256SUMS")
                    .font(.system(size: 11.5, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary.opacity(0.8), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .textSelection(.enabled)
            }
        }
        .card(padding: 16)
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "Version \(short) (\($0))" } ?? "Version \(short)"
    }
}

// MARK: Pro

/// Buying Pro, in a build that sells it. Apple's own sheet takes the payment.
struct ProSection: View {
    let model: AppModel
    @State private var restoring = false
    @State private var notice: String?

    var body: some View {
        ProOffer(isPro: model.isPro, price: model.pro.price ?? ProLimits.fallbackPrice, restoring: restoring, notice: notice) {
            BuyProButton(model: model)
        } restore: {
            restoring = true
            Task {
                notice = await model.restorePurchases()
                restoring = false
            }
        }
    }
}

/// How Pro looks: an offer on a soft gradient, or a thank you once it's bought.
struct ProOffer<Buy: View>: View {
    let isPro: Bool
    let price: String
    let restoring: Bool
    let notice: String?
    @ViewBuilder let buy: Buy
    let restore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                IconTile.pro(size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("DewPoint Pro").font(.system(size: 15, weight: .semibold))
                    Text(isPro ? "Unlocked" : "One payment of \(price)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if isPro { DoneTick(size: 20) }
            }
            if isPro {
                Text("DewPoint Pro is unlocked. Thank you.").font(.system(size: 12.5))
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    Feature(symbol: "externaldrive.fill.badge.plus", text: "Copy to several destinations")
                    Feature(symbol: "folder.fill.badge.plus", text: "Copy other folders on your Mac")
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Copy to several destinations, and copy other folders on your Mac. One payment of \(price).")
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    buy.buttonStyle(.borderedProminent).controlSize(.large)
                    Button("Restore Purchases", action: restore)
                        .buttonStyle(.link)
                        .disabled(restoring)
                }
                if let notice {
                    NoteLine(symbol: "exclamationmark.triangle.fill", text: notice, tint: .orange)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            ZStack {
                shape.fill(.quaternary.opacity(0.35))
                shape.fill(LinearGradient(colors: [Color(red: 1.0, green: 0.62, blue: 0.20).opacity(0.16),
                                                   Color(red: 0.95, green: 0.33, blue: 0.55).opacity(0.13)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                shape.strokeBorder(LinearGradient(colors: [Color(red: 1.0, green: 0.62, blue: 0.20).opacity(0.45),
                                                           Color(red: 0.95, green: 0.33, blue: 0.55).opacity(0.35)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing),
                                   lineWidth: 1)
            }
        }
    }

    private struct Feature: View {
        let symbol: String
        let text: String

        var body: some View {
            Label {
                Text(text).font(.system(size: 12.5))
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(Palette.pro)
                    .frame(width: 22)
            }
        }
    }
}

/// "Buy DewPoint Pro", shown only where Pro can be bought and isn't yet.
struct BuyProButton: View {
    let model: AppModel
    @State private var buying = false
    @State private var failure: String?

    var body: some View {
        if model.pro.canPurchase, !model.isPro {
            VStack(alignment: .leading, spacing: 6) {
                Button("Buy DewPoint Pro, \(model.pro.price ?? ProLimits.fallbackPrice)…") {
                    buying = true
                    Task {
                        failure = await model.buyPro()
                        buying = false
                    }
                }
                .disabled(buying || model.pro.buyHeldBack)
                if model.pro.waitingForApproval {
                    Text(ProLimits.waitingForApproval).font(.caption).foregroundStyle(.secondary)
                } else if let failure {
                    Text(failure).font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }
}
