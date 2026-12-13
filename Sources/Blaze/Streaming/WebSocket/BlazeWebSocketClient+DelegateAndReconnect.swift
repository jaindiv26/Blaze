import Foundation

extension BlazeWebSocketClient {
    internal func handleDelegateOpen(taskID: Int, negotiatedProtocol: String?) async {
        do {
            try await acquireSendTurn()
        } catch {
            return
        }
        defer { releaseSendTurn() }
        guard webSocketTask?.taskIdentifier == taskID, !isManuallyDisconnected else { return }
        openTaskIdentifier = taskID
        hasOpenedCurrentTask = true
        updateState(.connected(negotiatedProtocol: negotiatedProtocol))
        await flushOutboundBufferLocked(forTaskIdentifier: taskID)
    }

    internal func handleDelegateClose(taskID: Int, closeCode: URLSessionWebSocketTask.CloseCode) {
        if webSocketTask?.taskIdentifier == taskID {
            if openTaskIdentifier == taskID {
                openTaskIdentifier = nil
            }
            lastCloseCode = closeCode
        }
    }

    internal func handleDelegateComplete(taskID: Int, error: (any Error)?) {
        guard webSocketTask?.taskIdentifier == taskID else { return }
        if openTaskIdentifier == taskID {
            openTaskIdentifier = nil
        }
        if let error, !isManuallyDisconnected, !configuration.autoReconnect {
            handleTerminalFailure(BlazeError.classify(error))
        }
    }

    private func consumeOpenedFlag() -> Bool {
        let wasOpened = hasOpenedCurrentTask
        hasOpenedCurrentTask = false
        return wasOpened
    }

    internal func handleNetworkTransition(isSatisfied: Bool) {
        let previous = lastObservedSatisfied
        lastObservedSatisfied = isSatisfied
        guard previous == false, isSatisfied else { return }
        guard configuration.autoReconnect, !isManuallyDisconnected else { return }
        if case .reconnecting = currentState {
            reconnectSleepTask?.cancel()
        } else if case .failed = currentState {
            Task { [weak self] in
                await self?.connect()
            }
        }
    }

    internal func flushOutboundBuffer(forTaskIdentifier taskID: Int) async {
        do {
            try await acquireSendTurn()
        } catch {
            return
        }
        defer { releaseSendTurn() }
        await flushOutboundBufferLocked(forTaskIdentifier: taskID)
    }

    internal func flushOutboundBufferLocked(forTaskIdentifier taskID: Int) async {
        guard !outboundBuffer.isEmpty,
              let task = webSocketTask,
              task.taskIdentifier == taskID else {
            return
        }
        let pending = outboundBuffer
        outboundBuffer.removeAll()
        for (index, message) in pending.enumerated() {
            if isManuallyDisconnected || webSocketTask !== task {
                if !isManuallyDisconnected {
                    outboundBuffer.insert(contentsOf: pending[index...], at: 0)
                }
                break
            }
            do {
                switch message {
                case .text(let text):
                    try await task.send(.string(text))
                case .data(let data):
                    try await task.send(.data(data))
                }
            } catch {
                if !isManuallyDisconnected {
                    outboundBuffer.insert(contentsOf: pending[index...], at: 0)
                }
                break
            }
        }
    }

    private func buildAdaptedRequest(attempt: Int) async throws -> URLRequest {
        if attempt == 0, let authHandler = configuration.authRefreshHandler {
            _ = try await authCoordinator.refreshProactivelyIfNeeded(using: authHandler)
        }
        var request = URLRequest(url: configuration.url)
        var headers = configuration.headers
        if let userAgentProvider, headers["User-Agent"] == nil {
            headers.set("User-Agent", value: userAgentProvider.userAgentString())
        }
        if !configuration.subprotocols.isEmpty, headers["Sec-WebSocket-Protocol"] == nil {
            headers.set("Sec-WebSocket-Protocol", value: configuration.subprotocols.joined(separator: ", "))
        }
        headers.apply(to: &request)

        let context = BlazeAdapterContext(requestID: UUID(), method: .get, attempt: attempt)
        for adapter in configuration.requestAdapters {
            request = try await adapter.adapt(request, context: context)
        }
        return request
    }

