import Foundation
import os

/// Resilient WebSocket connection to `/ws`:
/// - Uses `URLSessionWebSocketDelegate` to wait for handshake `didOpenWithProtocol` before starting heartbeats/pong watchdogs.
/// - Detects HTTP 401/403 handshake rejections and stops infinite reconnect loops, surfacing `onAuthFailure`.
/// - Tracks and cancels `receiveLoopTask` cleanly across reconnects and `disconnect()`.
/// - Supports off-main-thread FIFO frame processing via `onFrame` before dispatching state updates to `@MainActor`.
@MainActor
final class RelaySocket {
    enum State: Equatable, Sendable {
        case idle
        case connecting
        case connected
        case disconnected
        case authFailed
    }

    /// Thread-safe delegate proxy avoiding `URLSession` retain cycles and Swift 6 data races.
    private final class DelegateProxy: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
        struct Callbacks: Sendable {
            var onOpen: (@Sendable (URLSessionWebSocketTask) -> Void)?
            var onClose: (@Sendable (URLSessionWebSocketTask, URLSessionWebSocketTask.CloseCode) -> Void)?
            var onComplete: (@Sendable (URLSessionTask, Error?) -> Void)?
        }

        private let callbacks = OSAllocatedUnfairLock(initialState: Callbacks())

        func setCallbacks(
            onOpen: (@Sendable (URLSessionWebSocketTask) -> Void)?,
            onClose: (@Sendable (URLSessionWebSocketTask, URLSessionWebSocketTask.CloseCode) -> Void)?,
            onComplete: (@Sendable (URLSessionTask, Error?) -> Void)?
        ) {
            callbacks.withLock {
                $0.onOpen = onOpen
                $0.onClose = onClose
                $0.onComplete = onComplete
            }
        }

