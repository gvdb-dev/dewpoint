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

    /// With `-demo-dark`, also draws every window alone, in dark and light, as `dark-*.png`
    /// and `check-*.png`, for checking the look. They are not App Store screenshots.
    static let checks = CommandLine.arguments.contains("-demo-dark")

    static func render(_ model: AppModel, to folder: URL) async {
        NSApp.appearance = NSAppearance(named: .aqua)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let popover = await capture(PopoverView(model: model))
        // Settings' tab bar is the window's own view, so it is drawn with each tab.
        let sources = await capture(settings(model, .sources))
        let schedule = await capture(settings(model, .schedule))
        model.showProblems(for: DemoState.synology)
        let problems = await capture(ProblemsView(model: model))

        save(MenuScene(title: "Every copy checked",
                       subtitle: "Your iCloud photos and files, copied to your own NAS. Each copy is read back and its SHA-256 matched before it counts.",
                       state: model.overallState, popover: popover), "1-every-copy-checked", to: folder)
        save(WindowScene(title: "No Apple ID password on your NAS",
                         subtitle: "Your Mac reads through Apple's own Photos and Finder, so nothing else ever signs in to iCloud.",
                         windowTitle: "DewPoint Settings", content: sources), "2-no-password", to: folder)
        save(WindowScene(title: "Switch the NAS on when you like",
                         subtitle: "DewPoint waits while it's off, catches up when it's back, and tells you when it's safe to switch off.",
                         windowTitle: "DewPoint Settings", content: schedule,
                         notice: "Synology is caught up. Safe to switch off."), "3-waits", to: folder)
        save(WindowScene(title: "Nothing goes quietly wrong",
                         subtitle: "Every copy is checked again every 30 days. One that doesn't match is named, and copied again.",
                         windowTitle: "Problems", content: problems), "4-problems", to: folder)

        guard checks else { return }
        for (appearance, prefix) in [(NSAppearance.Name.aqua, "check"), (.darkAqua, "dark")] {
            NSApp.appearance = NSAppearance(named: appearance)
            write(await capture(PopoverView(model: model)), "\(prefix)-panel", to: folder)
            for tab in SettingsTab.allCases {
                write(await capture(settings(model, tab)), "\(prefix)-settings-\(tab.rawValue)", to: folder)
            }
            write(await capture(ProblemsView(model: model)), "\(prefix)-problems", to: folder)
            write(await capture(SetupSteps(model: model)), "\(prefix)-setup", to: folder)
            write(await capture(ProOfferSample().frame(width: 552).padding(24)), "\(prefix)-pro-offer", to: folder)
            model.showProblems(for: DemoState.backupDisk)
            write(await capture(ProblemsView(model: model)), "\(prefix)-problems-empty", to: folder)
            model.showProblems(for: DemoState.synology)
        }
        // Increase Contrast, in light and dark, for the panel and every Settings tab.
        for (appearance, prefix) in [(NSAppearance.Name.accessibilityHighContrastAqua, "check-contrast"),
                                     (.accessibilityHighContrastDarkAqua, "check-contrast-dark")] {
            NSApp.appearance = NSAppearance(named: appearance)
            write(await capture(PopoverView(model: model).environment(\._colorSchemeContrast, .increased)),
                  "\(prefix)-panel", to: folder)
            for tab in SettingsTab.allCases {
                write(await capture(settings(model, tab).environment(\._colorSchemeContrast, .increased)),
                      "\(prefix)-settings-\(tab.rawValue)", to: folder)
            }
        }
        NSApp.appearance = NSAppearance(named: .aqua)
    }

    /// One tab of Settings with its tab bar, as the window shows it.
    private static func settings(_ model: AppModel, _ tab: SettingsTab) -> some View {
        VStack(spacing: 0) {
            SettingsTabBar(selection: .constant(tab))
            SettingsPage(model: model, tab: tab)
        }
    }

    /// Writes one drawn view as it is, at twice its size.
    private static func write(_ image: NSImage, _ name: String, to folder: URL) {
        guard let rep = image.representations.first as? NSBitmapImageRep,
              let png = rep.representation(using: .png, properties: [:]) else {
            print("Couldn't draw \(name)")
            return
        }
        do {
            try png.write(to: folder.appendingPathComponent("\(name).png"))
        } catch {
            print("Couldn't write \(name): \(error)")
        }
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
        // Views that measure their content (a scrolled list) may have grown since.
        host.frame.size = host.fittingSize
        window.setContentSize(host.frame.size)
        try? await Task.sleep(for: .milliseconds(300))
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

/// The Pro offer as a build that sells Pro shows it before it's bought (demo mode is Pro).
private struct ProOfferSample: View {
    var body: some View {
        ProOffer(isPro: false, price: "US$4.99", restoring: false, notice: nil) {
            Button("Buy DewPoint Pro, US$4.99…") {}
        } restore: {}
    }
}

/// A borderless window that may still be the key window (see `capture`).
private final class ShotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// The ink of the headings: the night blue of the icon's plate.
private let ink = Color(red: 0.07, green: 0.12, blue: 0.22)

/// Early morning: a pale sky warming to first light at the bottom right, with a few soft
/// drops of dew out of focus.
private struct Morning: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.88, green: 0.93, blue: 0.98),
                                    Color(red: 0.93, green: 0.92, blue: 0.94),
                                    Color(red: 0.99, green: 0.88, blue: 0.78)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Color(red: 1.0, green: 0.80, blue: 0.58).opacity(0.75), .clear],
                           center: UnitPoint(x: 0.85, y: 1.05), startRadius: 0, endRadius: 760)
            RadialGradient(colors: [Color(red: 0.72, green: 0.84, blue: 0.97).opacity(0.7), .clear],
                           center: UnitPoint(x: 0.05, y: 0.0), startRadius: 0, endRadius: 700)
            Dew(x: 0.07, y: 0.86, size: 120)
            Dew(x: 0.44, y: 0.12, size: 46)
            Dew(x: 0.53, y: 0.93, size: 70)
            Dew(x: 0.96, y: 0.20, size: 90)
        }
    }
}

