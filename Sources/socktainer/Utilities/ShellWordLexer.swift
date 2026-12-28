/// buildkit's shell lexer (`frontend/dockerfile/shell/lex.go`), which moby runs on
/// `--change` words: quotes and escapes are removed and `$VAR`, `${VAR}` and
/// `${VAR[:]-word}`, `${VAR[:]+word}`, `${VAR[:]?word}`, `${VAR#[#]pattern}`,
/// `${VAR%[%]pattern}` and `${VAR/[/]pattern/replacement}` are expanded from `env`.
struct ShellWordLexer {
    struct Failure: Error {
        let message: String
    }

    private static let escape: Unicode.Scalar = "\\"
    private let scalars: [Unicode.Scalar]
    private var position = 0
    private let env: [String: String]
    /// Shared by nested words, as in buildkit: a `${…}` resets the words around it.
    private var wordsBuffer = ""
    /// `${…}` nesting so far: each level recurses, and the stack of a concurrency
    /// thread overflows at about 100 levels in a debug build. buildkit has no limit.
    private var depth = 0
    static let maxDepth = 32

    private init(_ word: String, env: [String]) {
        scalars = Array(word.unicodeScalars)
        var values: [String: String] = [:]
        for entry in env {
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            values[String(parts[0])] = parts.count > 1 ? String(parts[1]) : ""
        }
        self.env = values
    }

    /// moby's `ProcessWord`.
    static func processWord(_ word: String, env: [String]) throws -> String {
        var lexer = ShellWordLexer(word, env: env)
        return try lexer.process(stop: nil, rawEscapes: false).result
    }

    /// moby's `ProcessWords`: the word split on whitespace after expansion.
    static func processWords(_ word: String, env: [String]) throws -> [String] {
        var lexer = ShellWordLexer(word, env: env)
        return try lexer.process(stop: nil, rawEscapes: false).words
    }

    private func peek() -> Unicode.Scalar? { position < scalars.count ? scalars[position] : nil }

    private mutating func next() -> Unicode.Scalar? {
        guard let scalar = peek() else { return nil }
        position += 1
        return scalar
    }

    private struct Words {
        var words: [String] = []
        var inWord = false

        mutating func add(_ scalar: Unicode.Scalar, to buffer: inout String) {
            if scalar.properties.isWhitespace {
                if inWord, !buffer.isEmpty {
                    words.append(buffer)
                    buffer = ""
                    inWord = false
                }
            } else {
                addRaw(String(scalar), to: &buffer)
            }
        }

        mutating func addRaw(_ string: String, to buffer: inout String) {
            buffer += string
            inWord = true
        }

        mutating func finish(_ buffer: inout String) -> [String] {
            if !buffer.isEmpty {
                words.append(buffer)
                buffer = ""
                inWord = false
            }
            return words
        }
    }

    private mutating func process(stop: Unicode.Scalar?, rawEscapes: Bool) throws -> (result: String, words: [String]) {
        var result = ""
        wordsBuffer = ""
        var words = Words()
        while let scalar = peek() {
            if let stop, scalar == stop {
                position += 1
                return (result, words.finish(&wordsBuffer))
            }
            switch scalar {
            case "$":
                let value = try processDollar()
                result += value
                for s in value.unicodeScalars { words.add(s, to: &wordsBuffer) }
            case "'", "\"", "<":
                let value: String
                switch scalar {
                case "'": value = try singleQuoted()
                case "\"": value = try doubleQuoted(rawEscapes)
                default: value = heredocStart()
                }
                result += value
                words.addRaw(value, to: &wordsBuffer)
            default:
                position += 1
                var char = scalar
                if char == Self.escape {
                    if rawEscapes {
                        words.addRaw(String(char), to: &wordsBuffer)
                        result.unicodeScalars.append(char)
                    }
                    // An escape at the end is dropped.
                    guard let escaped = next() else { break }
                    char = escaped
                    words.addRaw(String(char), to: &wordsBuffer)
                } else {
                    words.add(char, to: &wordsBuffer)
                }
                result.unicodeScalars.append(char)
            }
        }
        if let stop {
            throw Failure(message: "unexpected end of statement while looking for matching \(stop)")
        }
        return (result, words.finish(&wordsBuffer))
    }

