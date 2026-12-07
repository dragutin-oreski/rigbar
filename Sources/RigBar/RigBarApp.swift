import AppKit
import RigCore
import SwiftUI

@main
struct RigBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: AppModel.shared)
        } label: {
            MenuBarLabel(model: AppModel.shared)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Belt and braces with LSUIElement: no Dock icon even when run as a bare binary.
        NSApplication.shared.setActivationPolicy(.accessory)
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            Task { @MainActor in exit(PanelSnapshot.render(to: args[i + 1], dark: args.contains("--dark")) ? 0 : 1) }
            return
        }
        Task { @MainActor in AppModel.shared.start() }
    }
}

/// `RigBar --snapshot out.png [--dark]` renders the panel with live data to a PNG and exits (dev aid).
@MainActor
enum PanelSnapshot {
    static func render(to path: String, dark: Bool) -> Bool {
        let model = AppModel.shared
        model.refreshForSnapshot()
        let view = PanelView(model: model, staticLayout: true)
            .environment(\.colorScheme, dark ? .dark : .light)
            .background(dark ? Color.black : Color.white)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }
}
