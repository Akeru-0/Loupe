import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import notify

/// The Mac's power source and its sleep. Tests use a fake one.
@MainActor protocol SystemPower: AnyObject {
    var isOnMains: Bool { get }
    /// Called when the Mac is plugged in or unplugged; nil stops it.
    func observe(_ onChange: (@MainActor @Sendable () -> Void)?)
    /// Keeps the Mac from sleeping when nobody uses it, until `allowSleep`; nil if macOS refuses. The display may
    /// sleep, and closing the lid or choosing Sleep still works.
    func preventSleep(reason: String) -> UInt32?
    func allowSleep(_ assertion: UInt32)
}

final class MacPower: SystemPower {
    private var token: Int32?

    var isOnMains: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        return IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPMACPowerKey
    }

    func observe(_ onChange: (@MainActor @Sendable () -> Void)?) {
        if let token { notify_cancel(token) }
        token = nil
        guard let onChange else { return }
        var new: Int32 = 0
        let status = notify_register_dispatch(kIOPSNotifyPowerSource, &new, .main) { _ in
            MainActor.assumeIsolated { onChange() }
        }
        if status == NOTIFY_STATUS_OK { token = new }
    }

    func preventSleep(reason: String) -> UInt32? {
        var assertion = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString, &assertion)
        return result == kIOReturnSuccess ? assertion : nil
    }

    func allowSleep(_ assertion: UInt32) { IOPMAssertionRelease(assertion) }
}

/// Keeps the Mac awake while it is wanted and the Mac is plugged in.
@MainActor final class KeepAwake {
    private let power: any SystemPower
    private let reason: String
    private var assertion: UInt32?

    init(power: any SystemPower, reason: String) {
        self.power = power
        self.reason = reason
    }

    var isWanted = false {
        didSet {
            guard isWanted != oldValue else { return }
            if isWanted { power.observe { [weak self] in self?.update() } } else { power.observe(nil) }
            update()
        }
    }

    private func update() {
        if isWanted, power.isOnMains {
            if assertion == nil { assertion = power.preventSleep(reason: reason) }
        } else if let held = assertion {
            assertion = nil
            power.allowSleep(held)
        }
    }
}
