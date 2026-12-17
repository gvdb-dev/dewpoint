import AppKit
import ArchiveCore
import Photos
import SwiftUI

struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            Form { SourcesSection(model: model) }
                .formStyle(.grouped)
                .tabItem { Label("Sources", systemImage: "photo.on.rectangle") }
            Form { DestinationsSection(model: model) }
                .formStyle(.grouped)
                .tabItem { Label("Destinations", systemImage: "externaldrive.connected.to.line.below") }
            Form { ScheduleSection(model: model) }
                .formStyle(.grouped)
                .tabItem { Label("Schedule", systemImage: "clock") }
            Form { GeneralSection(model: model) }
                .formStyle(.grouped)
                .tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 560, height: 520)
        .onAppear {
            model.refreshPhotosAccess()
            // An Ask to Buy may have been declined, which sends nothing back.
            model.pro.allowBuyingAgain()
        }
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
    @State private var driveResult: PickResult?
    @State private var folderResult: PickResult?

    var body: some View {
        Section("Photos") {
            Toggle("Copy Photos", isOn: model.setting(\.photosOn, rebuild: true))
            PhotosAccessRow(model: model)
            Toggle(isOn: model.setting(\.sharedAlbumsOn, rebuild: true)) {
                Text("Include Shared Albums")
                Text("Copied at the reduced size Apple keeps them in, in their own folder.")
            }
            .disabled(!model.settings.photosOn)
        }
        Section("iCloud Drive") {
            if let path = model.settings.pickedPaths["drive"], model.settings.drive != nil {
                Toggle(isOn: model.setting(\.driveOn, rebuild: true)) {
                    Text("Copy iCloud Drive")
                    Text(path).truncationMode(.middle)
                }
                Button("Choose iCloud Drive Again…") { driveResult = model.chooseDrive() }
            } else {
                Button("Choose iCloud Drive…") { driveResult = model.chooseDrive() }
                Text("In the window that opens, iCloud Drive is already open: click Choose.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let notice = driveResult.flatMap(model.notice(for:)) {
                Text(notice).font(.caption).foregroundStyle(.orange)
            }
        }
        Section("Other Folders") {
            ForEach(model.settings.folders) { folder in
                // On the first line's baseline, so Remove sits level with the switch.
                HStack(alignment: .firstTextBaseline) {
                    Toggle(isOn: folderBinding(folder.id)) {
                        Text(folder.name)
                        Text(model.settings.pickedPaths[folder.id] ?? "").truncationMode(.middle)
                    }
                    .disabled(!model.isPro)
                    // Taking a folder out stays possible without Pro; only adding is Pro.
                    Button("Remove") { model.removeFolder(folder.id) }
                }
            }
            Button("Add a Folder…") { folderResult = model.addFolder() }
            if let notice = folderResult.flatMap(model.notice(for:)) {
                Text(notice).font(.caption).foregroundStyle(.orange)
            }
            if folderResult == .needsPro { BuyProButton(model: model) }
            if !model.isPro, !model.settings.folders.isEmpty {
                Text("These folders aren't copied without Pro.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: model.isPro) { folderResult = nil }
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

struct PhotosAccessRow: View {
    let model: AppModel

    var body: some View {
        switch model.photosAccess {
        case .authorized:
            Label("Photos access is on.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        case .limited:
            VStack(alignment: .leading, spacing: 4) {
                Text("Photos access is limited to some photos, so only those are copied. Allow full access in System Settings to copy them all.")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                openSettingsButton
            }
        case .notDetermined:
            Button("Allow Access to Photos…") { Task { await model.requestPhotosAccess() } }
        default:
            VStack(alignment: .leading, spacing: 4) {
                Text("Photos access is off. Turn it on in System Settings to copy your photos.")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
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
    @State private var result: PickResult?

    var body: some View {
        Section {
            ForEach(model.settings.destinations) { destination in
                DestinationSettingsRow(model: model, destination: destination)
            }
            Button(model.settings.destinations.isEmpty ? "Choose a Destination…" : "Add a Destination…") {
                result = model.addDestination()
            }
            if let notice = result.flatMap(model.notice(for:)) {
                Text(notice).font(.caption).foregroundStyle(.orange)
            }
            if result == .needsPro { BuyProButton(model: model) }
        } header: {
            Text("Destinations")
        } footer: {
            Text("A folder on your NAS, or any disk your Mac can mount. DewPoint never deletes anything there.")
                .font(.caption).foregroundStyle(.secondary)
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
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Name", text: $name)
                    .focused($editing)
                    .onSubmit { model.renameDestination(destination.id, to: name) }
                    .onChange(of: editing) { _, now in
                        if !now { model.renameDestination(destination.id, to: name) }
                    }
                Button("Choose Again…") { notice = model.notice(for: model.chooseDestinationAgain(destination.id)) }
                    .help("For a folder that was moved or renamed. What was copied to it still counts.")
                Button("Remove") { confirmRemove = true }
            }
            if let path = model.settings.pickedPaths[destination.id] {
                Text(path).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
            }
            if !model.isActive(destination), model.settings.setupDone {
                Text(ProLimits.lockedDestination).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice { Text(notice).font(.caption).foregroundStyle(.orange) }
        }
        .onAppear { name = destination.name }
        .onChange(of: destination.name) { _, new in name = new }
        .confirmationDialog("Stop copying to \(destination.name)?", isPresented: $confirmRemove) {
            Button("Stop Copying to \(destination.name)", role: .destructive) { model.removeDestination(destination.id) }
        } message: {
            Text("Nothing on it is deleted. If you add it again later, DewPoint copies everything to it again.")
        }
    }
}

// MARK: Schedule

private enum ScheduleKind: Hashable {
    case manual, hourly, everySixHours, daily
}

struct ScheduleSection: View {
    let model: AppModel

    var body: some View {
        Section {
            Picker("Back up", selection: kind) {
                Text("Every hour").tag(ScheduleKind.hourly)
                Text("Every 6 hours").tag(ScheduleKind.everySixHours)
                Text("Once a day").tag(ScheduleKind.daily)
                Text("Only when I click Back Up Now").tag(ScheduleKind.manual)
            }
            if case .daily = model.settings.schedule {
                DatePicker("At", selection: dailyTime, displayedComponents: .hourAndMinute)
            }
        } footer: {
            Text(model.settings.schedule == .manual
                 ? "DewPoint copies only when you ask."
                 : "DewPoint also starts copying as soon as a destination is there again.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section {
            Stepper(value: model.setting(\.reminderDays, rebuild: false), in: 1...60) {
                Text("Remind me after \(model.settings.reminderDays) \(model.settings.reminderDays == 1 ? "day" : "days")")
                Text("When a destination hasn't been seen for this long and something is waiting for it. Days the Mac was asleep don't count.")
            }
            Stepper(value: model.setting(\.diskFloorGB, rebuild: true), in: 5...500, step: 5) {
                Text("Pause when the Mac has less than \(model.settings.diskFloorGB) GB free")
                Text("Files are fetched to the Mac before they are copied.")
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
        Section {
            Toggle("Open DewPoint when you log in", isOn: Binding(get: { model.openAtLogin },
                                                                   set: { model.openAtLogin = $0 }))
            if model.loginNeedsApproval {
                Text("Allow DewPoint in System Settings, General, Login Items.").font(.caption).foregroundStyle(.orange)
            }
            if let error = model.loginError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        if model.pro.canPurchase { ProSection(model: model) }
        Section("About") {
            Text("DewPoint copies your photos and files to your own NAS, one file at a time, newest first. Every copy is read back and checked before it counts, and checked again every 30 days. It never changes or deletes anything in your library, and never deletes anything at a destination.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Text("Each destination has a SHA256SUMS file, so you can check the copy without DewPoint: shasum -a 256 -c SHA256SUMS")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}

// MARK: Pro

/// Buying Pro, in a build that sells it. Apple's own sheet takes the payment.
struct ProSection: View {
    let model: AppModel
    @State private var restoring = false
    @State private var notice: String?

    var body: some View {
        Section("DewPoint Pro") {
            if model.isPro {
                Label("DewPoint Pro is unlocked. Thank you.", systemImage: "checkmark.seal")
            } else {
                Text("Copy to several destinations, and copy other folders on your Mac. One payment of \(model.pro.price ?? ProLimits.fallbackPrice).")
                    .fixedSize(horizontal: false, vertical: true)
                BuyProButton(model: model)
                Button("Restore Purchases") {
                    restoring = true
                    Task {
                        notice = await model.restorePurchases()
                        restoring = false
                    }
                }
                .disabled(restoring)
                if let notice { Text(notice).font(.caption).foregroundStyle(.orange) }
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
