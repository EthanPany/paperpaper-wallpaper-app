import Foundation
#if os(macOS)
import IOKit.ps
#endif

/// Tells whether the Mac is currently running on battery (i.e. the power
/// adapter is unplugged). Used by the rotation engine's "don't rotate on
/// battery" guard. Read on demand — power state changes are infrequent and a
/// one-shot query is cheaper than maintaining a run-loop source.
///
/// `onChange` additionally installs a run-loop source so a rotation that was
/// deferred for being on battery can run the moment you plug back in, rather
/// than waiting out a retry backoff.
enum PowerService {
    /// `true` when the machine is drawing from its internal battery rather than
    /// an AC adapter. Desktops (no battery) always report `false` — they're
    /// effectively always "plugged in", so a battery guard never blocks them.
    static var isOnBattery: Bool {
        #if os(macOS)
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return false
        }
        let providing = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as String?
        // kIOPSBatteryPowerValue == "Battery Power"; AC reads "AC Power".
        return providing == kIOPSBatteryPowerValue
        #else
        return false
        #endif
    }

    #if os(macOS)
    /// Handlers registered via `onChange`, plus the last state we reported so
    /// we only fire on real transitions. IOKit's callback fires for any power
    /// event (percentage ticks included), not just plug/unplug.
    @MainActor private static var changeHandlers: [(Bool) -> Void] = []
    @MainActor private static var lastReported: Bool?
    @MainActor private static var runLoopSource: CFRunLoopSource?
    #endif

    /// Observe plug / unplug transitions. Main-actor callback, transitions
    /// only. Handlers live for the process lifetime — singletons only.
    @MainActor
    static func onChange(_ handler: @escaping (Bool) -> Void) {
        #if os(macOS)
        changeHandlers.append(handler)
        lastReported = lastReported ?? isOnBattery
        guard runLoopSource == nil else { return }
        guard let source = IOPSNotificationCreateRunLoopSource({ _ in
            Task { @MainActor in PowerService.deliverIfChanged() }
        }, nil)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        runLoopSource = source
        #endif
    }

    #if os(macOS)
    @MainActor
    private static func deliverIfChanged() {
        let now = isOnBattery
        guard lastReported != now else { return }
        lastReported = now
        for handler in changeHandlers { handler(now) }
    }
    #endif
}
