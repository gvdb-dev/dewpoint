import AppKit
import ArchiveCore
import SwiftUI

/// First launch: Photos access, iCloud Drive, other folders (Pro) and a destination.
/// Nothing is asked for until the user clicks.
struct SetupView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var contentHeight: CGFloat = 560

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                SetupSteps(model: model)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .frame(height: min(max(contentHeight, 300), 640))
            Divider()
            HStack(spacing: 8) {
                if missing == nil, limitedPhotos {
                    // Setup can finish, but the menu will show Needs a look: said here first.
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text("Photos access is limited, so only your files are copied. DewPoint shows Needs a look until you allow full access.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Image(systemName: missing == nil ? "checkmark.circle.fill" : "info.circle")
                        .foregroundStyle(missing == nil ? Color.green : Color.secondary)
                        .accessibilityHidden(true)
                    Text(missing ?? "Ready. DewPoint starts copying when the destination is there.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if model.settings.setupDone {
                    Button("Close") { dismissWindow(id: "setup") }
                        .controlSize(.large)
                } else {
                    Button("Finish") {
                        model.finishSetup()
                        dismissWindow(id: "setup")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(missing != nil)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: SetupSteps.width)
        .onAppear {
            model.refreshPhotosAccess()
            NSApp.activate()
        }
    }

    /// Photos is on but limited to some photos: it isn't copied (see `SetupRules`).
    private var limitedPhotos: Bool {
        model.settings.photosOn && model.photosAccess == .limited
    }

    /// What still has to be picked before setup can finish.
    private var missing: String? {
        let access: PhotosAccessLevel
        switch model.photosAccess {
        case .authorized: access = .full
        case .limited: access = .limited
        default: access = .none
        }
        return SetupRules.missing(model.settings, photosAccess: access, isPro: model.isPro)
    }
}

/// The welcome and the three steps, unscrolled (the screenshots draw it whole).
struct SetupSteps: View {
    static let width: CGFloat = 600
    let model: AppModel

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 8) {
                AppIcon(size: 84)
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 5)
                Text("Set up DewPoint")
                    .font(.system(size: 24, weight: .bold))
                Text("Copies your photos and files to your own NAS, and checks every copy.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 8)

            VStack(spacing: 14) {
                SetupStep(number: 1, title: "Photos access",
                          text: "DewPoint reads your library through Photos, and never changes anything in it.",
                          done: model.settings.photosOn && model.photosAccess == .authorized,
                          warning: model.settings.photosOn && model.photosAccess == .limited) {
                    PhotosRows(model: model)
                }
                SetupStep(number: 2, title: "iCloud Drive",
                          text: "Copy your files in iCloud Drive too, and other folders on your Mac with Pro.",
                          done: model.settings.driveOn && model.settings.drive != nil) {
                    DriveRows(model: model)
                    RowDivider()
                    FolderRows(model: model)
                }
                SetupStep(number: 3, title: "Destination",
                          text: "A folder on your NAS, or any disk your Mac can mount. DewPoint never deletes anything there.",
                          done: !model.settings.destinations.isEmpty) {
                    DestinationRows(model: model)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 22)
        .frame(width: Self.width)
    }
}

/// One numbered step on a card: its number (a green tick once done), title and what it is
/// for, then its rows.
private struct SetupStep<Content: View>: View {
    let number: Int
    let title: String
    let text: String
    let done: Bool
    /// Something here keeps the step from working (Photos access limited to some photos).
    var warning = false
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 11) {
                StepBadge(number: number, done: done, warning: warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13.5, weight: .semibold))
                    Text(text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Step \(number), \(title)\(done ? ", done" : warning ? ", needs a look" : ""). \(text)")
            Divider().padding(.horizontal, 12)
            content
        }
        .card(padding: nil)
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(done ? Palette.done.opacity(0.35) : warning ? Palette.warning.opacity(0.4) : .clear, lineWidth: 1)
        }
    }
}

/// A step's number in a ring, a green tick once the step is done, or an orange mark when
/// something keeps it from working.
private struct StepBadge: View {
    let number: Int
    let done: Bool
    var warning = false

    var body: some View {
        ZStack {
            if warning {
                Circle().fill(Palette.warning.gradient)
                Image(systemName: "exclamationmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            } else if done {
                Circle().fill(Palette.done.gradient)
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            } else {
                Circle().fill(Color.accentColor.opacity(0.14))
                Text("\(number)")
                    .font(.system(size: 13, weight: .bold).monospacedDigit())
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }
}
