import Foundation
import Testing
@testable import Blaze

private final class WeakWebSocketClientReference: @unchecked Sendable {
    weak var value: BlazeWebSocketClient?

    init(_ value: BlazeWebSocketClient) {
        self.value = value
    }
}

private struct WebSocketLifetimeFixture {
    let owner: BlazeLock<BlazeWebSocketClient?>
    let delegate: BlazeWebSocketSessionDelegate
    let weakClient: WeakWebSocketClientReference
    let states: AsyncStream<BlazeWebSocketState>
}

private func makeWebSocketLifetimeFixture() async -> WebSocketLifetimeFixture {
    let configuration = BlazeWebSocketConfiguration(
        url: URL(string: "ws://127.0.0.1:1")!
    )
    let client = BlazeWebSocketClient(configuration: configuration)
    let states = await client.stateUpdates()
    let delegate = await client.sessionDelegate
    let fixture = WebSocketLifetimeFixture(
        owner: BlazeLock<BlazeWebSocketClient?>(client),
        delegate: delegate,
        weakClient: WeakWebSocketClientReference(client),
        states: states
    )
    return fixture
}

private func expectReleased(_ fixture: WebSocketLifetimeFixture) async throws {
    let states = fixture.states
    try await BlazeDeadlineExecutor.run(deadline: .now + .seconds(3)) {
        for await _ in states {}
    }
    #expect(fixture.weakClient.value == nil)
}

private func waitForSemaphore(_ semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now() + 5) == .success
}

private func runOffExecutor<T: Sendable>(_ action: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(returning: action())
        }
    }
}

enum WebSocketDelegateCallback: Sendable {
    case open
    case close
    case complete

    func invoke(on delegate: BlazeWebSocketSessionDelegate) {
        switch self {
        case .open:
            delegate.onOpen?(1, "test")
        case .close:
            delegate.onClose?(1, .normalClosure, nil)
        case .complete:
            delegate.onComplete?(1, nil)
        }
    }
}

@Suite("WebSocket Delegate Teardown Lifetime")
struct BlazeWebSocketTeardownLifetimeTests {
    // The hook used by this test is DEBUG-only in the product.
    #if DEBUG
    @Test(arguments: [WebSocketDelegateCallback.open, .close, .complete])
    func lastClientReleaseWaitsForDelegateEventChainUnlock(
        _ callbackKind: WebSocketDelegateCallback
    ) async throws {
        let fixture = await makeWebSocketLifetimeFixture()
        let owner = fixture.owner
        let delegate = fixture.delegate
        let weakClient = fixture.weakClient
        let enteredEventChain = DispatchSemaphore(value: 0)
        let releaseEventChain = DispatchSemaphore(value: 0)
        let hookWaitSucceeded = BlazeLock<Bool?>(nil)
        var releasedEventChain = false
        defer {
            if !releasedEventChain {
                releaseEventChain.signal()
            }
        }

        delegate.onEventChainLockAcquiredForTesting = {
            enteredEventChain.signal()
            hookWaitSucceeded.setValue(waitForSemaphore(releaseEventChain))
        }

        let callbackCompletion = AsyncStream<Void> { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                callbackKind.invoke(on: delegate)
                continuation.yield(())
                continuation.finish()
            }
        }
        let reachedEventChain = await runOffExecutor {
            waitForSemaphore(enteredEventChain)
        }
        #expect(reachedEventChain)

        owner.setValue(nil)
        #expect(weakClient.value != nil)

        releaseEventChain.signal()
        releasedEventChain = true
        let callbackCompleted = try await BlazeDeadlineExecutor.run(
            deadline: .now + .seconds(3)
        ) {
            var receivedCompletion = false
            for await _ in callbackCompletion {
                receivedCompletion = true
            }
            return receivedCompletion
        }
        delegate.onEventChainLockAcquiredForTesting = nil
        #expect(hookWaitSucceeded.value == true)
        #expect(callbackCompleted)
        try await expectReleased(fixture)
    }

    #endif

    @Test
    func concurrentDelegateCallbacksRaceWithLastClientRelease() async throws {
        for iteration in 0..<64 {
            let fixture = await makeWebSocketLifetimeFixture()
            let owner = fixture.owner
            let delegate = fixture.delegate
            let taskID = iteration + 1

            #expect(owner.value != nil)

            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await Task.yield()
                    delegate.onOpen?(taskID, "test")
                }
                group.addTask {
                    await Task.yield()
                    delegate.onClose?(taskID, .normalClosure, nil)
                }
                group.addTask {
                    await Task.yield()
                    delegate.onComplete?(taskID, nil)
                }
                group.addTask {
                    await Task.yield()
                    owner.setValue(nil)
                }
                await group.waitForAll()
            }

            try await expectReleased(fixture)
        }
    }

    @Test
    func finalDelegateCallbacksAfterClientReleaseAreHarmless() async throws {
        let fixture = await makeWebSocketLifetimeFixture()
        let delegate = fixture.delegate

        fixture.owner.setValue(nil)
        try await expectReleased(fixture)

        delegate.onOpen?(1, "test")
        delegate.onClose?(1, .normalClosure, nil)
        delegate.onComplete?(1, nil)
    }
}
