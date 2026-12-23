import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct ProductionHelpMenuCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Notch Sixty Help") {
            openWindow(id: ProductionReferenceNavigator.windowID)
        }
        .keyboardShortcut("?", modifiers: .command)
    }
}

/// The Developer menu: bench and research workspaces kept out of the sidebar.
/// Shown only when the user has turned on "Show developer tools" in Settings.
struct ProductionDeveloperCommands: Commands {
    @ObservedObject var navigation: ProductionNavigation
    @AppStorage(PreferenceKeys.Application.showDeveloperTools)
    private var showDeveloperTools = false

    var body: some Commands {
        if DeveloperToolsPolicy.isShown(
            stored: showDeveloperTools,
            settingsPageEnabled: FeatureFlags.isEnabledProcessWide(.settingsPage),
            policy: FeatureFlags.buildPolicy,
            arguments: ProcessInfo.processInfo.arguments
        ) {
            CommandMenu("Developer") {
                ProductionDeveloperMenuItems(navigation: navigation)
            }
        }
    }
}

struct ProductionDeveloperMenuItems: View {
    @ObservedObject var navigation: ProductionNavigation
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ForEach(ProductionSection.developerTools) { section in
            Button(section.title) {
                openWindow(id: "main")
                navigation.selection = section
            }
        }
    }
}

final class NotchSixtyAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// E30 S5: Cmd-Q and the app menu's Quit ask first while the software volume is turning the sound down.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        QuitVolumeWarning.mayTerminate() ? .terminateNow : .terminateCancel
    }
}

extension View {
    /// Notch Sixty uses switches, never checkboxes. Applied at each window's
    /// root; the style is inherited, so every Toggle below it, including
    /// those in Forms, renders as a switch without a per-call modifier.
    func productionToggleStyle() -> some View {
        toggleStyle(.switch)
    }

    /// Settings' rows are compact, so its switches are two sizes down.
    func productionCompactToggleStyle() -> some View {
        toggleStyle(CompactSwitchToggleStyle())
    }
}

struct CompactSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .controlSize(.mini)
    }
}

@main
struct NotchSixtyApp: App {
    @NSApplicationDelegateAdaptor(NotchSixtyAppDelegate.self) private var appDelegate
    @StateObject private var product: ProductController
    @StateObject private var preferences: ApplicationPreferences
    @StateObject private var featureFlags: FeatureFlags
    @StateObject private var navigation: ProductionNavigation

    /// Held until the process exits; see `ProductInstanceLock`.
    private static var instanceLock: ProductInstanceLock?

    init() {
        Self.claimSingleInstance()
        let controller = ProductController()
        let navigation = ProductionNavigation()
        _product = StateObject(wrappedValue: controller)
        QuitVolumeWarning.engine = controller.audioEngine
        _navigation = StateObject(wrappedValue: navigation)
        // E16 S1: App Intents reach the app through this holder. The service reads `e16.automation` on every command.
        let service = controller.makeControlService()
        AutomationRuntime.shared.install(service: service, navigation: navigation)
        let preferences = ApplicationPreferences()
        _preferences = StateObject(wrappedValue: preferences)
        // E16 S2: the media-key monitor and hotkeys; the monitor moved out of the engine. Skipped while hosting tests.
        if !ProductProcessEnvironment.isHostingTests {
            // E16 S3: the widget state file and the widget intents' route into the control service.
            AutomationRuntime.shared.startWidgetState(service: service)
            // E16 S4: the local API listener starts only when the user has switched it on and `e16.local-api` is on.
            let localAPI = LocalAPIController(service: service)
            AutomationRuntime.shared.localAPI = localAPI
            localAPI.startIfEnabled()
            controller.installAutomationInputs(service: service) { [weak preferences, weak controller] in
                guard let preferences, let controller else { return }
                preferences.showMediaKeyLevel(of: controller.audioEngine)
            }
        }
        _featureFlags = StateObject(wrappedValue: FeatureFlags())
    }

    /// A second process (another copy of the app with the same bundle
    /// identifier, or a relaunch while one is still alive) hands focus to
    /// the running instance and exits before it creates any audio or
    /// recovery state. XCTest hosts are exempt and use in-memory recovery.
    private static func claimSingleInstance() {
        guard !ProductProcessEnvironment.isHostingTests else { return }
        switch ProductInstanceLock.acquire() {
        case .acquired(let lock):
            instanceLock = lock
        case .heldByAnotherInstance:
            let ownPID = ProcessInfo.processInfo.processIdentifier
            if let bundleID = Bundle.main.bundleIdentifier {
                NSRunningApplication
                    .runningApplications(withBundleIdentifier: bundleID)
                    .first { $0.processIdentifier != ownPID }?
                    .activate()
            }
            exit(EXIT_SUCCESS)
        case .unavailable:
            // Without the lock, fall back to the recovery record alone
            // rather than refusing to launch.
            break
        }
    }

    private var trayInserted: Binding<Bool> {
        Binding(
            get: { preferences.isTrayInserted },
            set: { preferences.setTrayInserted($0) }
        )
    }

    var body: some Scene {
        Window("Notch Sixty", id: "main") {
            ProductionRootView(
                product: product, navigation: navigation, trayInserted: preferences.isTrayInserted)
                .environmentObject(featureFlags)
                .productionToggleStyle()
                .task {
                    product.prepareForUse()
                    preferences.apply(to: product.audioEngine)
                    if featureFlags.isEnabled(.settingsPage) {
                        product.settingsData.backUpAutomaticallyIfDue(preferences: preferences)
                    }
                    await product.resumeProcessingIfNeeded()
                    // E38 I6: processing stayed off, so start the silent session (no-op with the flag off). Never in an
                    // XCTest host: tests drive their own engines, and a real session there would touch Core Audio.
                    if !ProductProcessEnvironment.isHostingTests {
                        product.processingOffSilence?.startSilentIfOff()
                    }
                }
        }
        .defaultSize(width: 1180, height: 780)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            ProductionDeveloperCommands(navigation: navigation)
            ProductionMenuCommands(navigation: navigation, product: product)
        }

        MenuBarExtra(isInserted: trayInserted) {
            ProductionMenuBarView(product: product)
                .environmentObject(featureFlags)
                .productionToggleStyle()
                .task {
                    product.prepareForUse()
                    preferences.apply(to: product.audioEngine)
                }
        } label: {
            MenuBarVolumeLabel(
                engine: product.audioEngine, preferences: preferences, processingOff: product.processingOffSilence)
        }
        .menuBarExtraStyle(.window)

        Settings {
            ProductionSettingsView(
                preferences: preferences,
                product: product,
                featureFlags: featureFlags
            )
            .productionCompactToggleStyle()
        }

        Window("Notch Sixty Help", id: ProductionReferenceNavigator.windowID) {
            ProductionHelpView(navigator: product.reference)
                .productionToggleStyle()
        }
        .defaultSize(width: 960, height: 720)
        .commands {
            CommandGroup(replacing: .help) {
                ProductionHelpMenuCommand()
            }
        }

        #if DEBUG
        Window("Engineering Validation", id: "engineering-validation") {
            EngineeringValidationView(engine: product.audioEngine)
                .productionToggleStyle()
                .task { product.prepareForUse() }
        }
        .defaultSize(width: 1000, height: 760)

        Window("Design Gallery", id: "design-gallery") {
            DesignGalleryView()
        }
        .defaultSize(width: 1000, height: 780)
        #endif
    }
}
