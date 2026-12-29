import Foundation

/// Returns true when `error` represents a benign concurrent-start race from
/// Apple Container — the container was already bootstrapped or started by
/// another concurrent request. Callers should swallow the error rather than
/// recording a synthetic exit code or propagating it to the caller.
///
/// Apple's API server mostly short-circuits a second bootstrap or start itself; the
/// runtime refuses one only when the server's view lags it. It surfaces both as
/// `.invalidState` errors that name the state it found: "container expected to be in
/// created (or booted) state, got: booted (or running)". Any other state, or any other
/// `.invalidState` error, is a real failure.
/// We match on `description` (not `localizedDescription`) to avoid locale-dependent
/// translations.
func isBenignStartRace(_ error: Error) -> Bool {
    let message = String(describing: error)
    return message.contains("container expected to be in")
        && (message.contains("got: booted") || message.contains("got: running"))
}
