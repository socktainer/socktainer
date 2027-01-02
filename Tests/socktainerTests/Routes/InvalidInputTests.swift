import Testing
import Vapor

@testable import socktainer

/// Invalid input is refused with 400 instead of being accepted (issue #628).
struct InvalidInputTests {
    private func status(_ body: () throws -> Void) -> HTTPResponseStatus? {
        do {
            try body()
            return nil
        } catch let abort as Abort {
            return abort.status
        } catch {
            return .internalServerError
        }
    }

    // MARK: - wait condition

    @Test func waitConditionDefaultsWhenAbsentOrEmpty() throws {
        #expect(try ContainerWaitCondition.parse(nil) == .notRunning)
        #expect(try ContainerWaitCondition.parse("") == .notRunning)
    }

    @Test(arguments: ["not-running", "next-exit", "removed", "healthy"])
    func knownWaitConditions(value: String) throws {
        #expect(try ContainerWaitCondition.parse(value).rawValue == value)
    }

    @Test func unknownWaitConditionIsABadRequest() {
        #expect(status { _ = try ContainerWaitCondition.parse("tck-bogus") } == .badRequest)
        #expect(throws: Abort.self) { try ContainerWaitCondition.parse("Removed") }
    }

    // MARK: - build parameters

    @Test func buildArgsAreParsed() throws {
        #expect(try BuildRoute.validatedBuildQueryParam(#"{"A":"1"}"#, what: "build args") == ["A=1"])
        #expect(try BuildRoute.validatedBuildQueryParam(nil, what: "build args").isEmpty)
        #expect(try BuildRoute.validatedBuildQueryParam("", what: "build args").isEmpty)
        // A null value (an argument taken from the environment) is left out, not refused.
        #expect(try BuildRoute.validatedBuildQueryParam(#"{"A":"1","B":null}"#, what: "build args") == ["A=1"])
    }

    @Test(arguments: ["{not json", "[1,2]", #"{"A":1}"#, "plain"])
    func malformedBuildArgsAreABadRequest(value: String) {
        #expect(status { _ = try BuildRoute.validatedBuildQueryParam(value, what: "build args") } == .badRequest)
    }

    // MARK: - detach keys

    @Test(arguments: ["ctrl-p,ctrl-q", "ctrl-c", "a", "a,b", "ctrl-@", "ctrl-[", "ctrl-_", "ctrl-a,x"])
    func validDetachKeys(keys: String) {
        #expect(status { try ContainerAttachRoute.validate(detachKeys: keys) } == nil)
    }

    @Test(arguments: ["ctrl-,,", "ctrl-", "ctrl-pp", "ctrl-1", "ab", "a,,b", "shift-a"])
    func invalidDetachKeysAreABadRequest(keys: String) {
        #expect(status { try ContainerAttachRoute.validate(detachKeys: keys) } == .badRequest)
    }

    @Test func noDetachKeysMeansTheDefault() {
        #expect(status { try ContainerAttachRoute.validate(detachKeys: nil) } == nil)
        #expect(status { try ContainerAttachRoute.validate(detachKeys: "") } == nil)
    }
}
