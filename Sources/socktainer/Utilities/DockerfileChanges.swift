import Foundation

/// Errors raised while applying `docker import --change` (Dockerfile-instruction-like)
/// directives to a synthesized image config.
enum DockerfileChangeError: Error, LocalizedError {
    case invalidInstruction(String)
    case invalidValue(instruction: String, value: String)
    case expansionFailed(instruction: String, word: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .invalidInstruction(let instruction):
            return "\(instruction) is not a supported --change instruction"
        case .invalidValue(let instruction, let value):
            return "invalid value for \(instruction): \(value)"
        case .expansionFailed(let instruction, let word, let reason):
            return "\(instruction): failed to process \"\(word)\": \(reason)"
        }
    }
}

/// Accumulates the subset of `container_config`/OCI image config fields that
/// `docker import --change` can set. Serialized by `ContainerImageUtility` as the
/// image config's `config` object, matching Docker's PascalCase field names —
/// including `ExposedPorts`/`Volumes`, which `ContainerizationOCI.ImageConfig`
/// does not model but which `ImageStore.load` decodes past without error (extra
/// JSON keys are simply ignored), so they still round-trip through the store.
struct SynthesizedImageConfig: Sendable {
    var user: String?
    var exposedPorts: Set<String> = []
    var env: [String] = []
    var entrypoint: [String]?
    var cmd: [String]?
    var volumes: Set<String> = []
    var workingDir: String?
    var labels: [String: String] = [:]
    var stopSignal: String?
    var healthcheck: HealthcheckConfig?

    mutating func setEnv(key: String, value: String) {
        let prefix = "\(key)="
        if let index = env.firstIndex(where: { $0.hasPrefix(prefix) }) {
            env[index] = "\(key)=\(value)"
        } else {
            env.append("\(key)=\(value)")
        }
    }

    func toDict() -> [String: Any] {
        var dict: [String: Any] = [:]
        if let user, !user.isEmpty { dict["User"] = user }
        if !exposedPorts.isEmpty { dict["ExposedPorts"] = emptyObjectMap(for: exposedPorts) }
        if !env.isEmpty { dict["Env"] = env }
        if let entrypoint { dict["Entrypoint"] = entrypoint }
        if let cmd { dict["Cmd"] = cmd }
        if !volumes.isEmpty { dict["Volumes"] = emptyObjectMap(for: volumes) }
        if let workingDir, !workingDir.isEmpty { dict["WorkingDir"] = workingDir }
        if !labels.isEmpty { dict["Labels"] = labels }
        if let stopSignal, !stopSignal.isEmpty { dict["StopSignal"] = stopSignal }
        if let healthcheck, let data = try? JSONEncoder().encode(healthcheck),
            let object = try? JSONSerialization.jsonObject(with: data)
        {
            dict["Healthcheck"] = object
        }
        return dict
    }

    private func emptyObjectMap(for keys: Set<String>) -> [String: [String: String]] {
        Dictionary(uniqueKeysWithValues: keys.map { ($0, [:]) })
    }
}

/// Applies `docker import --change` directives (one Dockerfile instruction per
/// entry) to a `SynthesizedImageConfig`. Supports the instructions the
/// import route offers: CMD, ENTRYPOINT, ENV, EXPOSE, LABEL, STOPSIGNAL, USER, VOLUME, WORKDIR.
/// Anything else (ONBUILD, HEALTHCHECK, or a genuinely unknown
/// instruction) is rejected rather than silently dropped.
enum DockerfileChangeApplier {
    static func apply(_ changes: [String], to config: inout SynthesizedImageConfig) throws {
        var cmdSet = false
        for change in instructions(changes) {
            try applyOne(change, to: &config, cmdSet: &cmdSet)
        }
    }

