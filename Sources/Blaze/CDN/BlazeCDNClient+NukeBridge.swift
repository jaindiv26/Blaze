import CryptoKit
import Foundation
import Nuke

internal enum BlazeCDNRequestPropertyKey {
    static let executionPriority = "com.blaze.cdn.executionPriority"
}

internal extension BlazeExecutionPriority {
    var wireTag: String {
        switch self {
        case .background: return "background"
        case .utility: return "utility"
        case .userInitiated: return "userInitiated"
        case .high: return "high"
        }
    }

    init?(wireTag: String) {
        switch wireTag {
        case "background": self = .background
        case "utility": self = .utility
        case "userInitiated": self = .userInitiated
        case "high": self = .high
        default: return nil
        }
    }
}

/// Nuke pipeline delegate forwarding `cacheKeyProvider` overrides while preserving header (including `Accept` format negotiation) and processor cache separation.
internal final class BlazeNukePipelineDelegate: ImagePipeline.Delegate, @unchecked Sendable {
    private let cacheKeyProvider: (@Sendable (URL) -> String)?

    init(cacheKeyProvider: (@Sendable (URL) -> String)? = nil) {
        self.cacheKeyProvider = cacheKeyProvider
    }

    func cacheKey(for request: ImageRequest, pipeline: ImagePipeline) -> String? {
        guard let url = request.url ?? request.urlRequest?.url else {
            return nil
        }
        let baseKey = cacheKeyProvider?(url) ?? url.absoluteString
        let headerSuffix = Self.headerCacheKeySuffix(from: request.urlRequest?.allHTTPHeaderFields)
        let processorSuffix = ImageProcessors.Composition(request.processors).identifier
        return "\(baseKey)\(headerSuffix)\(processorSuffix)"
    }

    private static func headerCacheKeySuffix(from headerFields: [String: String]?) -> String {
        guard let headerFields, !headerFields.isEmpty else { return "" }
        // Preserve `Accept` in cache keys so CDN content-negotiated formats (e.g. AVIF vs WebP) do not collide.
        let ignoredHeaders: Set<String> = ["if-none-match", "if-modified-since", "user-agent"]
        let filtered = headerFields
            .filter { !ignoredHeaders.contains($0.key.lowercased()) }
            .sorted { $0.key.lowercased() < $1.key.lowercased() }
        guard !filtered.isEmpty else { return "" }
        let serialized = filtered.map { "\($0.key.lowercased())=\($0.value)" }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(serialized.utf8))
        return "|h:" + BlazeRuntimeSupport.sha256Hex(digest)
    }
}

/// Custom Nuke `DataLoading` adapter bridging `BlazeCDNClient`'s isolated `URLSession`,
/// per-request execution priority, and shared `BlazeResilientExecutor` into Nuke's `ImagePipeline`.
internal final class BlazeNukeDataLoader: DataLoading, @unchecked Sendable {
    private let defaultPriority: BlazeExecutionPriority
    private let executor: @Sendable (URLRequest, BlazeExecutionPriority) async throws -> (Data, HTTPURLResponse)

    init(
        defaultPriority: BlazeExecutionPriority,
        executor: @escaping @Sendable (URLRequest, BlazeExecutionPriority) async throws -> (Data, HTTPURLResponse)
    ) {
        self.defaultPriority = defaultPriority
        self.executor = executor
    }

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable ((any Error)?) -> Void
    ) -> any Nuke.Cancellable {
        let resolvedPriority: BlazeExecutionPriority
        if let raw = URLProtocol.property(forKey: BlazeCDNRequestPropertyKey.executionPriority, in: request) as? String,
           let parsed = BlazeExecutionPriority(wireTag: raw) {
            resolvedPriority = parsed
        } else {
            resolvedPriority = defaultPriority
        }

        let gate = CompletionGate(completion: completion)
        let task = Task(priority: resolvedPriority.taskPriority) { [executor] in
            do {
                try Task.checkCancellation()
                let (data, response) = try await executor(request, resolvedPriority)
                try Task.checkCancellation()
                if let completionHandler = gate.claimForSuccess() {
                    didReceiveData(data, response)
                    completionHandler(nil)
                }
            } catch is CancellationError {
                gate.finish(with: URLError(.cancelled))
            } catch {
                gate.finish(with: error)
            }
        }
        return TaskCancellable(task: task, gate: gate)
    }

    private final class CompletionGate: @unchecked Sendable {
        private struct State {
            var isFinished = false
            var completion: (@Sendable ((any Error)?) -> Void)?
        }

        private let stateLock: BlazeLock<State>

        init(completion: @escaping @Sendable ((any Error)?) -> Void) {
            self.stateLock = BlazeLock(State(isFinished: false, completion: completion))
        }

        func claimForSuccess() -> (@Sendable ((any Error)?) -> Void)? {
            stateLock.withLock { state in
                guard !state.isFinished else { return nil }
                state.isFinished = true
                let block = state.completion
                state.completion = nil
                return block
            }
        }

        func finish(with error: (any Error)?) {
            let block = stateLock.withLock { state -> (@Sendable ((any Error)?) -> Void)? in
                guard !state.isFinished else { return nil }
                state.isFinished = true
                let completion = state.completion
                state.completion = nil
                return completion
            }
            block?(error)
        }
    }

    private final class TaskCancellable: Nuke.Cancellable, @unchecked Sendable {
        private let task: Task<Void, Never>
        private let gate: CompletionGate

        init(task: Task<Void, Never>, gate: CompletionGate) {
            self.task = task
            self.gate = gate
        }

        func cancel() {
            task.cancel()
            gate.finish(with: URLError(.cancelled))
        }
    }
}
