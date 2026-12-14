import BackgroundTasks
import SwiftUI

@main
struct JottoApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(InterfaceLanguage.key) private var interfaceLanguage = InterfaceLanguage.initial

    init() {
        // Before anything writes to Documents: tells a first launch apart.
        Onboarding.settle()
        // Start receiving from the watch and resume pending uploads at launch.
        MainActor.assumeIsolated { PhoneLog.shared.note("launch") }
        _ = Inbox.shared
        _ = Library.shared
        MainActor.assumeIsolated {
            Notifier.shared.start()
            // Reconnects to a model download that went on while closed.
            _ = SpeechPack.shared
            // Which App Store this is: in China mainland, your own API key
            // offers only services that operate there.
            _ = StoreRegion.shared
        }
        #if DEBUG
        MainActor.assumeIsolated { Pipeline.shared.simulateRecordingIfRequested() }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(\.locale, interfaceLanguage.locale)
        }
        .onChange(of: scenePhase) { _, phase in
            PhoneLog.shared.note("scene", "\(phase)")
            // Coming to the foreground is a good moment to skip any backoff.
            if phase == .background {
                Pipeline.shared.scheduleCatchUp()
                Pipeline.shared.letGoOfModelIfIdle()
            }
            if phase == .active {
                Inbox.shared.recoverWatchFiles()
                Pipeline.shared.cameToFront()
                NASBackup.shared.resume()
                // Parts still to hear carry on if jotto is put away.
                Pipeline.shared.finishInBackgroundIfNeeded()
                LiveActivities.shared.sync()
                Task { await Library.shared.refresh() }
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Before launch ends, as iOS requires: the turn it gives jotto in
        // the background to finish what a wake from the watch didn't.
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Pipeline.catchUpID, using: .main) { task in
            guard let task = task as? BGProcessingTask else { return task.setTaskCompleted(success: false) }
            MainActor.assumeIsolated { Pipeline.shared.catchUp(task) }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: NASBackup.backgroundID, using: .main) { task in
            guard let task = task as? BGProcessingTask else { return task.setTaskCompleted(success: false) }
            MainActor.assumeIsolated { NASBackup.shared.backgroundProcessing(task) }
        }
        Inbox.shared.recoverWatchFiles()
        NASBackup.shared.resume()
        Pipeline.shared.run()
        return true
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        LocalStore.shared.loadUncachedRecordings()
        Inbox.shared.recoverWatchFiles()
        Pipeline.shared.run()
        NASBackup.shared.resume()
    }

    /// The speech model's download finished while jotto wasn't running.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated { SpeechPack.shared.backgroundCompletion = completionHandler }
    }
}
