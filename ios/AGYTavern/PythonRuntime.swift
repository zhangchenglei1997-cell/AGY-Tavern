import Combine
import Foundation
import UIKit

/// Owns the lifecycle of the embedded AGY-Tavern Python runtime and its local
/// HTTP server. State transitions are published to the UI layer; all Python
/// host calls run on a background queue and state updates are applied on the
/// main thread.
final class RuntimeManager: ObservableObject {

    /// Runtime lifecycle state. `ready` carries the bound loopback port.
    enum State: Equatable {
        case idle
        case starting
        case ready(Int)
        case failed(String)
    }

    /// Shared singleton used by the app.
    static let shared = RuntimeManager()

    /// Current runtime state, published to observers.
    @Published private(set) var state: State = .idle

    /// Background queue serializing Python host calls.
    private let queue = DispatchQueue(label: "com.agytavern.runtime", qos: .userInitiated)

    /// Guards against overlapping start attempts on the background queue.
    private var launching = false

    private init() {}

    /// The bound port when the server is ready, otherwise nil.
    var readyPort: Int? {
        guard case let .ready(port) = state else { return nil }
        return port
    }

    /// Start the runtime unless it is already starting or running. A previous
    /// failure may be retried through this entry point.
    func startIfNeeded() {
        switch state {
        case .starting, .ready:
            return
        case .idle, .failed:
            start()
        }
    }

    /// Start the runtime now. Safe to call repeatedly; duplicate concurrent
    /// calls are ignored by the internal launch guard.
    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.launching { return }
            self.launching = true

            DispatchQueue.main.async { self.state = .starting }

            guard let resourcePath = Bundle.main.resourcePath else {
                self.markFailed("Bundle resource path is unavailable")
                return
            }

            let fileManager = FileManager.default
            guard let documents = fileManager.urls(
                for: .documentDirectory,
                in: .userDomainMask
            ).first else {
                self.markFailed("Documents directory is unavailable")
                return
            }
            let dataRoot = documents.appendingPathComponent(
                "agy_tavern_home",
                isDirectory: true
            )

            do {
                try fileManager.createDirectory(
                    at: dataRoot,
                    withIntermediateDirectories: true
                )
            } catch {
                self.markFailed("Cannot create data root: \(error.localizedDescription)")
                return
            }

            var errorMessage: NSString?
            let port = PythonHost.startServer(
                withResourcePath: resourcePath,
                dataRoot: dataRoot.path,
                preferredPort: 8765,
                errorMessage: &errorMessage
            )

            if port >= 0 {
                self.launching = false
                DispatchQueue.main.async { self.state = .ready(Int(port)) }
            } else {
                let message = errorMessage.map { String($0) } ?? "Python host failed to start"
                self.markFailed(message)
            }
        }
    }

    private func markFailed(_ message: String) {
        // Called on `queue`; reset the guard here so a retry enqueued from the
        // main thread always observes the updated value.
        launching = false
        DispatchQueue.main.async {
            self.state = .failed(message)
        }
    }
}
