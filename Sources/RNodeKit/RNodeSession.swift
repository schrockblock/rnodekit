import Foundation

/// Task 1 stub: only the reason constants, so `PublicTypesTests` compiles. Task 5 adds the session itself.
public actor RNodeSession {
    public static let firmwareTooOldReason = "firmware too old"
    public static let pairingRequiredReason = "pairing required"
    public static let pairingRemovedReason = "pairing removed"
    public static let configurationRejectedReason = "configuration rejected"
}
