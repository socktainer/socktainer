import Foundation
import Testing

@testable import socktainer

@Suite("DockerfileChangeApplier — docker import --change")
struct DockerfileChangeApplierTests {

    @Test("CMD in JSON exec form is applied as-is")
    func cmdExecForm() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["CMD [\"/app\", \"serve\"]"], to: &config)
        #expect(config.cmd == ["/app", "serve"])
    }

    @Test("CMD in shell form is wrapped as /bin/sh -c")
    func cmdShellForm() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["CMD /app serve"], to: &config)
        #expect(config.cmd == ["/bin/sh", "-c", "/app serve"])
    }

    @Test("ENTRYPOINT in JSON exec form is applied as-is")
    func entrypointExecForm() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENTRYPOINT [\"/app\"]"], to: &config)
        #expect(config.entrypoint == ["/app"])
    }

    @Test("multiple ENV pairs on one line are all applied")
    func envMultiplePairs() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV FOO=bar BAZ=qux"], to: &config)
        #expect(config.env == ["FOO=bar", "BAZ=qux"])
    }

    @Test("the legacy ENV KEY VALUE form is applied")
    func envLegacyForm() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV FOO bar"], to: &config)
        #expect(config.env == ["FOO=bar"])
    }

    @Test("a repeated ENV key overwrites in place rather than duplicating")
    func envOverwritesInPlace() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV FOO=bar", "ENV FOO=baz"], to: &config)
        #expect(config.env == ["FOO=baz"])
    }

    @Test("the legacy ENV KEY VALUE form takes the whole remainder verbatim, even if it contains '='")
    func envLegacyFormTakesWholeRemainder() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV FOO bar=1 baz=2"], to: &config)
        #expect(config.env == ["FOO=bar=1 baz=2"])
    }

    @Test("the legacy ENV form preserves internal whitespace in the value")
    func envLegacyFormPreservesInternalWhitespace() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV NAME   spaced   out"], to: &config)
        #expect(config.env == ["NAME=spaced   out"])
    }

    @Test("a backslash-escaped space in a modern ENV pair is kept literal, not a token separator")
    func envBackslashEscapedSpace() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV DESC=hello\\ world"], to: &config)
        #expect(config.env == ["DESC=hello world"])
    }

    @Test("a backslash-escaped quote inside a quoted ENV value is kept literal")
    func envBackslashEscapedQuote() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV ESCAPED=\"a\\\"b\""], to: &config)
        #expect(config.env == ["ESCAPED=a\"b"])
    }

    @Test("ENV with only a key and no value is rejected")
    func envSingleTokenIsRejected() throws {
        var config = SynthesizedImageConfig()
        #expect(throws: DockerfileChangeError.self) {
            try DockerfileChangeApplier.apply(["ENV JUSTONE"], to: &config)
        }
    }

    @Test("an empty quoted ENV value clears to an empty string, not a parse error")
    func envEmptyQuotedValue() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV FOO=\"\""], to: &config)
        #expect(config.env == ["FOO="])
    }

    @Test("ENV with a blank name in KEY=VALUE form is rejected, matching moby's 'ENV names can not be blank'")
    func envBlankNameIsRejected() throws {
        var config = SynthesizedImageConfig()
        #expect(throws: DockerfileChangeError.self) {
            try DockerfileChangeApplier.apply(["ENV =value"], to: &config)
        }
    }

    @Test("ENV with a blank quoted name in the legacy KEY VALUE form is accepted, unlike KEY=VALUE form")
    func envBlankNameInLegacyFormIsAccepted() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV \"\" value"], to: &config)
        #expect(config.env == ["=value"])
    }

    @Test("an unterminated quote is rejected, matching moby's 'unexpected end of statement'")
    func envUnterminatedQuoteIsRejected() throws {
        var config = SynthesizedImageConfig()
        #expect(throws: DockerfileChangeError.self) {
            try DockerfileChangeApplier.apply(["ENV FOO=\"bar"], to: &config)
        }
    }

    @Test("a trailing unconsumed backslash is silently dropped, not rejected")
    func envTrailingBackslashIsDropped() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV FOO=bar\\"], to: &config)
        #expect(config.env == ["FOO=bar"])
    }

    @Test("the legacy LABEL KEY VALUE form takes the whole remainder verbatim")
    func labelLegacyFormTakesWholeRemainder() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["LABEL JUSTONE value with spaces"], to: &config)
        #expect(config.labels == ["JUSTONE": "value with spaces"])
    }

    @Test("LABEL with a quoted value containing spaces is parsed as one pair")
    func labelQuotedValue() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["LABEL description=\"two words\""], to: &config)
        #expect(config.labels == ["description": "two words"])
    }

    @Test("multiple LABEL pairs on one line are all applied")
    func labelMultiplePairs() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["LABEL a=1 b=2"], to: &config)
        #expect(config.labels == ["a": "1", "b": "2"])
    }

    @Test("EXPOSE without a protocol defaults to tcp")
    func exposeDefaultsToTcp() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["EXPOSE 8080"], to: &config)
        #expect(config.exposedPorts == ["8080/tcp"])
    }

    @Test("EXPOSE with an explicit protocol is kept as given")
    func exposeExplicitProtocol() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["EXPOSE 53/udp"], to: &config)
        #expect(config.exposedPorts == ["53/udp"])
    }

    @Test("EXPOSE accepts multiple ports on one line")
    func exposeMultiplePorts() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["EXPOSE 8080 53/udp"], to: &config)
        #expect(config.exposedPorts == ["8080/tcp", "53/udp"])
    }

    @Test("VOLUME in JSON array form is applied as-is")
    func volumeJSONForm() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["VOLUME [\"/data\"]"], to: &config)
        #expect(config.volumes == ["/data"])
    }

    @Test("VOLUME in shell form accepts multiple paths")
    func volumeShellForm() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["VOLUME /data /var/log"], to: &config)
        #expect(config.volumes == ["/data", "/var/log"])
    }

    @Test("USER sets the config's user")
    func userInstruction() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["USER app"], to: &config)
        #expect(config.user == "app")
    }

    @Test("one changes value may hold several instructions and continued lines, like moby")
    func multiLineChanges() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV A=1\nCMD [\"run\"]", "LABEL a=1 \\\n b=2"], to: &config)
        #expect(config.env == ["A=1"])
        #expect(config.cmd == ["run"])
        #expect(config.labels == ["a": "1", "b": "2"])
    }

    @Test("an escaped trailing backslash ends the line; spaces after a continuation are allowed, like buildkit")
    func continuationBackslash() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV A=one\\\\", "ENV B=two", "LABEL a=1 \\ \t\n b=2"], to: &config)
        #expect(config.env == ["A=one\\", "B=two"])
        #expect(config.labels == ["a": "1", "b": "2"])
    }

    @Test("a relative WORKDIR is joined to the current one, like moby")
    func relativeWorkdir() throws {
        var config = SynthesizedImageConfig()
        config.workingDir = "/app"
        try DockerfileChangeApplier.apply(["WORKDIR sub/../lib"], to: &config)
        #expect(config.workingDir == "/app/lib")
        var empty = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["WORKDIR sub"], to: &empty)
        #expect(empty.workingDir == "/sub")
    }

    @Test("ENTRYPOINT drops the Cmd unless a CMD came first, like moby")
    func entrypointDropsCmd() throws {
        var config = SynthesizedImageConfig()
        config.cmd = ["serve"]
        try DockerfileChangeApplier.apply(["ENTRYPOINT [\"/entry\"]"], to: &config)
        #expect(config.cmd == nil)
        try DockerfileChangeApplier.apply(["CMD [\"run\"]", "ENTRYPOINT [\"/entry\"]"], to: &config)
        #expect(config.cmd == ["run"])
    }

    @Test("WORKDIR sets the config's working directory")
    func workdirInstruction() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["WORKDIR /srv/app"], to: &config)
        #expect(config.workingDir == "/srv/app")
    }

    @Test("STOPSIGNAL sets the stop signal")
    func stopSignal() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["STOPSIGNAL SIGINT"], to: &config)
        #expect(config.stopSignal == "SIGINT")
        #expect(config.toDict()["StopSignal"] as? String == "SIGINT")
    }

    @Test("an invalid STOPSIGNAL is rejected")
    func invalidStopSignal() throws {
        var config = SynthesizedImageConfig()
        #expect(throws: DockerfileChangeError.self) {
            try DockerfileChangeApplier.apply(["STOPSIGNAL BOGUS"], to: &config)
        }
    }

    @Test("an instruction this endpoint does not support (e.g. ONBUILD) is rejected, not silently dropped")
    func unsupportedInstructionIsRejected() throws {
        var config = SynthesizedImageConfig()
        #expect(throws: DockerfileChangeError.self) {
            try DockerfileChangeApplier.apply(["ONBUILD RUN true"], to: &config)
        }
    }

    @Test("a genuinely invalid instruction (no value) is rejected")
    func missingValueIsRejected() throws {
        var config = SynthesizedImageConfig()
        #expect(throws: DockerfileChangeError.self) {
            try DockerfileChangeApplier.apply(["WORKDIR"], to: &config)
        }
    }

    @Test("an empty change entry is ignored")
    func emptyEntryIsIgnored() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["  "], to: &config)
        #expect(config.cmd == nil)
        #expect(config.env.isEmpty)
    }

    private func applied(_ changes: [String], env: [String]) throws -> SynthesizedImageConfig {
        var config = SynthesizedImageConfig()
        config.env = env
        try DockerfileChangeApplier.apply(changes, to: &config)
        return config
    }

    @Test("a commit's ENV extends a variable from the container's env, like moby")
    func envExtendsPath() throws {
        let config = try applied(["ENV PATH=/opt/bin:$PATH"], env: ["PATH=/usr/bin:/bin"])
        #expect(config.env == ["PATH=/opt/bin:/usr/bin:/bin"])
    }

    @Test("${VAR:-word}, ${VAR-word}, ${VAR:+word} and ${VAR+word} follow the shell's set and null rules")
    func defaultAndAlternative() throws {
        let config = try applied(
            ["ENV A=${UNSET:-x} B=${EMPTY:-y} C=${EMPTY-z} D=${SET:+alt} E=${UNSET:+alt} F=${EMPTY+alt} G=${SET}"],
            env: ["EMPTY=", "SET=v"])
        #expect(config.env == ["EMPTY=", "SET=v", "A=x", "B=y", "C=", "D=alt", "E=", "F=alt", "G=v"])
    }

    @Test("pattern modifiers #, % and / expand, like buildkit")
    func patternModifiers() throws {
        let config = try applied([#"ENV STEM=${BASE%.txt} EXT=${BASE##*.} DOC=${BASE/foo/doc}"#], env: ["BASE=foo.txt"])
        #expect(config.env == ["BASE=foo.txt", "STEM=foo", "EXT=txt", "DOC=doc.txt"])
    }

    @Test("an escaped dollar stays literal, outside and inside double quotes")
    func escapedDollar() throws {
        let config = try applied(["ENV A=\\$PATH B=\"\\$PATH\" C=\"$PATH\""], env: ["PATH=/bin"])
        #expect(config.env == ["PATH=/bin", "A=$PATH", "B=$PATH", "C=/bin"])
    }

    @Test("single quotes keep their text literal, backslashes included")
    func singleQuotesBlockExpansion() throws {
        let config = try applied(["ENV A='$PATH ${X:-y} \\n'"], env: ["PATH=/bin"])
        #expect(config.env == ["PATH=/bin", "A=$PATH ${X:-y} \\n"])
    }

    @Test("ENV pairs on one line see the env from before it, not each other")
    func envPairsSeePreviousEnv() throws {
        let config = try applied(["ENV A=2 B=$A", "ENV C=$A"], env: ["A=1"])
        #expect(config.env == ["A=2", "B=1", "C=2"])
    }

    @Test("the legacy ENV form expands its whole value")
    func legacyEnvExpands() throws {
        let config = try applied(["ENV GREETING hello  $NAME"], env: ["NAME=you"])
        #expect(config.env == ["NAME=you", "GREETING=hello  you"])
    }

    @Test("WORKDIR, USER, LABEL, VOLUME, EXPOSE and STOPSIGNAL expand variables")
    func otherInstructionsExpand() throws {
        let config = try applied(
            [
                "WORKDIR $HOME/app", "USER ${APP_USER:-nobody}", "LABEL version=$VERSION", "VOLUME $DATA /logs",
                "EXPOSE $PORTS 9000/udp", "STOPSIGNAL $SIG",
            ],
            env: ["HOME=/root", "VERSION=1.2", "DATA=/data", "PORTS=80 443", "SIG=SIGINT"])
        #expect(config.workingDir == "/root/app")
        #expect(config.user == "nobody")
        #expect(config.labels == ["version": "1.2"])
        #expect(config.volumes == ["/data", "/logs"])
        #expect(config.exposedPorts == ["80/tcp", "443/tcp", "9000/udp"])
        #expect(config.stopSignal == "SIGINT")
    }

    @Test("VOLUME in JSON form expands its paths too")
    func volumeJSONExpands() throws {
        let config = try applied(["VOLUME [\"$DATA\", \"/logs\"]"], env: ["DATA=/data"])
        #expect(config.volumes == ["/data", "/logs"])
    }

    @Test("CMD and ENTRYPOINT are not expanded, in either form")
    func cmdAndEntrypointKeepVariables() throws {
        let exec = try applied(["ENTRYPOINT [\"echo\", \"$PATH\"]", "CMD [\"$HOME\"]"], env: ["PATH=/bin", "HOME=/root"])
        #expect(exec.entrypoint == ["echo", "$PATH"])
        #expect(exec.cmd == ["$HOME"])
        let shell = try applied(["CMD echo $PATH"], env: ["PATH=/bin"])
        #expect(shell.cmd == ["/bin/sh", "-c", "echo $PATH"])
    }

    @Test("an import expands against an empty env")
    func importExpandsAgainstEmptyEnv() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV PATH=$PATH:/opt/bin HOME=${HOME:-/root}"], to: &config)
        #expect(config.env == ["PATH=:/opt/bin", "HOME=/root"])
    }

    @Test("a bad substitution is rejected, as moby rejects it", arguments: ["ENV A=${B", "ENV A=${}", "ENV A=${B?}", "ENV A=${B:?gone}", "ENV A=${B.c}"])
    func badSubstitutionIsRejected(change: String) throws {
        var config = SynthesizedImageConfig()
        #expect(throws: DockerfileChangeError.self) {
            try DockerfileChangeApplier.apply([change], to: &config)
        }
    }

    @Test(
        "CRLF line ends split instructions and are dropped, like moby",
        arguments: [
            ["ENV A=1\r\nCMD x"], ["ENV A=1\r", "CMD x"], ["ENV A=1\r\r\nCMD x\r"],
        ])
    func crlfLineEnds(changes: [String]) throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(changes, to: &config)
        #expect(config.env == ["A=1"])
        #expect(config.cmd == ["/bin/sh", "-c", "x"])
    }

    @Test("a backslash before a CR still continues the line")
    func continuationBeforeCR() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(["ENV A=1 \\\r", "B=2"], to: &config)
        #expect(config.env == ["A=1", "B=2"])
    }

    @Test(
        "blank lines inside a continuation are skipped, like buildkit",
        arguments: [
            ["ENV A=1 \\", "", "  \t", "B=2"], ["ENV A=1 \\\n\n   \nB=2"],
        ])
    func blankContinuationLines(changes: [String]) throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(changes, to: &config)
        #expect(config.env == ["A=1", "B=2"])
    }

    @Test("comment lines are dropped, at top level and inside a continuation, like buildkit")
    func commentLines() throws {
        var config = SynthesizedImageConfig()
        try DockerfileChangeApplier.apply(
            ["# a comment \\", "  # indented", "ENV A=1 \\", "# inside", "  # indented inside", "B=2"], to: &config)
        #expect(config.env == ["A=1", "B=2"])
        // Only a whole line is a comment: buildkit rejects `#` as an ENV word.
        #expect(throws: DockerfileChangeError.self) {
            try DockerfileChangeApplier.apply(["ENV C=3 # not a comment"], to: &config)
        }
    }
}
