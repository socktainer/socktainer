import Foundation

/// Whether `error` is Apple's refusal of a bootstrap or start that another request already
/// did: "container expected to be in <state> state, got: booted|running". Matches
/// `description`, which is not localized and includes a wrapped cause.
func isBenignStartRace(_ error: Error) -> Bool {
    let message = String(describing: error)
    return message.contains("container expected to be in")
        && (message.contains("got: booted") || message.contains("got: running"))
}
