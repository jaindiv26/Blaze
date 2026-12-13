import Foundation

// MARK: - In-Memory API Response Cache (OOM-purgeable)

internal final class BlazeResponseCache: @unchecked Sendable {
    private let maxBytes: Int
    private let lock = BlazeLock<CacheState>(CacheState())

    private struct Node {
        var response: BlazeCachedAPIResponse
        var prev: String?
        var next: String?
    }

    private struct CacheState {
        var nodes: [String: Node] = [:]
        var headKey: String?
        var tailKey: String?
        var totalBytes: Int = 0
    }

    init(maxBytes: Int = 16 * 1024 * 1024) {
        self.maxBytes = max(0, maxBytes)
    }

    func entry(for key: String) -> BlazeCachedAPIResponse? {
        lock.withLock { state in
            guard let node = state.nodes[key] else { return nil }
            if state.tailKey != key {
                unlink(key, in: &state)
                append(key, response: node.response, in: &state)
            }
            return node.response
        }
    }

    func store(_ response: BlazeCachedAPIResponse, for key: String) {
        guard maxBytes > 0, response.data.count <= maxBytes else { return }
        lock.withLock { state in
            if let removed = removeNode(key, in: &state) {
                state.totalBytes -= removed.data.count
            }
            append(key, response: response, in: &state)
            state.totalBytes += response.data.count

            while state.totalBytes > maxBytes, let oldestKey = state.headKey {
                if let evicted = removeNode(oldestKey, in: &state) {
                    state.totalBytes -= evicted.data.count
                }
            }
        }
    }

    func remove(for key: String) {
        lock.withLock { state in
            if let removed = removeNode(key, in: &state) {
                state.totalBytes -= removed.data.count
            }
        }
    }

    @discardableResult
    func purgeAll() -> Int {
        let (count, oldNodes) = lock.withLock { state -> (Int, [String: Node]) in
            let count = state.nodes.count
            let captured = state.nodes
            state.nodes = [:]
            state.headKey = nil
            state.tailKey = nil
            state.totalBytes = 0
            return (count, captured)
        }
        if !oldNodes.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                _ = oldNodes
            }
        }
        return count
    }

    var currentEntryCount: Int {
        lock.value.nodes.count
    }

    var currentByteCount: Int {
        lock.value.totalBytes
    }

    private func unlink(_ key: String, in state: inout CacheState) {
        guard let node = state.nodes[key] else { return }
        if let prev = node.prev {
            state.nodes[prev]?.next = node.next
        } else {
            state.headKey = node.next
        }
        if let next = node.next {
            state.nodes[next]?.prev = node.prev
        } else {
            state.tailKey = node.prev
        }
    }

    @discardableResult
    private func removeNode(_ key: String, in state: inout CacheState) -> BlazeCachedAPIResponse? {
        unlink(key, in: &state)
        return state.nodes.removeValue(forKey: key)?.response
    }

    private func append(_ key: String, response: BlazeCachedAPIResponse, in state: inout CacheState) {
        let oldTail = state.tailKey
        state.nodes[key] = Node(response: response, prev: oldTail, next: nil)
        if let oldTail {
            state.nodes[oldTail]?.next = key
        } else {
            state.headKey = key
        }
        state.tailKey = key
    }
}
