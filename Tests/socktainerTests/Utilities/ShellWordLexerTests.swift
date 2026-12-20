import Foundation
import Testing

@testable import socktainer

/// Mirrors buildkit v0.25.2 `frontend/dockerfile/shell/lex_test.go`.
@Suite("ShellWordLexer — pattern substitution")
struct ShellWordLexerTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let input: String
        let env: [String]
        let expected: String
        var testDescription: String { input }
    }

    // TestProcessWithMatches
    @Test(
        "#, ##, %, %%, / and // expand like buildkit",
        arguments: [
            Case(input: #"${FOO#()[]{\}^$.\*\?|\\}"#, env: [#"FOO=()[]{}^$.*?|\x"#], expected: "x"),
            Case(input: #"${FOO%%\**}"#, env: ["FOO=xx**"], expected: "xx"),
            Case(input: "${FOO#*x*y}", env: ["FOO=xxyy"], expected: "y"),
            Case(input: "${FOO#*}", env: ["FOO=xxyy"], expected: "xxyy"),
            Case(input: "${FOO#$BAR}", env: ["FOO=xxyy", "BAR=x"], expected: "xyy"),
            Case(input: "${FOO#$BAR}", env: ["FOO=xxyy", "BAR="], expected: "xxyy"),
            Case(input: "${FOO#}", env: ["FOO=xxyy"], expected: "xxyy"),
            Case(input: "${FOO##*x}", env: ["FOO=xxyy"], expected: "yy"),
            Case(input: "${FOO##}", env: ["FOO=xxyy"], expected: "xxyy"),
            Case(input: #"${FOO#?\?}"#, env: ["FOO=???y"], expected: "?y"),
            Case(input: "${ABC:-.}${FOO%x}${ABC:-.}", env: ["FOO=xxyy"], expected: ".xxyy."),
            Case(input: #"${FOO%%\**\*}"#, env: ["FOO=a***yy*"], expected: "a"),
            Case(input: "${FOO%}", env: ["FOO=xxyy"], expected: "xxyy"),
            Case(input: "${FOO%%$BAR}", env: ["FOO=xxyy", "BAR="], expected: "xxyy"),
            Case(
                input: "${FOO/$NEEDLE/.} - ${FOO//$NEEDLE/.}", env: ["FOO=/foo*/*/*.txt", #"NEEDLE=\*/"#],
                expected: "/foo.*/*.txt - /foo..*.txt"),
            Case(
                input: "${FOO/$NEEDLE/} - ${FOO//$NEEDLE/}", env: ["FOO=/tmp/tmp/bar.txt", "NEEDLE=/tmp"],
                expected: "/tmp/bar.txt - /bar.txt"),
            Case(
                input: "${FOO/$NEEDLE/$REPLACEMENT} - ${FOO//$NEEDLE/$REPLACEMENT}",
                env: ["FOO=/a/foo/b/c.txt", "NEEDLE=/?/", "REPLACEMENT=/"], expected: "/foo/b/c.txt - /foo/c.txt"),
            Case(
                input: "${FOO/$NEEDLE/$REPLACEMENT}",
                env: ["FOO=http://google.de", "NEEDLE=http://", "REPLACEMENT=https://"], expected: "https://google.de"),
            Case(input: #"${FOO//\//\/}"#, env: ["FOO=/tmp/foo.txt"], expected: #"\/tmp\/foo.txt"#),
            Case(input: "${FOO/$BAR/ww}", env: ["FOO=xxyy", "BAR="], expected: "wwxxyy"),
            Case(input: "${FOO///}", env: ["FOO=xxyy"], expected: "xxyy"),
            Case(input: "${FOO///}", env: [], expected: ""),
        ])
    func expands(_ c: Case) throws {
        #expect(try ShellWordLexer.processWord(c.input, env: c.env) == c.expected)
    }

    @Test(
        "a modifier that buildkit rejects is rejected",
        arguments: ["${FOO:#}", "${FOO:##}", "${FOO:%}", "${FOO:%%}", "${FOO//ww}", "${FOO//}", "${FOO:/a/b}"])
    func rejects(input: String) {
        #expect(throws: ShellWordLexer.Failure.self) { try ShellWordLexer.processWord(input, env: ["FOO=xxyy"]) }
    }

    @Test("a missing second / is reported as buildkit reports it")
    func missingSlash() {
        #expect(throws: ShellWordLexer.Failure.self) {
            do {
                _ = try ShellWordLexer.processWord("${FOO//ww}", env: [])
            } catch let failure as ShellWordLexer.Failure {
                #expect(failure.message == "syntax error: missing '/' in ${}")
                throw failure
            }
        }
    }

    // TestConvertShellPatternToRegex, through `${V#$P}` so the pattern reaches it unchanged.
    @Test(
        "shell patterns convert like buildkit's: wildcards, escapes and regex characters",
        arguments: [
            Case(input: "${V##$P}", env: ["V=abc", "P=*"], expected: ""),
            Case(input: "${V#$P}", env: ["V=abc", "P=?"], expected: "bc"),
            Case(input: "${V#$P}", env: ["V=*a", #"P=\*"#], expected: "a"),
            Case(input: "${V#$P}", env: [#"V=(()[]{}^$.*?|\rest"#, #"P=(()[]{\}^$.\*\?|\\"#], expected: "rest"),
        ])
    func patterns(_ c: Case) throws {
        #expect(try ShellWordLexer.processWord(c.input, env: c.env) == c.expected)
    }

    @Test("an invalid escape in a pattern is rejected", arguments: [#"\"#, #"\x"#, #"\\\"#])
    func invalidEscape(pattern: String) {
        #expect(throws: ShellWordLexer.Failure.self) {
            do {
                _ = try ShellWordLexer.processWord("${V#$P}", env: ["V=abc", "P=\(pattern)"])
            } catch let failure as ShellWordLexer.Failure {
                #expect(failure.message.hasPrefix("invalid pattern (\(pattern)) in substitution: invalid escape"))
                throw failure
            }
        }
    }

    // TestReverseString, TestReversePattern
    @Test("strings reverse by scalar, patterns keep each escape before its character")
    func reverse() {
        #expect(ShellWordLexer.reversed("54321") == "12345")
        #expect(ShellWordLexer.reversed("🖖🚀👽") == "👽🚀🖖")
        #expect(ShellWordLexer.reversedPattern(#"a\*c"#) == #"c\*a"#)
        #expect(ShellWordLexer.reversedPattern(#"\\\ab"#) == #"b\a\\"#)
        #expect(ShellWordLexer.reversedPattern(#"ab\"#) == #"\ba"#)
        #expect(ShellWordLexer.reversedPattern(#"👽\🚀🖖"#) == #"🖖\🚀👽"#)
        #expect(ShellWordLexer.reversedPattern(#"\\b"#) == #"b\\"#)
    }

    @Test("% matches by scalar, a combining mark included, as Go's runes")
    func suffixByScalar() throws {
        #expect(try ShellWordLexer.processWord("${V%🚀*}", env: ["V=a🚀b🚀c"]) == "a🚀b")
        #expect(try ShellWordLexer.processWord("${V%%🚀*}", env: ["V=a🚀b🚀c"]) == "a")
        #expect(try ShellWordLexer.processWord("${V%?x}", env: ["V=e\u{301}x"]) == "e")
    }

    @Test("? and * match any character but a newline, as Go's .")
    func wildcardNewline() throws {
        #expect(try ShellWordLexer.processWord("${V#?}", env: ["V=\nab"]) == "\nab")
        #expect(try ShellWordLexer.processWord("${V#?}", env: ["V=\rab"]) == "ab")
    }

    @Test("// replaces like Go's ReplaceAllString: $0 is the match, an empty match after a match is skipped")
    func replaceAllLikeGo() throws {
        #expect(try ShellWordLexer.processWord("${V//b/$R}", env: ["V=abc", "R=<$0$$${0}$x$>"]) == "a<b$b$>c")
        #expect(try ShellWordLexer.processWord("${V/b/$R}", env: ["V=abc", "R=<$0$$>"]) == "a<$0$$>c")
        #expect(try ShellWordLexer.processWord("${V//*/x}", env: ["V=abc"]) == "x")
        #expect(try ShellWordLexer.processWord("${V///-}", env: ["V=ab"]) == "-a-b-")
    }

    @Test(
        "a pattern with many wildcards on a long value matches in polynomial time, as Go's RE2",
        .timeLimit(.minutes(1)),
        arguments: ["${V##*a*a*a*a*a*b}", "${V#*a*a*a*a*a*b}", "${V%%*a*a*a*a*a*b}", "${V//*a*a*a*a*a*b/x}"])
    func pathologicalPattern(input: String) throws {
        let value = String(repeating: "a", count: 2_000)
        let start = ContinuousClock.now
        #expect(try ShellWordLexer.processWord(input, env: ["V=\(value)"]) == value)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("// on a long value scans it in polynomial time", .timeLimit(.minutes(1)))
    func replaceAllLongValue() throws {
        let value = String(repeating: "ab", count: 10_000)
        let start = ContinuousClock.now
        #expect(try ShellWordLexer.processWord("${V//a*a*c/x}", env: ["V=\(value)"]) == value)
        #expect(try ShellWordLexer.processWord("${V//b?b/x}", env: ["V=\(value)"]).count == 10_000)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test(
        "a long run of * matches as one *, written out or from a variable, on a cooperative thread",
        arguments: [
            ("##", ""), ("#", "abc"), ("%", "abc"), ("%%", ""),
        ])
    func longStarRun(modifier: String, expected: String) async throws {
        let stars = String(repeating: "*", count: 200_000)
        try await Task.detached { () throws in
            #expect(try ShellWordLexer.processWord("${V\(modifier)\(stars)}", env: ["V=abc"]) == expected)
            #expect(try ShellWordLexer.processWord("${V\(modifier)$P}", env: ["V=abc", "P=\(stars)"]) == expected)
        }.value
    }

    @Test("a long run of * in // matches as one *, and an escape error after it is still reported")
    func longStarRunReplace() async throws {
        let stars = String(repeating: "*", count: 200_000)
        try await Task.detached { () throws in
            #expect(try ShellWordLexer.processWord("${V//\(stars)/x}", env: ["V=abc"]) == "x")
            #expect(try ShellWordLexer.processWord("${V//$P/x}", env: ["V=abc", "P=\(stars)"]) == "x")
            #expect(throws: ShellWordLexer.Failure.self) {
                do {
                    _ = try ShellWordLexer.processWord("${V#$P}", env: ["V=abc", "P=\(stars)\\x"])
                } catch let failure as ShellWordLexer.Failure {
                    #expect(failure.message.hasSuffix("invalid escape '\\x'"))
                    throw failure
                }
            }
        }.value
    }

    @Test("${…} nesting is limited, so a long word cannot overflow a concurrency thread's stack")
    func nestingLimit() async throws {
        func nested(_ depth: Int, quoted: Bool) -> String {
            let open = quoted ? "\"${V:-" : "${V:-"
            let close = quoted ? "}\"" : "}"
            return String(repeating: open, count: depth) + "x" + String(repeating: close, count: depth)
        }
        try await Task.detached { () throws in
            for quoted in [false, true] {
                #expect(try ShellWordLexer.processWord(nested(ShellWordLexer.maxDepth, quoted: quoted), env: []) == "x")
                for depth in [ShellWordLexer.maxDepth + 1, 1_000, 100_000] {
                    #expect(throws: ShellWordLexer.Failure.self) {
                        try ShellWordLexer.processWord(nested(depth, quoted: quoted), env: [])
                    }
                }
            }
        }.value
    }
}
