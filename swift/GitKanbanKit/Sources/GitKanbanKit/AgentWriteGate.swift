import Foundation

/// FIFO process-local lock for complete agent mutations. Holding it across the read,
/// transform and write prevents two MCP clients in the same app from overwriting the
/// other's freshly committed card or review edit.
actor AgentWriteGate {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !held { held = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { held = false } else { waiters.removeFirst().resume() }
    }
}
