import AppKit
import Foundation
import Darwin

@MainActor
final class BackgroundHelperService: NSObject, BackgroundHelperProtocol {
    let store: CodexUsageViewerStore

    init(store: CodexUsageViewerStore) { self.store = store }

    nonisolated func execute(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        Task { @MainActor in
            guard request.count <= 65_536, let command = try? JSONDecoder().decode(BackgroundCommand.self, from: request) else {
                var state = store.backgroundState
                state.errorMessage = "The app sent an unreadable background request. Reopen the app."
                reply((try? JSONEncoder().encode(state)) ?? Data())
                return
            }
            switch command {
            case .state: break
            case .refresh: store.requestRefresh()
            case .connect(let accountID): await store.connect(accountID)
            case .cancelLogin: await store.cancelLogin()
            case .submitLoginCode(let accountID, let loginID, let code):
                await store.submitLoginCode(code, accountID: accountID, loginID: loginID)
            case .disconnect(let accountID): await store.disconnect(accountID)
            case .addAccount(let provider): await store.addAccount(provider: provider)
            case .removeAccount(let accountID): await store.removeAccount(accountID)
            case .setProvider(let accountID, let provider): await store.setProvider(provider, for: accountID)
            case .setExecutable(let provider, let path):
                guard path.utf8.count <= 4_096 else { reply(Data()); return }
                store.setExecutablePath(path, for: provider)
                store.requestRefresh(afterCurrent: true)
            }
            reply((try? JSONEncoder().encode(store.backgroundState)) ?? Data())
        }
    }
}

private final class HelperListener: NSObject, NSXPCListenerDelegate {
    private let service: BackgroundHelperService
    init(service: BackgroundHelperService) { self.service = service }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == getuid() else { return false }
        connection.setCodeSigningRequirement(BackgroundServiceConstants.appSigningRequirement)
        connection.exportedInterface = NSXPCInterface(with: BackgroundHelperProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}

@main
enum CodexUsageViewerHelperMain {
    @MainActor static func main() {
        CodexConnection.runWorkerIfRequested()
        // launchd may supply a relative argv[0] from /; ask the kernel for the executable path.
        var executablePath = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(getpid(), &executablePath, UInt32(executablePath.count)) > 0 else { exit(EXIT_FAILURE) }
        let helperURL = URL(fileURLWithPath: String(cString: executablePath))
        CodexConnection.workerLauncherURL = helperURL
        let widgetReloader = WidgetReloadProcess(executable: helperURL.deletingLastPathComponent().appendingPathComponent("AI Usage Viewer"))
        var dependencies = CodexUsageViewerStoreDependencies.live
        dependencies.reloadWidgets = { widgetReloader.reload() }
        let preferences = UserDefaults(suiteName: BackgroundServiceConstants.appIdentifier)!
        let store = CodexUsageViewerStore(dependencies: dependencies, preferences: preferences, startsPolling: true, managesChromeProfiles: false)
        let service = BackgroundHelperService(store: store)
        let delegate = HelperListener(service: service)
        let listener = NSXPCListener(machServiceName: BackgroundServiceConstants.machServiceName)
        listener.delegate = delegate
        listener.resume()

        let workspace = NSWorkspace.shared.notificationCenter
        let wake = workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                ClaudeConnection.pausesRenewal = false
                store.requestRefresh()
            }
        }
        // Timers also run in dark wakes, which post no wake notification and can end within seconds.
        let sleep = workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ClaudeConnection.pausesRenewal = true }
        }
        let screens = workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ClaudeConnection.pausesRenewal = false }
        }
        // launchd sends SIGTERM on unregister/update; stop all app-owned workers first.
        var stopping = false
        let signals = [SIGTERM, SIGINT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    guard !stopping else { return }
                    stopping = true
                    store.shutdown()
                    widgetReloader.shutdown()
                    listener.invalidate()
                    Task {
                        // launchd allows 20 seconds before it kills the helper and its children.
                        await ClaudeConnection.finishCommands(within: .seconds(15))
                        exit(EXIT_SUCCESS)
                    }
                }
            }
            source.resume()
            return source
        }
        withExtendedLifetime((delegate, service, wake, sleep, screens, signals, widgetReloader)) { RunLoop.main.run() }
    }
}

/// WidgetKit requires reloads from the app executable; invoke its UI-free entry point.
@MainActor
private final class WidgetReloadProcess {
    private let executable: URL
    private var process: Process?
    private var pending = false
    private var timeout: Task<Void, Never>?

    init(executable: URL) { self.executable = executable }

    func reload() {
        if process != nil { pending = true; return }
        let child = Process()
        child.qualityOfService = .utility
        child.executableURL = executable
        child.arguments = ["--reload-widgets"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.timeout?.cancel()
                self.process = nil
                if self.pending { self.pending = false; self.reload() }
            }
        }
        process = child
        do {
            try child.run()
            timeout = Task {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                if child.isRunning { child.terminate() }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
        }
        catch { process = nil }
    }

    func shutdown() {
        pending = false
        timeout?.cancel()
        if process?.isRunning == true { process?.terminate() }
    }
}
