import Foundation
import IOKit.pwr_mgt

/// Prevents macOS system/display sleep while a remote session or Host server is active.
public final class PowerAssertionManager {
    private var assertionID: IOPMAssertionID = 0
    private var isActive = false
    private var processActivity: NSObjectProtocol?

    public init() {}

    public func enable(reason: String = "BeamDesk 원격접속 세션 유지 중") {
        guard !isActive else { return }
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        if result == kIOReturnSuccess {
            isActive = true
        }
        processActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled, .idleSystemSleepDisabled],
            reason: reason
        )
    }

    public func disable() {
        if isActive {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            isActive = false
        }
        if let token = processActivity {
            ProcessInfo.processInfo.endActivity(token)
            processActivity = nil
        }
    }

    /// Turns the display on, as a key press would. A sleeping display gives nothing to capture.
    public static func wakeDisplay() {
        var id = IOPMAssertionID(0)
        IOPMAssertionDeclareUserActivity("BeamDesk 원격 접속" as CFString, kIOPMUserActiveLocal, &id)
    }

    deinit {
        disable()
    }
}
