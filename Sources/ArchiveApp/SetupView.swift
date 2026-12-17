import AppKit
import ArchiveCore
import SwiftUI

/// First launch: Photos access, iCloud Drive, other folders (Pro) and a destination.
/// Nothing is asked for until the user clicks.
struct SetupView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Text("DewPoint copies your photos and files to a folder on your NAS, one file at a time, newest first, and checks every copy. It never changes or deletes anything in your library, and never deletes anything on the NAS.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                SourcesSection(model: model)
                DestinationsSection(model: model)
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text(missing ?? "Ready. DewPoint starts copying when the destination is there.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                if model.settings.setupDone {
                    Button("Close") { dismissWindow(id: "setup") }
                } else {
                    Button("Finish") {
                        model.finishSetup()
                        dismissWindow(id: "setup")
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(missing != nil)
                }
            }
            .padding(14)
        }
        .frame(width: 560, height: 640)
        .onAppear {
            model.refreshPhotosAccess()
            NSApp.activate()
        }
    }

    /// What still has to be picked before setup can finish.
    private var missing: String? {
        let settings = model.settings
        let photos = settings.photosOn && (model.photosAccess == .authorized || model.photosAccess == .limited)
        let drive = settings.driveOn && settings.drive != nil
        let folders = model.isPro && settings.folders.contains { $0.isOn }
        if !photos && !drive && !folders { return "Allow Photos access or choose iCloud Drive." }
        if settings.destinations.isEmpty { return "Choose a destination." }
        return nil
    }
}