    /// `<` or `<<` and the blanks after it, kept as one unsplit piece.
    private mutating func heredocStart() -> String {
        position += 1
        guard peek() == "<" else { return "<" }
        position += 1
        var result = "<<"
        while let scalar = peek(), scalar == " " || scalar == "\t" || scalar == "\r" {
            result.unicodeScalars.append(scalar)
            position += 1
        }
        return result
    }

    /// Everything up to the next `'`, as is.
    private mutating func singleQuoted() throws -> String {
        position += 1
        var result = ""
        while true {
            guard let scalar = next() else {
                throw Failure(message: "unexpected end of statement while looking for matching single-quote")
            }
            if scalar == "'" { return result }
            result.unicodeScalars.append(scalar)
        }
    }

    /// Up to the next unescaped `"`, expanding `$`; only `"`, `$` and the escape can be escaped.
    private mutating func doubleQuoted(_ rawEscapes: Bool) throws -> String {
        position += 1
        var result = ""
        while true {
            switch peek() {
            case nil:
                throw Failure(message: "unexpected end of statement while looking for matching double-quote")
            case "\"":
                position += 1
                return result
            case "$":
                result += try processDollar()
            default:
                var char = next()!
                if char == Self.escape {
                    if rawEscapes { result.unicodeScalars.append(char) }
                    switch peek() {
                    case nil: continue
                    case "\"", "$", Self.escape: char = next()!
                    default: break
                    }
                }
                result.unicodeScalars.append(char)
            }
        }
    }

    private mutating func processDollar() throws -> String {
        position += 1
        guard peek() == "{" else {
            let name = processName()
            return name.isEmpty ? "$" : env[name] ?? ""
        }
        position += 1
        depth += 1
        defer { depth -= 1 }
        guard depth <= Self.maxDepth else {
            throw Failure(message: "syntax error: substitutions nested deeper than \(Self.maxDepth)")
        }
        switch peek() {
        case nil: throw Failure(message: "syntax error: missing '}'")
        case "{", "}", ":": throw Failure(message: "syntax error: bad substitution")
        default: break
        }
        let name = processName()
        var modifier = next()
        var shown = modifier.map(String.init) ?? "\u{FFFD}"
        var nullIsUnset = false
        switch modifier {
        case "}":
            return env[name] ?? ""
        case "/":
            return try replace(name)
        case ":", "+", "-", "?", "#", "%":
            if modifier == ":" {
                nullIsUnset = true
                modifier = next()
                shown += modifier.map(String.init) ?? "\u{FFFD}"
            }
        default:
            throw Failure(message: "unsupported modifier (\(shown)) in substitution")
        }
        let rawEscapes = modifier == "#" || modifier == "%"
        if nullIsUnset, rawEscapes {
            throw Failure(message: "unsupported modifier (\(shown)) in substitution")
        }
        var word = try processStop("}", rawEscapes: rawEscapes, missing: "syntax error: missing '}'")
        let value = env[name]
        let unset = value == nil || (nullIsUnset && value == "")
        switch modifier {
        case "-":
            return unset ? word : value!
        case "+":
            return unset ? "" : word
        case "?":
            guard let value else { throw Failure(message: "\(name): \(word.isEmpty ? "is not allowed to be unset" : word)") }
            if nullIsUnset, value.isEmpty {
                throw Failure(message: "\(name): \(word.isEmpty ? "is not allowed to be empty" : word)")
            }
            return value
        case "#", "%":
            // `#`/`%` remove the shortest match, `##`/`%%` the longest.
            let greedy = word.unicodeScalars.first == modifier
            if greedy { word.unicodeScalars.removeFirst() }
            return modifier == "%"
                ? try Self.trimSuffix(word, from: value ?? "", greedy: greedy)
                : try Self.trimPrefix(word, from: value ?? "", greedy: greedy)
        default:
            throw Failure(message: "unsupported modifier (\(shown)) in substitution")
        }
    }

    /// `process(stop:)`, its failure at the end of the word reported as `missing`.
    private mutating func processStop(_ stop: Unicode.Scalar, rawEscapes: Bool, missing: String) throws -> String {
        do {
            return try process(stop: stop, rawEscapes: rawEscapes).result
        } catch {
            if peek() == nil { throw Failure(message: missing) }
            throw error
        }
    }

