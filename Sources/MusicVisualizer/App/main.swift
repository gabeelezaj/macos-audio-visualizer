import AppKit
import SwiftUI

/// Handles bare keystrokes before they reach the view hierarchy.
///
/// Subclassing beats `NSEvent.addLocalMonitorForEvents` here: the monitor API hands
/// an `NSEvent` into a `@Sendable` closure, which Swift 6 rightly objects to, and
/// this override runs on the main thread where AppKit events already live.
final class VisualizerApplication: NSApplication {
    /// Set once the delegate has built its window and engine.
    var keyHandler: ((NSEvent) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
           !(keyWindow?.firstResponder is NSTextView),
           let keyHandler,
           keyHandler(event) {
            return
        }
        super.sendEvent(event)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    /// For testing: `VISUALIZER_SETTINGS=<name>` keeps settings apart from the real ones.
    private let engine = VisualizerEngine(
        defaults: ProcessInfo.processInfo.environment["VISUALIZER_SETTINGS"].flatMap(UserDefaults.init(suiteName:)) ?? .standard)
    private var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildWindow()
        (NSApp as? VisualizerApplication)?.keyHandler = { [weak self] event in
            self?.handle(event) ?? false
        }
        engine.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: - Window

    private func buildWindow() {
        let content = ContentView(engine: engine)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1320, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Music Visualizer"
        window.isReleasedWhenClosed = false        // ARC owns it; AppKit must not free it too
        window.delegate = self
        let hosting = NSHostingView(rootView: content)
        // The window sets its own limits. By default SwiftUI re-measures the whole
        // interface for them on every update, which the level meter makes constant.
        hosting.sizingOptions = []
        window.contentView = hosting
        window.minSize = NSSize(width: 720, height: 460)
        window.center()
        window.setFrameAutosaveName("MainWindow")
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidEnterFullScreen(_ notification: Notification) { engine.isFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { engine.isFullScreen = false }

    // MARK: - Keyboard

    /// Returns true when the key was consumed.
    private func handle(_ event: NSEvent) -> Bool {
        // Holding a key down should act once, not flicker full screen on and off.
        if event.isARepeat { return true }

        switch event.keyCode {
        case 123: engine.cycleMode(by: -1); announceMode(); return true    // left arrow
        case 124, 49: engine.cycleMode(by: 1); announceMode(); return true // right arrow, space
        case 53 where engine.isFullScreen: window.toggleFullScreen(nil); return true    // escape
        default: break
        }

        // A dead key arrives as an empty string, so check before treating it as a character.
        guard let characters = event.charactersIgnoringModifiers?.lowercased(),
              characters.count == 1, let key = characters.first else { return false }
        if let mode = VisualMode.forShortcut(key) {
            engine.mode = mode
            announceMode()
            return true
        }

        switch characters {
        case "f": window.toggleFullScreen(nil); return true
        case "c": nextPalette(); return true
        case "r": shuffle(); return true
        case "a": toggleAutoCycle(); return true
        case "s": toggleSettings(); return true
        default: return false
        }
    }

    // MARK: - Menu

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Music Visualizer",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settings = appMenu.addItem(withTitle: "Settings", action: #selector(toggleSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Music Visualizer",
                        action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Music Visualizer",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        for mode in VisualMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectMode(_:)), keyEquivalent: mode.shortcut)
            item.keyEquivalentModifierMask = [.command]
            item.tag = mode.rawValue
            item.target = self
            viewMenu.addItem(item)
        }
        viewMenu.addItem(.separator())
        for (title, selector, key) in [
            ("Next Color Palette", #selector(nextPalette), "c"),
            ("Shuffle", #selector(shuffle), "r"),
            ("Switch Automatically", #selector(toggleAutoCycle), "a")
        ] {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            item.target = self
            viewMenu.addItem(item)
        }
        viewMenu.addItem(.separator())
        let fullScreen = viewMenu.addItem(withTitle: "Enter Full Screen",
                                          action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        if let mode = VisualMode(rawValue: sender.tag) { engine.mode = mode; announceMode() }
    }

    private func announceMode() { engine.announce(engine.mode.title) }

    /// Keeps the menu's checkmarks in step with the settings.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(selectMode(_:)): item.state = item.tag == engine.mode.rawValue ? .on : .off
        case #selector(toggleAutoCycle): item.state = engine.autoCycleInterval != 0 ? .on : .off
        case #selector(toggleSettings): item.state = engine.showsSettings ? .on : .off
        default: break
        }
        return true
    }

    @objc private func toggleSettings() { engine.showsSettings.toggle() }
    @objc private func nextPalette() {
        engine.cyclePalette()
        engine.announce("\(engine.palette.name) colors")
    }
    @objc private func shuffle() {
        engine.randomize()
        engine.announce("\(engine.mode.title), \(engine.palette.name) colors")
    }
    @objc private func toggleAutoCycle() {
        engine.toggleAutoCycle()
        engine.announce(engine.autoCycleDescription)
    }
}

// Offscreen render of the controls, used to review UI changes.
if let flag = CommandLine.arguments.firstIndex(of: "--snapshot"),
   CommandLine.arguments.count > flag + 1 {
    let directory = CommandLine.arguments[flag + 1]
    MainActor.assumeIsolated { Snapshot.run(directory: directory) }
}

// Offscreen render of every visualization, plus checks on the logic behind them.
if let flag = CommandLine.arguments.firstIndex(of: "--render"),
   CommandLine.arguments.count > flag + 1 {
    let directory = CommandLine.arguments[flag + 1]
    MainActor.assumeIsolated { RenderCheck.run(directory: directory) }
}

// Offscreen measurement of how much each visualization flashes.
if let flag = CommandLine.arguments.firstIndex(of: "--flash") {
    let number = CommandLine.arguments.count > flag + 1 ? Int(CommandLine.arguments[flag + 1]) : nil
    MainActor.assumeIsolated { RenderCheck.runFlash(mode: number) }
}

// Headless capture check, used to verify permissions and the audio path.
if let flag = CommandLine.arguments.firstIndex(of: "--diagnose") {
    let path = CommandLine.arguments.count > flag + 1 ? CommandLine.arguments[flag + 1] : nil
    MainActor.assumeIsolated { Diagnostics.run(outputPath: path) }
}

let application = VisualizerApplication.shared
// Top-level code already runs on the main thread; this just tells the compiler so.
let delegate = MainActor.assumeIsolated { AppDelegate() }
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
