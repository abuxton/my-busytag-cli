import CoreAudio
import CoreMediaIO
import EventKit
import Foundation

/// Is anything capturing from a microphone or camera right now? No permission needed: this
/// asks whether the devices are in use, it never listens or looks.
enum CallSensor {
    static func micInUse() -> Bool {
        // Per-process input state (macOS 14.4+): true only for real capture, unlike the device's
        // "running" flag, which is also set by plain playback on headsets.
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        var procs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &procs) == noErr else { return false }
        for p in procs {
            var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                               mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var s = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(p, &a, 0, nil, &s, &running) == noErr, running != 0 { return true }
        }
        return false
    }

    static func cameraInUse() -> Bool {
        var addr = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                                             mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                             mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == 0, size > 0 else { return false }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &addr, 0, nil, size, &used, &ids) == 0 else { return false }
        for id in ids {
            var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
                                              mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                              mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
            var running: UInt32 = 0
            var u: UInt32 = 0
            if CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &u, &running) == 0, running != 0 {
                return true
            }
        }
        return false
    }
}

/// Your calendars, through macOS (iCloud, Google, Exchange… whatever Calendar.app shows).
@MainActor
final class CalendarSensor {
    private let store = EKEventStore()
    private(set) var authorized = EKEventStore.authorizationStatus(for: .event) == .fullAccess

    func requestAccess() async -> Bool {
        if authorized { return true }
        authorized = (try? await store.requestFullAccessToEvents()) ?? false
        return authorized
    }

    struct Meeting: Equatable {
        let id: String
        let title: String
        let start: Date
        let end: Date
    }

    /// Timed events you're busy for and haven't declined, from now to `horizon` ahead.
    func meetings(within horizon: TimeInterval, now: Date = Date()) -> [Meeting] {
        guard authorized else { return [] }
        let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-12 * 3600),
                                            end: now.addingTimeInterval(horizon), calendars: nil)
        return store.events(matching: pred)
            .filter { ev in
                !ev.isAllDay && ev.endDate > now && ev.availability != .free && ev.status != .canceled &&
                    ev.attendees?.first(where: \.isCurrentUser)?.participantStatus != .declined
            }
            .sorted { $0.startDate < $1.startDate }
            .map { Meeting(id: $0.calendarItemIdentifier, title: $0.title ?? "Busy", start: $0.startDate, end: $0.endDate) }
    }
}