    /// `${name/pattern/replacement}`; `${name//pattern/replacement}` replaces every match.
    private mutating func replace(_ name: String) throws -> String {
        let replaceAll = peek() == "/"
        if replaceAll { position += 1 }
        let pattern = try processStop("/", rawEscapes: true, missing: "syntax error: missing '/' in ${}")
        let replacement = try processStop("}", rawEscapes: true, missing: "syntax error: missing '}'")
        let value = Array((env[name] ?? "").unicodeScalars)
        let glob = try ShellPattern(pattern, greedy: true)
        func text(_ range: Range<Int>) -> String { String(String.UnicodeScalarView(value[range])) }
        guard replaceAll else {
            guard let match = glob.firstMatch(in: value, from: 0, anchored: false) else { return text(0..<value.count) }
            return text(0..<match.lowerBound) + replacement + text(match.upperBound..<value.count)
        }
        // Go's `ReplaceAllString`: an empty match right after a match is not replaced,
        // and `$0` in the replacement expands to the match.
        var result = ""
        var lastMatchEnd = 0
        var searchPos = 0
        while searchPos <= value.count, let match = glob.firstMatch(in: value, from: searchPos, anchored: false) {
            result += text(lastMatchEnd..<match.lowerBound)
            if match.upperBound > lastMatchEnd || match.lowerBound == 0 {
                result += Self.expand(replacement, match: text(match))
            }
            lastMatchEnd = match.upperBound
            // Advance by at least one character.
            searchPos = max(searchPos + 1, match.upperBound)
        }
        return result + text(lastMatchEnd..<value.count)
    }

    /// Go's `Regexp.Expand` for a pattern without groups: `$$` is `$`, `$0` and `${0}`
    /// the match, any other `$name` or `${name}` empty, and a malformed `$` literal.
    private static func expand(_ template: String, match: String) -> String {
        var result = ""
        var rest = template.unicodeScalars[...]
        while let dollar = rest.firstIndex(of: "$") {
            result.unicodeScalars.append(contentsOf: rest[..<dollar])
            rest = rest[rest.index(after: dollar)...]
            if rest.first == "$" {
                result += "$"
                rest.removeFirst()
                continue
            }
            var name = rest
            let brace = name.first == "{"
            if brace { name.removeFirst() }
            let end = name.firstIndex { !(isLetter($0) || isDigit($0) || $0 == "_") } ?? name.endIndex
            guard end != name.startIndex, !brace || (end != name.endIndex && name[end] == "}") else {
                result += "$"
                continue
            }
            if String(name[..<end]) == "0" { result += match }
            rest = name[(brace ? name.index(after: end) : end)...]
        }
        result.unicodeScalars.append(contentsOf: rest)
        return result
    }

    private static func trimPrefix(_ pattern: String, from value: String, greedy: Bool) throws -> String {
        let scalars = Array(value.unicodeScalars)
        guard let match = try ShellPattern(pattern, greedy: greedy).firstMatch(in: scalars, from: 0, anchored: true) else {
            return value
        }
        return String(String.UnicodeScalarView(scalars[match.upperBound...]))
    }

    /// The match is leftmost only, so the pattern and value are reversed.
    private static func trimSuffix(_ pattern: String, from value: String, greedy: Bool) throws -> String {
        reversed(try trimPrefix(reversedPattern(pattern), from: reversed(value), greedy: greedy))
    }

    /// `pattern` reversed, an escape kept before the character it escapes.
    static func reversedPattern(_ pattern: String) -> String {
        let scalars = Array(pattern.unicodeScalars)
        var out = scalars
        let last = scalars.count - 1
        var index = 0
        while index <= last {
            if scalars[index] == Self.escape, index != last {
                out[last - index - 1] = scalars[index]
                out[last - index] = scalars[index + 1]
                index += 2
            } else {
                out[last - index] = scalars[index]
                index += 1
            }
        }
        return String(String.UnicodeScalarView(out))
    }

    static func reversed(_ string: String) -> String {
        String(String.UnicodeScalarView(string.unicodeScalars.reversed()))
    }