    /// moby parses the changes joined by newlines: one value may hold several
    /// instructions, and a trailing backslash continues a line. Lines split on
    /// "\n" alone, which Swift's Characters hide in "\r\n", and lose trailing "\r"s.
    /// As in buildkit, comment lines are dropped, and so are blank lines inside a continuation.
    private static func instructions(_ changes: [String]) -> [String] {
        var result: [String] = []
        var pending: String?
        for scalars in changes.joined(separator: "\n").unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            var trimmed = String.UnicodeScalarView(scalars)
            while trimmed.last == "\r" { trimmed.removeLast() }
            let line = Substring(String(trimmed))
            if line.drop(while: \.isWhitespace).first == "#" { continue }
            if pending != nil, line.allSatisfy(\.isWhitespace) { continue }
            if let continued = continuation(line) {
                pending = (pending ?? "") + continued
            } else {
                result.append((pending ?? "") + line)
                pending = nil
            }
        }
        if let pending, !pending.isEmpty { result.append(pending) }
        return result
    }

    /// `line` without its continuation backslash and the spaces or tabs after it,
    /// or nil when it has none. As in buildkit's parser, a backslash right after
    /// another is escaped, not a continuation.
    private static func continuation(_ line: Substring) -> Substring? {
        guard let last = line.lastIndex(where: { $0 != " " && $0 != "\t" }), line[last] == "\\" else { return nil }
        let body = line[..<last]
        return body.hasSuffix("\\") ? nil : body
    }

    private static func applyOne(_ change: String, to config: inout SynthesizedImageConfig, cmdSet: inout Bool) throws {
        let trimmed = change.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        guard let separatorIndex = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            throw DockerfileChangeError.invalidInstruction(trimmed)
        }
        let instruction = trimmed[..<separatorIndex].uppercased()
        let rest = trimmed[trimmed.index(after: separatorIndex)...].trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else {
            throw DockerfileChangeError.invalidValue(instruction: instruction, value: "")
        }

        // Like moby, words are expanded against the env from before this instruction.
        let env = config.env
        func expand(_ word: String) throws -> String {
            do {
                return try ShellWordLexer.processWord(word, env: env)
            } catch let failure as ShellWordLexer.Failure {
                throw DockerfileChangeError.expansionFailed(instruction: instruction, word: word, reason: failure.message)
            }
        }

        switch instruction {
        case "CMD":
            config.cmd = try parseExecOrShellForm(instruction: instruction, rest)
            cmdSet = true
        case "ENTRYPOINT":
            config.entrypoint = try parseExecOrShellForm(instruction: instruction, rest)
            // Like moby: a new entrypoint drops the Cmd unless a CMD came before it.
            if !cmdSet { config.cmd = nil }
        case "ENV":
            for (key, value) in try parseNameValues(rest, instruction: instruction) {
                config.setEnv(key: try expand(key), value: try expand(value))
            }
        case "LABEL":
            for (key, value) in try parseNameValues(rest, instruction: instruction) {
                config.labels[try expand(key)] = try expand(value)
            }
        case "USER": config.user = try expand(rest)
        case "WORKDIR":
            let path = try expand(rest)
            guard !path.isEmpty else { throw DockerfileChangeError.invalidValue(instruction: instruction, value: rest) }
            config.workingDir = resolveWorkdir(path, from: config.workingDir)
        case "EXPOSE":
            // The only instruction whose words may expand to several.
            let ports = try whitespaceSplit(rest).flatMap { word in
                do {
                    return try ShellWordLexer.processWords(word, env: env)
                } catch let failure as ShellWordLexer.Failure {
                    throw DockerfileChangeError.expansionFailed(instruction: instruction, word: word, reason: failure.message)
                }
            }
            config.exposedPorts.formUnion(parsePorts(ports))
        case "VOLUME":
            for volume in try parseVolumes(instruction: instruction, rest) {
                let path = try expand(volume)
                guard !path.isEmpty else { throw DockerfileChangeError.invalidValue(instruction: instruction, value: volume) }
                config.volumes.insert(path)
            }
        case "STOPSIGNAL":
            let signal = try expand(rest)
            guard DockerSignal.isValid(signal) else { throw DockerfileChangeError.invalidValue(instruction: instruction, value: signal) }
            config.stopSignal = signal
        default:
            throw DockerfileChangeError.invalidInstruction(instruction)
        }
    }

    /// moby's `normalizeWorkdir`: a relative WORKDIR is joined to the current one; both are cleaned.
    static func resolveWorkdir(_ requested: String, from current: String?) -> String {
        DockerEnvFile.normalized(requested.hasPrefix("/") ? requested : "\(current ?? "/")/\(requested)")
    }

    /// CMD/ENTRYPOINT accept either JSON exec form (`["a", "b"]`) or shell form,
    /// which Docker wraps as `["/bin/sh", "-c", <rest>]`.
    private static func parseExecOrShellForm(instruction: String, _ rest: String) throws -> [String] {
        if rest.hasPrefix("[") {
            guard let data = rest.data(using: .utf8),
                let array = try? JSONDecoder().decode([String].self, from: data)
            else {
                throw DockerfileChangeError.invalidValue(instruction: instruction, value: rest)
            }
            return array
        }
        return ["/bin/sh", "-c", rest]
    }

    /// buildkit's `parseNameVal` for ENV and LABEL: `KEY=VALUE ...` (quotes kept for
    /// the expansion to remove), or the legacy `KEY VALUE` when the first word has no
    /// `=`, which takes the rest of the line as the value.
    private static func parseNameValues(_ rest: String, instruction: String) throws -> [(String, String)] {
        let words = parseWords(rest)
        guard let first = words.first else { throw DockerfileChangeError.invalidValue(instruction: instruction, value: rest) }
        if !first.contains("=") {
            guard let separator = rest.firstIndex(where: isBlank) else {
                throw DockerfileChangeError.invalidValue(instruction: instruction, value: rest)
            }
            let value = rest[separator...].drop(while: isBlank)
            return [(String(rest[..<separator]), String(value))]
        }
        return try words.map { word in
            // Blank before expansion: `""=x` sets the name "".
            guard let equals = word.firstIndex(of: "="), equals > word.startIndex else {
                throw DockerfileChangeError.invalidValue(instruction: instruction, value: word)
            }
            return (String(word[..<equals]), String(word[word.index(after: equals)...]))
        }
    }

    /// buildkit's `parseWords`: splits on whitespace outside quotes, keeping quotes and
    /// escapes. An escape at the end is dropped; within single quotes it escapes nothing.
    private static func parseWords(_ rest: String) -> [String] {
        var words: [String] = []
        var word = ""
        var inWord = false
        var blankOK = false
        var quote: Character?
        var iterator = rest.makeIterator()
        var lookahead = iterator.next()
        func advance() -> Character? {
            defer { lookahead = iterator.next() }
            return lookahead
        }
        while let char = advance() {
            if let open = quote {
                if char == open { quote = nil }
                if char == "\\" && open != "'" {
                    guard let escaped = advance() else {
                        quote = nil
                        continue
                    }
                    word.append(char)
                    word.append(escaped)
                    continue
                }
                word.append(char)
                continue
            }
            if char.isWhitespace {
                if inWord, blankOK || !word.isEmpty { words.append(word) }
                word = ""
                inWord = false
                blankOK = false
                continue
            }
            inWord = true
            if char == "'" || char == "\"" {
                quote = char
                blankOK = true
            }
            if char == "\\" {
                guard let escaped = advance() else { continue }
                word.append(char)
                word.append(escaped)
                continue
            }
            word.append(char)
        }
        if inWord, blankOK || !word.isEmpty { words.append(word) }
        return words
    }

    private static func isBlank(_ char: Character) -> Bool {
        char == " " || char == "\t" || char == "\u{0B}" || char == "\u{0C}" || char == "\r"
    }

    /// buildkit's split on `[\t\v\f\r ]+`, for EXPOSE and VOLUME's shell form.
    private static func whitespaceSplit(_ rest: String) -> [String] {
        rest.split(whereSeparator: isBlank).map(String.init)
    }

    /// `EXPOSE <port>[/<proto>] ...`, defaulting to `/tcp`.
    private static func parsePorts(_ ports: [String]) -> [String] {
        ports.map { $0.contains("/") ? $0 : "\($0)/tcp" }
    }

    /// `VOLUME ["/data", ...]` (JSON form) or `VOLUME /data /data2` (shell form), before expansion.
    private static func parseVolumes(instruction: String, _ rest: String) throws -> [String] {
        if rest.hasPrefix("[") {
            guard let data = rest.data(using: .utf8),
                let array = try? JSONDecoder().decode([String].self, from: data)
            else {
                throw DockerfileChangeError.invalidValue(instruction: instruction, value: rest)
            }
            return try array.map { volume in
                let trimmed = volume.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { throw DockerfileChangeError.invalidValue(instruction: instruction, value: volume) }
                return trimmed
            }
        }
        return whitespaceSplit(rest)
    }
}