    internal func startSocketTask(attempt: Int) async {
        updateState(.connecting)
        do {
            let request = try await buildAdaptedRequest(attempt: attempt)
            try Task.checkCancellation()
            if isManuallyDisconnected { return }
            let task = session.webSocketTask(with: request)
            task.maximumMessageSize = configuration.maximumMessageSize
            task.priority = configuration.executionPriority.urlSessionTaskPriority
            hasOpenedCurrentTask = false
            webSocketTask = task
            task.resume()

            startPingLoop(for: task)
            startReceiveLoop(for: task)
        } catch {
            let classified = BlazeError.classify(error)
            handleTerminalFailure(classified)
        }
    }

    private func startPingLoop(for task: URLSessionWebSocketTask) {
        pingLoopTask?.cancel()
        guard let pingInterval = configuration.pingInterval, pingInterval > 0 else {
            pingLoopTask = nil
            return
        }
        let priority = configuration.executionPriority.taskPriority
        pingLoopTask = Task(priority: priority) { [weak task] in
            while !Task.isCancelled, let activeTask = task, activeTask.state == .running {
                try? await Task.sleep(for: .seconds(pingInterval))
                if Task.isCancelled || activeTask.state != .running { break }

                let failed = await Self.sendPingSafely(activeTask, timeout: max(pingInterval * 2.0, 1.0))
                if failed {
                    activeTask.cancel(with: .goingAway, reason: nil)
                    break
                }
            }
        }
    }

