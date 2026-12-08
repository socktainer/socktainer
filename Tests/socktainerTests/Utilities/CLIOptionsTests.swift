import ArgumentParser
import Testing

@testable import socktainer

@Suite("CLI options: compatibility flags")
struct CLIOptionsCompatibilityTests {

    @Test("by default the startup check runs and the server starts")
    func defaultsRunStartupCheckAndServe() throws {
        let options = try CLIOptions.parse([])
        #expect(options.checkCompatibility)
        #expect(!options.checkCompatibilityOnly)
    }

    @Test("--check-compatibility keeps its startup-check meaning and does not select check-only mode")
    func explicitCheckCompatibilityStillServes() throws {
        let options = try CLIOptions.parse(["--check-compatibility"])
        #expect(options.checkCompatibility)
        #expect(!options.checkCompatibilityOnly)
    }

    @Test("--no-check-compatibility skips the startup check")
    func noCheckCompatibilitySkipsCheck() throws {
        let options = try CLIOptions.parse(["--no-check-compatibility"])
        #expect(!options.checkCompatibility)
        #expect(!options.checkCompatibilityOnly)
    }

    @Test("--check-compatibility-only selects check-only mode")
    func checkCompatibilityOnly() throws {
        let options = try CLIOptions.parse(["--check-compatibility-only"])
        #expect(options.checkCompatibilityOnly)
    }

    @Test("--check-compatibility-only cannot be combined with --no-check-compatibility")
    func checkOnlyConflictsWithNoCheck() {
        #expect(throws: (any Error).self) {
            try CLIOptions.parse(["--check-compatibility-only", "--no-check-compatibility"])
        }
    }

    @Test("help text no longer claims the startup flag exits")
    func helpTextIsAccurate() {
        let help = CLIOptions.helpMessage()
        #expect(help.contains("--check-compatibility-only"))
        #expect(help.contains("at startup"))
        #expect(!help.contains("Check Apple Container compatibility and exit"))
    }
}
