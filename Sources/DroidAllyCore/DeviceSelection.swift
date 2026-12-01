import Foundation

public enum DeviceSelection {
    /// An explicit launch target must never silently fall back to another phone.
    /// A later user selection takes precedence while that device remains present.
    public static func index(in devices: [AndroidDevice], currentSerial: String?, preferredSerial: String?) -> Int? {
        if let currentSerial, let index = devices.firstIndex(where: { $0.serial == currentSerial }) { return index }
        if let preferredSerial { return devices.firstIndex(where: { $0.serial == preferredSerial }) }
        return devices.isEmpty ? nil : 0
    }

    /// A saved session can use its original transport or the same phone's
    /// currently authenticated Companion connection. Never select by model name.
    public static func restoreCandidates(in devices: [AndroidDevice], savedSerial: String,
                                         selectedSerial: String?, authenticatedAlias: String?) -> [AndroidDevice] {
        let serials: [String]
        if let authenticatedAlias, authenticatedAlias != savedSerial {
            serials = selectedSerial == authenticatedAlias ? [authenticatedAlias, savedSerial] : [savedSerial, authenticatedAlias]
        } else {
            serials = [savedSerial]
        }
        return serials.compactMap { serial in devices.first { $0.serial == serial && $0.state == "device" } }
    }
}