    /// A name of letters, digits and `_`; digits alone or one special parameter (`$@`, `$1`).
    private mutating func processName() -> String {
        var name = ""
        while let scalar = peek() {
            if name.isEmpty, Self.isDigit(scalar) {
                while let digit = peek(), Self.isDigit(digit) {
                    name.unicodeScalars.append(digit)
                    position += 1
                }
                return name
            }
            if name.isEmpty, "@*#?-$!0".unicodeScalars.contains(scalar) {
                position += 1
                return String(scalar)
            }
            guard Self.isLetter(scalar) || Self.isDigit(scalar) || scalar == "_" else { break }
            name.unicodeScalars.append(scalar)
            position += 1
        }
        return name
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .decimalNumber
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }
}

/// buildkit's `convertShellPatternToRegex`, matched as Go's RE2 matches the regex:
/// leftmost-first, by a Pike VM in O(value × pattern) time, without backtracking.
/// `?` is one character, `*` the shortest or, `greedy`, the longest string; neither
/// matches a newline, as Go's `.`. `\` escapes `*`, `?` and `\`, and is dropped before
/// `}` and `/`. Bracket expressions are not supported.
struct ShellPattern {
    private enum Token: Equatable {
        case literal(Unicode.Scalar)
        case any
        case star
    }
    private let tokens: [Token]
    private let greedy: Bool

    init(_ pattern: String, greedy: Bool) throws {
        var tokens: [Token] = []
        let scalars = Array(pattern.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let token = scalars[index]
            index += 1
            switch token {
            // A run of `*` matches what one does, with the same shortest and longest ends;
            // as one token, it does not deepen `add`'s recursion.
            case "*" where tokens.last != .star: tokens.append(.star)
            case "*": continue
            case "?": tokens.append(.any)
            case "\\":
                if index < scalars.count, scalars[index] == "}" || scalars[index] == "/" { continue }
                guard index < scalars.count, "*?\\".unicodeScalars.contains(scalars[index]) else {
                    let escaped = index < scalars.count ? String(scalars[index]) : "\u{FFFD}"
                    throw ShellWordLexer.Failure(
                        message: "invalid pattern (\(pattern)) in substitution: invalid escape '\\\(escaped)'")
                }
                tokens.append(.literal(scalars[index]))
                index += 1
            default: tokens.append(.literal(token))
            }
        }
        self.tokens = tokens
        self.greedy = greedy
    }

    /// The leftmost-first match in `value` at or after `from`; `anchored`, only at `from`.
    func firstMatch(in value: [Unicode.Scalar], from: Int, anchored: Bool) -> Range<Int>? {
        // Threads in priority order: the token each is at and where its match starts.
        typealias Thread = (pc: Int, start: Int)
        var current: [Thread] = []
        var next: [Thread] = []
        // The generation that last added each pc, so a pc is added once per position.
        var added = [Int](repeating: -1, count: tokens.count + 1)
        var generation = 0
        func add(_ list: inout [Thread], _ pc: Int, _ start: Int) {
            guard added[pc] != generation else { return }
            added[pc] = generation
            guard pc < tokens.count, tokens[pc] == .star else { return list.append((pc, start)) }
            // A greedy `*` prefers one more character; a lazy one prefers the rest of the pattern.
            if greedy {
                list.append((pc, start))
                add(&list, pc + 1, start)
            } else {
                add(&list, pc + 1, start)
                list.append((pc, start))
            }
        }
        var matched: Range<Int>?
        var position = from
        add(&current, 0, from)
        while !current.isEmpty {
            generation += 1
            next.removeAll(keepingCapacity: true)
            let scalar = position < value.count ? value[position] : nil
            for thread in current {
                guard thread.pc < tokens.count else {
                    // Threads after a match have lower priority: drop them.
                    matched = thread.start..<position
                    break
                }
                guard let scalar else { continue }
                switch tokens[thread.pc] {
                case .literal(let literal) where literal == scalar: add(&next, thread.pc + 1, thread.start)
                case .any where scalar != "\n": add(&next, thread.pc + 1, thread.start)
                case .star where scalar != "\n": add(&next, thread.pc, thread.start)
                default: break
                }
            }
            guard position < value.count else { break }
            position += 1
            // Until a match is found, a match may start at each position, after all others.
            if matched == nil, !anchored { add(&next, 0, position) }
            swap(&current, &next)
        }
        return matched
    }
}