/// One drop of dew, out of focus.
private struct Dew: View {
    let x: CGFloat
    let y: CGFloat
    let size: CGFloat

    var body: some View {
        GeometryReader { geometry in
            Circle()
                .fill(RadialGradient(colors: [.white.opacity(0.75), .white.opacity(0.15)],
                                     center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: size * 0.6))
                .overlay(Circle().strokeBorder(.white.opacity(0.6), lineWidth: 1.5))
                .frame(width: size, height: size)
                .blur(radius: size / 14)
                .position(x: geometry.size.width * x, y: geometry.size.height * y)
        }
    }
}

/// The app's icon and name, then the heading.
private struct Heading: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 46, height: 46)
                Text("DewPoint")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(ink.opacity(0.75))
            }
            Text(title)
                .font(.system(size: 64, weight: .bold))
                .tracking(-1.2)
                .lineSpacing(-4)
                .foregroundStyle(ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(subtitle)
                .font(.system(size: 25))
                .lineSpacing(5)
                .foregroundStyle(ink.opacity(0.68))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 520, alignment: .leading)
    }
}

/// A soft, deep shadow under a window or menu, as macOS draws it.
private struct Lifted: ViewModifier {
    let radius: CGFloat

    func body(content: Content) -> some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.black.opacity(0.12), lineWidth: 0.75))
            .shadow(color: ink.opacity(0.10), radius: 3, y: 1)
            .shadow(color: ink.opacity(0.22), radius: 40, y: 24)
    }
}

/// A light menu bar with DewPoint's icon, and its menu open below it.
private struct MenuScene: View {
    let title: String
    let subtitle: String
    let state: OverallState
    let popover: NSImage
    private let zoom: CGFloat = 1.5

    var body: some View {
        ZStack(alignment: .topLeading) {
            Morning()
            HStack(spacing: 20) {
                Image(systemName: "apple.logo").font(.system(size: 15))
                Text("Finder").bold()
                Text("File"); Text("Edit"); Text("View"); Text("Go"); Text("Window"); Text("Help")
                Spacer()
                MenuBarLabel(state: state)
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background(ink.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Image(systemName: "wifi"); Image(systemName: "battery.75percent")
                Text("Thu 17 Dec  09:41")
            }
            .font(.system(size: 14))
            .foregroundStyle(ink.opacity(0.85))
            .padding(.horizontal, 18)
            .frame(height: 32)
            .background(.white.opacity(0.45))
            HStack(alignment: .center, spacing: 0) {
                Heading(title: title, subtitle: subtitle)
                    .padding(.leading, 110)
                Spacer()
            }
            .frame(width: 1440, height: 900)
            Image(nsImage: popover)
                .resizable()
                .frame(width: popover.size.width * zoom, height: popover.size.height * zoom)
                .modifier(Lifted(radius: 16))
                .position(x: 1440 - 150 - popover.size.width * zoom / 2,
                          y: 44 + popover.size.height * zoom / 2)
        }
        .frame(width: 1440, height: 900)
    }
}

/// A window of the app beside the heading, and a notification above it if there is one.
private struct WindowScene: View {
    let title: String
    let subtitle: String
    let windowTitle: String
    let content: NSImage
    var notice: String? = nil

    var body: some View {
        ZStack {
            Morning()
            HStack(alignment: .center, spacing: 0) {
                Heading(title: title, subtitle: subtitle)
                    .padding(.leading, 110)
                Spacer()
                VStack(alignment: .trailing, spacing: 34) {
                    if let notice { Notice(text: notice) }
                    window
                }
                .padding(.trailing, 90)
            }
        }
        .frame(width: 1440, height: 900)
    }

    private var window: some View {
        VStack(spacing: 0) {
            ZStack {
                HStack(spacing: 8) {
                    Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                    Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18))
                    Circle().fill(Color(red: 0.16, green: 0.79, blue: 0.25))
                    Spacer()
                }
                .frame(height: 12)
                .padding(.horizontal, 13)
                Text(windowTitle).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            }
            .frame(width: content.size.width, height: 30)
            .background(barColor)
            Image(nsImage: content)
        }
        .modifier(Lifted(radius: 12))
        .scaleEffect(scale, anchor: .center)
        .frame(width: content.size.width * scale, height: (content.size.height + 30) * scale)
    }

    /// The title bar in the colour of the window's own top edge, so the two read as one.
    private var barColor: Color {
        guard let rep = content.representations.first as? NSBitmapImageRep,
              let colour = rep.colorAt(x: 4, y: 4) else { return Color(nsColor: .windowBackgroundColor) }
        return Color(nsColor: colour)
    }

    /// As large as fits beside the heading, and under the notification if there is one.
    private var scale: CGFloat {
        let height: CGFloat = notice == nil ? 760 : 600
        return min(1.4, 700 / content.size.width, height / (content.size.height + 30))
    }
}

/// A notification as macOS shows it, from DewPoint.
private struct Notice: View {
    let text: String

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("DewPoint").font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Text("now").font(.system(size: 14)).foregroundStyle(.secondary)
                }
                Text(text).font(.system(size: 16))
            }
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(width: 480)
        .background(.white.opacity(0.88), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 1))
        .shadow(color: ink.opacity(0.18), radius: 26, y: 14)
    }
}
#endif
