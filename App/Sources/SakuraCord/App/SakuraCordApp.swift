import AppKit
import SakuraCordModels
import SwiftUI
import UserNotifications

/// Starts the application from the executable while keeping its implementation shared with tests.
@MainActor
public func runSakuraCord() {
    AppAccentColorController.configureSystemAccentOverride()
    SakuraCordApp.main()
}

struct SakuraCordApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: AppModel
    private let launchBenchmarks: LaunchBenchmarks

    init() {
        AppPerformanceSignposts.beginStartup()
        ComposerPromisedFileStorage.removeAbandonedFilesAtStartup()
        SharedMediaDataLoader.removeAbandonedDownloadsAtStartup()
        MediaViewerPreviewFile.removeAbandonedFilesAtStartup()
        DiagnosticsPreferences.restore()
        let configuration = AppLaunchConfiguration.current
#if DEBUG
        ForumLayoutStabilityProbe.shared.isEnabled = configuration.runsForumPerformanceAutoScroll
#endif
#if SAKURACORD_MOTION_BENCHMARK && DEBUG
        WorkspaceMotionProbes.isEnabled = configuration.sideChatMotionOptions != nil
#endif
        launchBenchmarks = LaunchBenchmarks(launch: configuration)
        let notificationPreferences = NotificationPreferences()
        let appModel = AppModel(
            hasSavedAccountsAtLaunch: UserDefaultsSavedAccountStore.shared.hasSavedAccounts,
            notificationService: MacNativeNotificationService(),
            soundPlayer: MacAppSoundPlayer(notificationPreferences: notificationPreferences),
            notificationPreferences: notificationPreferences
        )
        appModel.inspectorVisibility = GeneralWindowRestorationStore.shared.loadInspectorVisibility()
        AppAppearanceController.shared.apply(
            appModel.appearanceSettings.colorScheme
        )
        InterfaceScale.shared.update(appModel.appearanceSettings.interfaceSize)
        // After the interface size, which sets the icons' pixel size.
        FileTypeIconCache.prewarm()
        SakuraCordRuntimeModelHolder.shared.model = appModel
        _model = State(initialValue: appModel)
    }

    var body: some Scene {
        // SakuraCord owns one account workspace. A WindowGroup would restore
        // every previously opened main window on the next launch.
        Window("SakuraCord", id: "main") {
            RootView(model: model)
                .modifier(TranslationTaskHost(coordinator: model.translation.coordinator))
                .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                    model.resetAllTranslations()
                }
                .focusedSceneValue(\.shortcutCommandContext, .workspace(model))
                .windowModalInputScope()
                .frame(
                    minWidth: ChatChromeMetrics.windowMinimumSize.width,
                    minHeight: ChatChromeMetrics.windowMinimumSize.height
                )
                .onAppear {
                    appDelegate.model = model
                    AppPerformanceSignposts.reportRootViewAppeared()
                }
                .task {
                    await appDelegate.startSession(for: model)
                    await model.applyConfiguredLocalStorageLimit()
                    await launchBenchmarks.run(model: model)
                }
        }
        .defaultLaunchBehavior(.presented)
        .defaultSize(width: 1280, height: 780)
        .windowBackgroundDragBehavior(.disabled)
        .commands {
            SakuraCordCommands(
                updateController: appDelegate.updateController,
                model: model
            )
        }

        Settings {
            SettingsView(
                model: model,
                updateController: appDelegate.updateController
            )
            .windowModalInputScope()
        }
        .defaultSize(width: 1060, height: 760)
        .windowResizability(.contentSize)
        .windowManagerRole(.associated)
        .restorationBehavior(.disabled)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// `NSApp.delegate` is SwiftUI's adaptor, not this object.
    private(set) static weak var current: AppDelegate?
    let updateController: AppUpdateController
    weak var model: AppModel?
    private let notificationCenterDelegate = SakuraCordNotificationCenterDelegate()
    private var terminationPromptIsPresented = false
    private var sessionStartTask: Task<Void, Never>?
    private var globalHotkeyManager: GlobalHotkeyManager?
    private var globalHotkeysSettingObserver: NSObjectProtocol?

    override init() {
        SakuraCordOnboardingStore.registerInstallation()
        updateController = AppUpdateController()
        super.init()
        Self.current = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = notificationCenterDelegate
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        updateController.start()
        if let model = SakuraCordRuntimeModelHolder.shared.model {
            self.model = model
            AppAccentColorController.shared.start()
            model.reportApplicationActive(NSApp.isActive)
            globalHotkeyManager = GlobalHotkeyManager.shared
            globalHotkeyManager?.configure(with: model)
            let globalHotkeysEnabled = SettingsPreferenceStore.shared.bool(.globalHotkeysEnabled)
            globalHotkeyManager?.setEnabled(globalHotkeysEnabled)

            globalHotkeysSettingObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let manager = self.globalHotkeyManager else { return }
                    let enabled = SettingsPreferenceStore.shared.bool(.globalHotkeysEnabled)
                    manager.setEnabled(enabled)
                }
            }

            Task {
                await startSession(for: model)
                await DiagnosticsSupportSummary.refreshLogSnapshot(
                    model: model, updateController: updateController
                )
            }
        }
    }

    func startSession(for model: AppModel) async {
        self.model = model
        if sessionStartTask == nil {
            sessionStartTask = Task { await model.start() }
        }
        await sessionStartTask?.value
        model.reportApplicationActive(NSApp.isActive)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model?.reportApplicationActive(true)
    }

    func applicationDidResignActive(_ notification: Notification) {
        model?.reportApplicationActive(false)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep the account session and calls alive when the workspace closes.
        // Explicit Quit still follows applicationShouldTerminate(_:).
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let confirmsActiveWork = SettingsPreferenceStore.shared.bool(.confirmQuitActiveWork)
        let activities = model?.generalQuitActivities ?? []
        guard GeneralQuitConfirmationPolicy.shouldConfirm(
            isEnabled: confirmsActiveWork,
            activities: activities
        ) else { return .terminateNow }
        guard !terminationPromptIsPresented else { return .terminateLater }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Quit SakuraCord?"
        alert.informativeText = quitConfirmationMessage(for: activities)
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")

        if let window = sender.keyWindow ?? sender.mainWindow {
            terminationPromptIsPresented = true
            alert.beginSheetModal(for: window) { [weak self] response in
                self?.terminationPromptIsPresented = false
                sender.reply(toApplicationShouldTerminate: response == .alertFirstButtonReturn)
            }
            return .terminateLater
        }
        return alert.runModal() == .alertFirstButtonReturn
            ? .terminateNow
            : .terminateCancel
    }

    private func quitConfirmationMessage(
        for activities: [GeneralQuitActivity]
    ) -> String {
        let descriptions = activities.map(\.title)
        let joined = ListFormatter.localizedString(byJoining: descriptions)
        return "SakuraCord is handling \(joined). Quitting will stop this activity immediately."
    }

    isolated deinit {
        if let observer = globalHotkeysSettingObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

@MainActor
private final class SakuraCordRuntimeModelHolder {
    static let shared = SakuraCordRuntimeModelHolder()
    weak var model: AppModel?
}

final class SakuraCordNotificationCenterDelegate: NSObject {}

extension SakuraCordNotificationCenterDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (Int) -> Void
    ) {
        // C++ interoperability currently imports this NS_OPTIONS callback as Int.
        // A background notification may finish preparing after the app becomes active.
        let options: UNNotificationPresentationOptions = [.sound]
        completionHandler(Int(options.rawValue))
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let link = NotificationDeepLink(
            userInfo: response.notification.request.content.userInfo
        ) else { return }
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            NotificationCenter.default.post(
                name: .sakuracordNotificationDeepLink,
                object: link
            )
        }
    }
}
