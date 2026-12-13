#if os(macOS)
import Foundation
import IOKit.pwr_mgt
import Observation

@MainActor
@Observable final class MacAgentSleepPrevention {
    private(set) var isHolding = false
    private(set) var issue: String?
    private var assertion: IOPMAssertionID?
    private var monitoring: Task<Void, Never>?

    func start(hasActiveAgent: @escaping () async -> Bool) {
        stop()
        monitoring = Task { [weak self] in
            while !Task.isCancelled {
                let active = await hasActiveAgent()
                guard !Task.isCancelled, let self else { return }
                self.update(active: active)
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
            }
        }
    }

    func stop() {
        monitoring?.cancel()
        monitoring = nil
        update(active: false)
    }

    private func update(active: Bool) {
        if active {
            guard assertion == nil else { return }
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "GitKittie Terminal working agents" as CFString,
                &id
            )
            if result == kIOReturnSuccess {
                assertion = id
                isHolding = true
                issue = nil
            } else {
                issue = "macOS couldn’t keep this Mac awake."
            }
        } else {
            if let assertion {
                IOPMAssertionRelease(assertion)
                self.assertion = nil
            }
            isHolding = false
            issue = nil
        }
    }
}
#endif