        func clearCallbacks() {
            callbacks.withLock {
                $0.onOpen = nil
                $0.onClose = nil
                $0.onComplete = nil
            }
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didOpenWithProtocol protocol: String?
        ) {
            let handler = callbacks.withLock { $0.onOpen }
            handler?(webSocketTask)
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
            reason: Data?
        ) {
            let handler = callbacks.withLock { $0.onClose }
            handler?(webSocketTask, closeCode)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            let handler = callbacks.withLock { $0.onComplete }
            handler?(task, error)
        }
    }

    /// Delivered on `@MainActor` when `onFrame` is not set.
    var onEvent: ((Data) -> Void)?
    /// Awaited sequentially off-MainActor per received frame so JSON decoding stays off the UI thread while preserving strict FIFO order.
    var onFrame: (@Sendable (Data) async -> Void)?
    var onStateChange: ((State) -> Void)?
    /// Fired after a successful reconnect so the store can resync anything missed.
    var onReconnected: (() -> Void)?
    /// Fired when handshake fails with HTTP 401 / 403; reconnect loop is halted automatically.
    var onAuthFailure: ((Int) -> Void)?

    private(set) var state: State = .idle {
        didSet {
            if oldValue != state { onStateChange?(state) }
        }
    }

    private let heartbeatInterval: Duration
    private let pongTimeout: Duration
    private let delegateProxy: DelegateProxy
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var request: URLRequest?
    private var generation = 0
    private var attempts = 0
    private var everConnected = false
    private var shouldRun = false
    private var lastReceiveAt: ContinuousClock.Instant = .now
    private var receiveLoopTask: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var pongTimeoutTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    init(heartbeatInterval: Duration = .seconds(20), pongTimeout: Duration = .seconds(10)) {
        self.heartbeatInterval = heartbeatInterval
        self.pongTimeout = pongTimeout
        let proxy = DelegateProxy()
        self.delegateProxy = proxy
        self.session = URLSession(configuration: .default, delegate: proxy, delegateQueue: nil)

        proxy.setCallbacks(
            onOpen: { [weak self] openedTask in
                Task { @MainActor [weak self] in
                    self?.handleHandshakeOpen(for: openedTask)
                }
            },
            onClose: { [weak self] closedTask, closeCode in
                Task { @MainActor [weak self] in
                    self?.handleClose(for: closedTask, closeCode: closeCode)
                }
            },
            onComplete: { [weak self] completedTask, error in
                let statusCode = (completedTask.response as? HTTPURLResponse)?.statusCode
                Task { @MainActor [weak self] in
                    self?.handleTaskCompletion(completedTask, statusCode: statusCode, error: error)
                }
            }
        )
    }

    deinit {
        delegateProxy.clearCallbacks()
        session.invalidateAndCancel()
    }

    func connect(_ request: URLRequest) {
        self.request = request
        shouldRun = true
        attempts = 0
        everConnected = false
        open()
    }

    func disconnect() {
        shouldRun = false
        generation += 1
        cancelAllTasks()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        state = .idle
    }

    /// Re-open immediately (e.g. on returning to foreground) if not healthy and not auth-rejected.
    func ensureConnected() {
        guard shouldRun, state != .authFailed else { return }
        if state == .connected {
            sendPing()
        } else if state != .connecting {
            attempts = 0
            open()
        }
    }

    /// Pure classification helper for handshake HTTP auth rejections.
    nonisolated static func isAuthFailureStatus(_ statusCode: Int?) -> Bool {
        statusCode == 401 || statusCode == 403
    }

    /// Pure exponential backoff helper capped at 30 seconds.
    nonisolated static func reconnectBaseDelay(attempt: Int) -> Double {
        min(30.0, pow(2.0, Double(min(max(attempt, 1), 6))) * 0.5)
    }

    /// Pure classification helper for WebSocket close codes that indicate permanent auth failure.
    nonisolated static func isAuthFailureCloseCode(_ rawCloseCode: Int) -> Bool {
        rawCloseCode == 4001 || rawCloseCode == 4003
    }

    /// Testable entry point for applying a WebSocket close code (e.g. 1008, 4008, 4001, 4003).
    func handleCloseCode(_ rawCloseCode: Int, statusCode: Int? = nil) {
        if Self.isAuthFailureStatus(statusCode), let code = statusCode {
            handleAuthFailure(statusCode: code)
            return
        }
        if Self.isAuthFailureCloseCode(rawCloseCode) {
            handleAuthFailure(statusCode: rawCloseCode == 4003 ? 403 : 401)
            return
        }
        handleFailure()
    }

    /// Testable entry point for applying an HTTP handshake completion status.
    func handleHandshakeCompletionStatus(_ statusCode: Int?, hasError: Bool) {
        if Self.isAuthFailureStatus(statusCode), let code = statusCode {
            handleAuthFailure(statusCode: code)
        } else if hasError {
            handleFailure()
        }
    }

    // MARK: - Connection lifecycle

    private func open() {
        guard shouldRun, let request else { return }
        cancelAllTasks()
        task?.cancel(with: .goingAway, reason: nil)

        generation += 1
        let gen = generation
        let newTask = session.webSocketTask(with: request)
        newTask.maximumMessageSize = 16 * 1024 * 1024
        task = newTask
        lastReceiveAt = .now
        state = .connecting
        newTask.resume()

        startReceiveLoop(newTask, generation: gen)
    }

    private func handleHandshakeOpen(for openedTask: URLSessionWebSocketTask) {
        guard let currentTask = task, currentTask === openedTask, shouldRun else { return }
        let gen = generation
        lastReceiveAt = .now
        markConnected()
        // Only start heartbeat & first ping after the WebSocket handshake actually completes.
        startHeartbeat(generation: gen)
        sendPing()
    }

    private func handleClose(for closedTask: URLSessionWebSocketTask, closeCode: URLSessionWebSocketTask.CloseCode) {
        guard let currentTask = task, currentTask === closedTask else { return }
        let statusCode = (closedTask.response as? HTTPURLResponse)?.statusCode
        if Self.isAuthFailureStatus(statusCode), let code = statusCode {
            handleAuthFailure(statusCode: code)
            return
        }
        // Only explicit custom auth close codes (4001/4003) halt reconnects permanently.
        // Standard 1008 (.policyViolation) and custom 4008 (server backpressure) reconnect with backoff.
        let rawCloseCode = closeCode.rawValue
        if Self.isAuthFailureCloseCode(rawCloseCode) {
            handleAuthFailure(statusCode: rawCloseCode == 4003 ? 403 : 401)
            return
        }
        handleFailure()
    }

    private func handleTaskCompletion(_ completedTask: URLSessionTask, statusCode: Int?, error: Error?) {
        guard let currentTask = task, currentTask === completedTask else { return }
        handleHandshakeCompletionStatus(statusCode, hasError: error != nil)
    }

    private func startReceiveLoop(_ socket: URLSessionWebSocketTask, generation gen: Int) {
        let frameHandler = self.onFrame
        receiveLoopTask?.cancel()
        receiveLoopTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await socket.receive()
                    if Task.isCancelled { return }
                    let frameData: Data?
                    switch message {
                    case .string(let text):
                        frameData = Data(text.utf8)
                    case .data(let data):
                        frameData = data
                    @unknown default:
                        frameData = nil
                    }

                    let stillActive = await MainActor.run { [weak self] () -> Bool in
                        guard let self, self.generation == gen else { return false }
                        self.lastReceiveAt = .now
                        self.pongTimeoutTask?.cancel()
                        self.pongTimeoutTask = nil
                        if self.state != .connected {
                            self.markConnected()
                            if self.heartbeat == nil {
                                self.startHeartbeat(generation: gen)
                            }
                        }
                        if frameHandler == nil, let frameData {
                            self.onEvent?(frameData)
                        }
                        return true
                    }
                    if !stillActive { return }

                    // Off-MainActor sequential decode + actor dispatch preserves FIFO ordering.
                    if let frameData, let frameHandler {
                        await frameHandler(frameData)
                    }
                } catch {
                    if Task.isCancelled { return }
                    let statusCode = (socket.response as? HTTPURLResponse)?.statusCode
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == gen else { return }
                        if Self.isAuthFailureStatus(statusCode), let code = statusCode {
                            self.handleAuthFailure(statusCode: code)
                        } else {
                            self.handleFailure()
                        }
                    }
                    return
                }
            }
        }
    }

    private func markConnected() {
        guard state != .connected else { return }
        let wasReconnect = everConnected
        everConnected = true
        attempts = 0
        state = .connected
        if wasReconnect { onReconnected?() }
    }

    private func startHeartbeat(generation gen: Int) {
        heartbeat?.cancel()
        let interval = heartbeatInterval
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, self.generation == gen, !Task.isCancelled else { return }
                self.sendPing()
            }
        }
    }

    private func sendPing() {
        guard let socket = task, state == .connected else { return }
        let gen = generation
        let sentAt = ContinuousClock.Instant.now
        schedulePongWatchdog(sentAt: sentAt, generation: gen)

        Task { [weak self] in
            do {
                try await socket.send(.string("{\"type\":\"ping\"}"))
            } catch {
                guard let self, self.generation == gen else { return }
                self.handleFailure()
            }
        }
    }

    private func schedulePongWatchdog(sentAt: ContinuousClock.Instant, generation gen: Int) {
        pongTimeoutTask?.cancel()
        let timeout = pongTimeout
        pongTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !Task.isCancelled, self.generation == gen else { return }
            if self.lastReceiveAt < sentAt {
                self.handleFailure()
            }
        }
    }

    private func handleAuthFailure(statusCode: Int) {
        shouldRun = false
        generation += 1
        cancelAllTasks()
        task?.cancel(with: .policyViolation, reason: nil)
        task = nil
        state = .authFailed
        onAuthFailure?(statusCode)
    }

    private func handleFailure() {
        cancelAllTasks()
        task?.cancel(with: .abnormalClosure, reason: nil)
        task = nil
        generation += 1
        guard shouldRun else {
            state = .idle
            return
        }
        state = .disconnected
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        attempts += 1
        let base = Self.reconnectBaseDelay(attempt: attempts)
        let delay = base + Double.random(in: 0...0.6)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.shouldRun else { return }
            self.open()
        }
    }

    private func cancelAllTasks() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        heartbeat?.cancel()
        heartbeat = nil
        pongTimeoutTask?.cancel()
        pongTimeoutTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
    }
}
