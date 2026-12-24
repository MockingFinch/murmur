import Foundation

/// Pure metadata for a macOS audio input device, used by `AudioInputPolicy`
/// so microphone selection and screen-mirroring fallback rules stay testable
/// without touching live CoreAudio hardware.
public struct AudioInputDescriptor: Equatable, Sendable {
    public let uid: String
    public let name: String
    public let isDefault: Bool
    public let isBuiltIn: Bool
    public let isVirtual: Bool
    public let isAggregate: Bool
    public let isAlive: Bool

    public init(
        uid: String,
        name: String,
        isDefault: Bool = false,
        isBuiltIn: Bool = false,
        isVirtual: Bool = false,
        isAggregate: Bool = false,
        isAlive: Bool = true
    ) {
        self.uid = uid
        self.name = name
        self.isDefault = isDefault
        self.isBuiltIn = isBuiltIn
        self.isVirtual = isVirtual
        self.isAggregate = isAggregate
        self.isAlive = isAlive
    }

    public var isPhysical: Bool { !isVirtual && !isAggregate }
}

/// Decides which microphone(s) `AudioCapture` should try in priority order.
///
/// Key guarantees:
/// - Explicitly pinned devices (`preferredUID`) are always tried first, even if
///   virtual or aggregate, with the Mac's built-in mic as an automatic safety net.
/// - When following `System Default` (`preferredUID` empty), virtual/aggregate
///   loopback devices (such as screen-mirroring drivers) never hijack capture
///   away from the Mac's built-in microphone.
/// - If any primary candidate fails to start, capture falls back cleanly to the
///   built-in microphone and then any other live physical input.
public enum AudioInputPolicy {
    public static func orderedCandidates(
        devices: [AudioInputDescriptor],
        preferredUID: String
    ) -> [AudioInputDescriptor] {
        guard !devices.isEmpty else { return [] }
        let alive = devices.filter(\.isAlive)
        let pool = alive.isEmpty ? devices : alive

        var result: [AudioInputDescriptor] = []
        var seen = Set<String>()
        func add(_ device: AudioInputDescriptor?) {
            guard let device, seen.insert(device.uid).inserted else { return }
            result.append(device)
        }
        func addAll(_ matching: [AudioInputDescriptor]) {
            for d in matching { add(d) }
        }

        let builtIns = pool.filter(\.isBuiltIn)
        let defaultDev = pool.first(where: \.isDefault)
        let physicals = pool.filter(\.isPhysical)

        if !preferredUID.isEmpty {
            // 1. Honor the user's explicit pin first.
            add(pool.first { $0.uid == preferredUID })
            // 2. Fall back to built-in Mac mic, then physical default, then other physicals.
            addAll(builtIns)
            if let defaultDev, defaultDev.isPhysical { add(defaultDev) }
            addAll(physicals)
            add(defaultDev)
            addAll(pool)
        } else {
            // 1. System default if it is a physical microphone (built-in, USB, Bluetooth, etc.).
            if let defaultDev, defaultDev.isPhysical { add(defaultDev) }
            // 2. Built-in Mac microphone (wins ahead of virtual/aggregate screen-mirroring
            //    devices, and backs up any external default that fails to start).
            addAll(builtIns)
            // 3. Virtual/aggregate default (for Macs without a built-in mic, e.g. Mac Studio).
            add(defaultDev)
            // 4. Any remaining live inputs.
            addAll(physicals)
            addAll(pool)
        }

        return result
    }

    /// Whether an active recording should switch microphones when macOS changes
    /// its system default input device mid-sentence.
    public static func shouldFollowDefaultInputChange(
        current: AudioInputDescriptor,
        newDefault: AudioInputDescriptor,
        preferredUID: String
    ) -> Bool {
        guard preferredUID.isEmpty else { return false }
        guard newDefault.uid != current.uid else { return false }
        guard newDefault.isAlive else { return false }
        // Never let a virtual or aggregate screen-mirroring driver pull an active
        // recording off the Mac's built-in microphone.
        if current.isBuiltIn && !newDefault.isPhysical { return false }
        return true
    }
}
