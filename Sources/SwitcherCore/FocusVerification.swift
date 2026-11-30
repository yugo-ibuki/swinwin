/// Decisions for the bounded reads after a window focus request. Accepting the
/// request isn't evidence; only an exact read from the still-frontmost app is.
public struct FocusVerification<ID: Equatable> {
    public enum Decision: Equatable {
        case discard, confirm, repair, retry, unconfirmed
    }

    private let selected: ID
    private let canRepair: Bool
    private var attempts = 0

    public init(selected: ID, canRepair: Bool) {
        self.selected = selected
        self.canRepair = canRepair
    }

    public mutating func observe(_ focused: ID?, isCurrent: Bool, isAppFrontmost: Bool) -> Decision {
        guard isCurrent else { return .discard }
        attempts += 1
        if isAppFrontmost, focused == selected { return .confirm }
        guard attempts == 1 else { return .unconfirmed }
        return canRepair && isAppFrontmost ? .repair : .retry
    }
}