    internal static func sendPingSafely(
        _ task: URLSessionWebSocketTask,
        timeout: TimeInterval
    ) async -> Bool {
        let box = BlazePingContinuationBox()
        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(timeout))
            box.resume(didFail: true)
        }
        defer { timeoutTask.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !box.attach(continuation) {
                    continuation.resume(returning: true)
                    return
                }
                task.sendPing { error in
                    box.resume(didFail: error != nil)
                }
            }
        } onCancel: {
            box.resume(didFail: true)
        }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveLoopTask?.cancel()
        let priority = configuration.executionPriority.taskPriority
        receiveLoopTask = Task(priority: priority) { [weak self] in
            var reconnectAttempt = 0
            var currentTask = task

            while !Task.isCancelled {
                let seenAuthGeneration: UInt64
                if let client = self {
                    if client.configuration.authRefreshHandler != nil {
                        seenAuthGeneration = await client.authCoordinator.currentGeneration
                    } else {
                        seenAuthGeneration = 0
                    }
                    if await client.consumeOpenedFlag() {
                        reconnectAttempt = 0
                    }
                } else {
                    break
                }

                do {
                    // Never hold a strong `client` reference across the suspended `receive()` call
                    // so `BlazeWebSocketClient` can deallocate and trigger `deinit` cleanly.
                    let message = try await currentTask.receive()
                    reconnectAttempt = 0
                    guard let client = self else { break }
                    if case .string(let text) = message {
                        await client.yieldMessage(.text(text))
                    } else if case .data(let data) = message {
                        await client.yieldMessage(.data(data))
                    }
                } catch {
                    guard let client = self else { break }
                    if await client.consumeOpenedFlag() {
                        reconnectAttempt = 0
                    }
                    if await client.isManuallyDisconnected || Task.isCancelled {
                        break
                    }
                    let classified = BlazeError.classify(error)
                    let httpResponse = currentTask.response as? HTTPURLResponse
                    let httpStatus = httpResponse?.statusCode
                    let httpHeaders = httpResponse.map { BlazeHeaderExtractor.extract(from: $0) } ?? BlazeHeaders()

                    var reconnectedTask: URLSessionWebSocketTask?
                    var terminalReconnectError: BlazeError?
                    while let loopClient = self,
                          await loopClient.shouldAttemptReconnect(afterAttempt: reconnectAttempt),
                          !(await loopClient.isManuallyDisconnected),
                          !Task.isCancelled {
                        reconnectAttempt += 1
                        await loopClient.updateState(.reconnecting(attempt: reconnectAttempt))

                        do {
                            if let nextTask = try await loopClient.performReconnectStep(
                                attempt: reconnectAttempt,
                                classifiedError: classified,
                                httpStatus: httpStatus,
                                httpHeaders: httpHeaders,
                                seenAuthGeneration: seenAuthGeneration
                            ) {
                                reconnectedTask = nextTask
                                break
                            }
                        } catch {
                            if error is CancellationError || Task.isCancelled {
                                break
                            }
                            terminalReconnectError = BlazeError.classify(error)
                        }
                    }

                    if let reconnectedTask {
                        currentTask = reconnectedTask
                    } else {
                        if let terminalClient = self,
                           !(await terminalClient.isManuallyDisconnected) && !Task.isCancelled {
                            await terminalClient.handleTerminalFailure(terminalReconnectError ?? classified)
                        }
                        break
                    }
                }
            }
        }
    }

    private func shouldAttemptReconnect(afterAttempt reconnectAttempt: Int) -> Bool {
        configuration.autoReconnect && reconnectAttempt < configuration.maxReconnectAttempts
    }

    internal func handleTerminalFailure(_ error: BlazeError) {
        if case .failed = currentState {
            return
        }
        reconnectSleepTask?.cancel()
        reconnectSleepTask = nil
        pingLoopTask?.cancel()
        pingLoopTask = nil
        receiveLoopTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        openTaskIdentifier = nil
        hasOpenedCurrentTask = false
        updateState(.failed(error))
        failSubscribers(with: error)
    }

    internal func performReconnectStep(
        attempt: Int,
        classifiedError: BlazeError,
        httpStatus: Int?,
        seenAuthGeneration: UInt64
    ) async -> URLSessionWebSocketTask? {
        try? await performReconnectStep(
            attempt: attempt,
            classifiedError: classifiedError,
            httpStatus: httpStatus,
            httpHeaders: BlazeHeaders(),
            seenAuthGeneration: seenAuthGeneration
        )
    }

    internal func performReconnectStep(
        attempt: Int,
        classifiedError: BlazeError,
        httpStatus: Int?,
        httpHeaders: BlazeHeaders,
        seenAuthGeneration: UInt64
    ) async throws -> URLSessionWebSocketTask? {
        if case .networkFailure(let urlError) = classifiedError,
           urlError.code == .notConnectedToInternet,
           configuration.waitForConnectivityBeforeReconnect {
            let waitTask = Task<Void, Never> { [timeout = configuration.connectivityWaitTimeout] in
                _ = try? await BlazeConnectivityWaiter.waitUntilReachable(timeout: timeout)
            }
            reconnectSleepTask = waitTask
            await waitTask.value
            reconnectSleepTask = nil
        } else {
            if let authHandler = configuration.authRefreshHandler,
               let httpStatus,
               authHandler.shouldAttemptRefresh(statusCode: httpStatus, headers: httpHeaders, attempt: attempt - 1) {
                try await authCoordinator.refreshIfNeeded(
                    using: authHandler,
                    seenGeneration: seenAuthGeneration
                )
            }
            let baseDelay = min(60.0, configuration.reconnectBaseDelay * pow(2.0, Double(attempt - 1)))
            let jitteredDelay = baseDelay * Double.random(in: 0.85...1.15)
            let sleepTask = Task<Void, Never> {
                _ = try? await Task.sleep(for: .seconds(jitteredDelay))
            }
            reconnectSleepTask = sleepTask
            await sleepTask.value
            reconnectSleepTask = nil
        }

        if isManuallyDisconnected || Task.isCancelled {
            return nil
        }
        return try await rebuildTask(attempt: attempt)
    }

    private func rebuildTask(attempt: Int) async throws -> URLSessionWebSocketTask {
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        openTaskIdentifier = nil
        hasOpenedCurrentTask = false
        pingLoopTask?.cancel()

        let request = try await buildAdaptedRequest(attempt: attempt)
        try Task.checkCancellation()
        if isManuallyDisconnected {
            throw BlazeError.cancelled
        }
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = configuration.maximumMessageSize
        task.priority = configuration.executionPriority.urlSessionTaskPriority
        webSocketTask = task
        task.resume()
        startPingLoop(for: task)
        return task
    }
}
