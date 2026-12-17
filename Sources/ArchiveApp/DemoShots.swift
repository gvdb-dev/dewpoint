#if DEBUG
import AppKit
import ArchiveCore
import SwiftUI

/// The App Store screenshots (2880 x 1800), drawn from the app's own views in demo mode.
/// `Scripts/make-screenshots.sh` runs `DewPoint -demo -demo-shots <folder>`; the app writes
/// the pictures there and quits. The views are drawn in a window far off the screen, and
/// nothing on the screen is captured. The app comes to the front for a few seconds while
/// it draws, so its switches show their colour.
@MainActor
enum DemoShots {
    /// Where to write the screenshots, if asked.
    static let folder: URL? = {
        let arguments = CommandLine.arguments
        guard DemoMode.isOn, let index = arguments.firstIndex(of: "-demo-shots"), index + 1 < arguments.count else {
            return nil
        }
        return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    }()

    static func render(_ model: AppModel, to folder: URL) async {
        NSApp.appearance = NSAppearance(named: .aqua)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let popover = await capture(PopoverView(model: model))
        // Settings' tabs are left out: their bar doesn't draw offscreen.
        let sources = await capture(Form { SourcesSection(model: model) }.formStyle(.grouped).frame(width: 560))
        let schedule = await capture(Form { ScheduleSection(model: model) }.formStyle(.grouped).frame(width: 560))
        model.showProblems(for: DemoState.synology)
        let problems = await capture(ProblemsView(model: model).frame(width: 560, height: 240))

        save(SideScene(title: "Every copy checked",
                       subtitle: "Your iCloud photos and files, copied to your own NAS. Each copy is read back and its SHA-256 matched before it counts.",
                       state: model.overallState, popover: popover), "1-every-copy-checked", to: folder)
        save(WindowScene(title: "No Apple ID password on your NAS",
                         subtitle: "Your Mac reads through Apple's own Photos and Finder, so nothing else signs in to iCloud.",
                         windowTitle: "DewPoint Settings", content: sources), "2-no-password", to: folder)
        save(WindowScene(title: "Switch the NAS on when you like",
                         subtitle: "DewPoint waits while it's off, catches up when it's back, and says when it's safe to switch off.",
                         windowTitle: "DewPoint Settings", content: schedule), "3-waits", to: folder)
        save(WindowScene(title: "Nothing goes quietly wrong",
                         subtitle: "Copies are checked again every 30 days. One that doesn't match is named and copied again.",
                         windowTitle: "Problems", content: problems), "4-problems", to: folder)
    }

    /// Draws a view in an offscreen window, at twice its size.
    private static func capture<V: View>(_ view: V) async -> NSImage {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        host.frame.size = host.fittingSize
        let window = ShotWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: host.frame.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        // The front window of the front app, so switches show their colour, not the grey of a
        // window behind. It is far off the screen, and the app quits once drawn.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // Lets SwiftUI lay out and run the views' tasks (the problems list loads in one).
        try? await Task.sleep(for: .seconds(1))
        host.layoutSubtreeIfNeeded()
        let size = host.bounds.size
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        window.orderOut(nil)
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    private static func save<V: View>(_ view: V, _ name: String, to folder: URL) {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            print("Couldn't draw \(name)")
            return
        }
        do {
            try png.write(to: folder.appendingPathComponent("\(name).png"))
            print(name, image.width, image.height)
        } catch {
            print("Couldn't write \(name): \(error)")
        }
    }
}

/// A borderless window that may still be the key window (see `capture`).
private final class ShotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Dawn, as in the icon: night blue at the top, warm light at the bottom.
private struct Dawn: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.07, green: 0.11, blue: 0.19), Color(red: 0.16, green: 0.25, blue: 0.40),
                                Color(red: 0.55, green: 0.55, blue: 0.62), Color(red: 0.96, green: 0.73, blue: 0.44)],
                       startPoint: .top, endPoint: .bottom)
    }
}

private struct Heading: View {
    let title: String
    let subtitle: String
    var alignment: TextAlignment = .center

    var body: some View {
        VStack(alignment: alignment == .center ? .center : .leading, spacing: 14) {
            Text(title).font(.system(size: 52, weight: .bold))
            Text(subtitle).font(.system(size: 24)).opacity(0.8).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(alignment)
    }
}

/// A menu bar with DewPoint's icon, and its menu open below it.
private struct SideScene: View {
    let title: String
    let subtitle: String
    let state: OverallState
    let popover: NSImage

    var body: some View {
        ZStack(alignment: .top) {
            Dawn()
            HStack(spacing: 18) {
                Image(systemName: "apple.logo").font(.system(size: 14))
                Text("Finder").bold()
                Text("File"); Text("Edit"); Text("View"); Text("Go"); Text("Window"); Text("Help")
                Spacer()
                MenuBarLabel(state: state)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(.white.opacity(0.25), in: RoundedRectangle(cornerRadius: 5))
                Image(systemName: "wifi"); Image(systemName: "battery.75percent")
                Text("Thu 17 Dec  09:41")
            }
            .font(.system(size: 13.5))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(height: 30)
            .background(.black.opacity(0.25))
            HStack(alignment: .center, spacing: 0) {
                Heading(title: title, subtitle: subtitle, alignment: .leading)
                    .frame(width: 520, alignment: .leading)
                    .padding(.leading, 100)
                Spacer()
                Image(nsImage: popover)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.black.opacity(0.15)))
                    .shadow(color: .black.opacity(0.4), radius: 24, y: 10)
                    .scaleEffect(1.4, anchor: .topTrailing)
                    .frame(width: popover.size.width * 1.4, height: 820, alignment: .topTrailing)
                    .padding(.trailing, 170)
            }
            .padding(.top, 40)
        }
        .frame(width: 1440, height: 900)
    }
}

/// A window of the app, with its title bar, under a heading.
private struct WindowScene: View {
    let title: String
    let subtitle: String
    let windowTitle: String
    let content: NSImage

    var body: some View {
        ZStack(alignment: .top) {
            Dawn()
            VStack(spacing: 40) {
                Heading(title: title, subtitle: subtitle).frame(width: 1100)
                VStack(spacing: 0) {
                    ZStack {
                        HStack(spacing: 8) {
                            Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                            Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18))
                            Circle().fill(Color(red: 0.16, green: 0.79, blue: 0.25))
                            Spacer()
                        }
                        .frame(height: 12)
                        .padding(.horizontal, 12)
                        Text(windowTitle).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    .frame(width: content.size.width, height: 28)
                    .background(Color(nsColor: .windowBackgroundColor))
                    Image(nsImage: content)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.black.opacity(0.15)))
                .shadow(color: .black.opacity(0.4), radius: 24, y: 10)
                .scaleEffect(scale, anchor: .top)
                .frame(height: (content.size.height + 28) * scale, alignment: .top)
            }
            .padding(.top, 70)
        }
        .frame(width: 1440, height: 900)
    }

    /// As large as fits under the heading.
    private var scale: CGFloat {
        min(1.25, 600 / (content.size.height + 28))
    }
}
#endif
