import ContainerizationError

extension ContainerizationError {
    /// Whether `error`, or any error it wraps in `cause`, is a `ContainerizationError` with
    /// `code`: `ContainerClient` wraps most failures in `.internalError` with the real one as `cause`.
    static func hasCode(_ code: Code, in error: any Error) -> Bool {
        var next: (any Error)? = error
        while let current = next as? ContainerizationError {
            if current.code == code { return true }
            next = current.cause
        }
        return false
    }
}
