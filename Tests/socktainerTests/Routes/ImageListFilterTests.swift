import Foundation
import Logging
import Testing
import Vapor

@testable import socktainer

/// GET /images/json must honor moby's `reference`, `dangling` and `label` filters.
/// `reference` matches repo tags in familiar form with path.Match globbing;
/// `dangling` selects images with no repo tags; `label` selects images carrying
/// a label (`key`) or a label value (`key=value`). Different keys AND together.
@Suite("ImageListRoute — reference, dangling and label filters")
struct ImageListFilterTests {

    // MARK: - dangling

    @Test("isDangling is true only for images with no repo tags")
    func danglingDetection() {
        #expect(ImageListFilter.isDangling(repoTags: []))
        #expect(ImageListFilter.isDangling(repoTags: ["<none>:<none>"]))
        #expect(!ImageListFilter.isDangling(repoTags: ["docker.io/library/alpine:latest"]))
    }

    @Test("The store's untagged@<digest> name (untagged build/load) is shown as dangling")
    func untaggedStoreReferenceIsDangling() {
        #expect(ImageListFilter.repoTags(for: "untagged@sha256:abc123") == [])
        #expect(ImageListFilter.repoTags(for: "") == [])
        #expect(ImageListFilter.isDangling(repoTags: ImageListFilter.repoTags(for: "untagged@sha256:abc123")))
        #expect(ImageListFilter.repoTags(for: "docker.io/library/alpine:latest") == ["docker.io/library/alpine:latest"])
        #expect(ImageListFilter.repoTags(for: "docker.io/library/alpine@sha256:abc123") == ["docker.io/library/alpine@sha256:abc123"])
    }

    // MARK: - reference familiar-form matching

    @Test("A bare name matches any tag of that repo, in familiar form")
    func bareNameMatchesFamiliar() {
        let tags = ["docker.io/library/alpine:latest"]
        #expect(ImageListFilter.referenceMatches(patterns: ["alpine"], repoTags: tags))
        #expect(ImageListFilter.referenceMatches(patterns: ["alpine:latest"], repoTags: tags))
    }

    @Test("A fully-qualified reference does not match (moby matches only familiar forms)")
    func fullyQualifiedDoesNotMatch() {
        let tags = ["docker.io/library/alpine:latest"]
        #expect(!ImageListFilter.referenceMatches(patterns: ["docker.io/library/alpine:latest"], repoTags: tags))
        #expect(!ImageListFilter.referenceMatches(patterns: ["docker.io/library/alpine"], repoTags: tags))
    }

    @Test("A user-namespaced image is matched by its familiar name")
    func userNamespaced() {
        let tags = ["docker.io/myuser/app:1"]
        #expect(ImageListFilter.referenceMatches(patterns: ["myuser/app"], repoTags: tags))
        #expect(ImageListFilter.referenceMatches(patterns: ["myuser/app:1"], repoTags: tags))
    }

    @Test("A tag glob matches only the intended tags")
    func tagGlob() {
        #expect(ImageListFilter.referenceMatches(patterns: ["alpine:3.*"], repoTags: ["docker.io/library/alpine:3.18"]))
        #expect(!ImageListFilter.referenceMatches(patterns: ["alpine:3.*"], repoTags: ["docker.io/library/alpine:latest"]))
    }

    @Test("A ? glob matches exactly one character, like path.Match")
    func questionMarkGlob() {
        #expect(ImageListFilter.referenceMatches(patterns: ["alp?ne"], repoTags: ["docker.io/library/alpine:latest"]))
        #expect(!ImageListFilter.referenceMatches(patterns: ["alp?ne"], repoTags: ["docker.io/library/alpne:latest"]), "? must match exactly one character, not zero")
        #expect(!ImageListFilter.referenceMatches(patterns: ["alp?ne"], repoTags: ["docker.io/library/alppine:latest"]), "? must match exactly one character, not two")
        #expect(ImageListFilter.referenceMatches(patterns: ["alpine:3.1?"], repoTags: ["docker.io/library/alpine:3.18"]))
    }

    @Test("A star does not cross the path separator, like path.Match")
    func starDoesNotCrossSlash() {
        // `*` matches a single-segment familiar name but not `user/app`.
        #expect(ImageListFilter.referenceMatches(patterns: ["*"], repoTags: ["docker.io/library/alpine:latest"]))
        #expect(!ImageListFilter.referenceMatches(patterns: ["*"], repoTags: ["docker.io/myuser/app:1"]))
        #expect(ImageListFilter.referenceMatches(patterns: ["*/*"], repoTags: ["docker.io/myuser/app:1"]))
    }

    @Test("A digest-pinned reference still matches by its familiar name")
    func digestPinnedMatchesByName() {
        let tags = ["docker.io/library/alpine@sha256:abc123"]
        #expect(ImageListFilter.referenceMatches(patterns: ["alpine"], repoTags: tags))
    }

    @Test("A non-matching reference excludes the image")
    func nonMatch() {
        #expect(!ImageListFilter.referenceMatches(patterns: ["nginx"], repoTags: ["docker.io/library/alpine:latest"]))
        #expect(!ImageListFilter.referenceMatches(patterns: ["alpine"], repoTags: []))
    }

    @Test("Multiple reference patterns OR together")
    func multipleReferencesOr() {
        let tags = ["docker.io/library/redis:7"]
        #expect(ImageListFilter.referenceMatches(patterns: ["nginx", "redis"], repoTags: tags))
    }

    // MARK: - applyFilters composition

    @Test("dangling=true keeps only untagged images", arguments: ["true", "1"])
    func applyDangling(value: String) throws {
        let tagged = Self.summary(repoTags: ["docker.io/library/alpine:latest"])
        let untagged = Self.summary(repoTags: [])
        let kept = try ImageListRoute.applyFilters([tagged, untagged], filters: ["dangling": [value]])
        #expect(kept.map(\.RepoTags) == [[]])
    }

    @Test("dangling=false keeps only tagged images", arguments: ["false", "0"])
    func applyDanglingFalse(value: String) throws {
        let tagged = Self.summary(repoTags: ["docker.io/library/alpine:latest"])
        let untagged = Self.summary(repoTags: [])
        let kept = try ImageListRoute.applyFilters([tagged, untagged], filters: ["dangling": [value]])
        #expect(kept.map(\.RepoTags) == [["docker.io/library/alpine:latest"]])
    }

    @Test(
        "An unrecognized-only or conflicting dangling value is a 400, like moby's GetBoolOrDefault",
        arguments: [["maybe"], ["true", "false"], []])
    func applyDanglingInvalid(values: [String]) {
        let images = [Self.summary(repoTags: [])]
        let error = #expect(throws: Abort.self) {
            try ImageListRoute.applyFilters(images, filters: ["dangling": values])
        }
        #expect(error?.status == .badRequest, "values: \(values)")
    }

    @Test("An unrecognized value alongside a recognized one does not invalidate the filter, like real Docker")
    func applyDanglingIgnoresExtraUnrecognizedValue() throws {
        // Verified live against real Docker: dangling=[true,maybe] behaves as
        // dangling=true — the unrecognized "maybe" is simply irrelevant once a
        // real true/false token is present, it does not 400 the request.
        let tagged = Self.summary(repoTags: ["docker.io/library/alpine:latest"])
        let untagged = Self.summary(repoTags: [])
        let kept = try ImageListRoute.applyFilters([tagged, untagged], filters: ["dangling": ["true", "maybe"]])
        #expect(kept.map(\.RepoTags) == [[]])
    }

    @Test("reference filters to matching images")
    func applyReference() throws {
        let alpine = Self.summary(repoTags: ["docker.io/library/alpine:latest"])
        let redis = Self.summary(repoTags: ["docker.io/library/redis:7"])
        let kept = try ImageListRoute.applyFilters([alpine, redis], filters: ["reference": ["alpine"]])
        #expect(kept.map(\.RepoTags) == [["docker.io/library/alpine:latest"]])
    }

    @Test("A present reference key with no values matches nothing, unlike an absent key")
    func applyReferenceEmptyMatchesNothing() throws {
        // {"reference":{}} and an all-false map both parse to an empty patterns
        // array, which must still be a real (if impossible-to-satisfy) filter —
        // verified live: real Docker returns no images for both.
        let alpine = Self.summary(repoTags: ["docker.io/library/alpine:latest"])
        let kept = try ImageListRoute.applyFilters([alpine], filters: ["reference": []])
        #expect(kept.isEmpty)
    }

    @Test("A boolean-map reference filter with false-only or mixed entries keeps only the true ones")
    func parseBooleanMapFalseAndMixedEntries() throws {
        let logger = Logger(label: "test")
        let falseOnly = try DockerImageFilterUtility.parseImageListFilters(
            filterParam: #"{"reference": {"alpine": false}}"#, logger: logger)
        #expect(falseOnly == ["reference": []], "an all-false map registers the key with zero values, not no filter")

        let mixed = try DockerImageFilterUtility.parseImageListFilters(
            filterParam: #"{"reference": {"alpine": true, "old": false}}"#, logger: logger)
        #expect(mixed == ["reference": ["alpine"]], "only the true-valued key survives")
    }

    @Test("reference and dangling AND together")
    func referenceAndDanglingAnd() throws {
        let alpine = Self.summary(repoTags: ["docker.io/library/alpine:latest"])
        let untagged = Self.summary(repoTags: [])
        // dangling=true excludes alpine, and reference=alpine excludes the untagged one → empty.
        let kept = try ImageListRoute.applyFilters([alpine, untagged], filters: ["dangling": ["true"], "reference": ["alpine"]])
        #expect(kept.isEmpty)
    }

    // MARK: - label

    @Test("label=key=value keeps only images with that label value")
    func applyLabelKeyValue() throws {
        let web = Self.summary(repoTags: ["web:latest"], labels: ["com.example.project": "a"])
        let other = Self.summary(repoTags: ["other:latest"], labels: ["com.example.project": "b"])
        let unlabeled = Self.summary(repoTags: ["alpine:latest"])
        let kept = try ImageListRoute.applyFilters([web, other, unlabeled], filters: ["label": ["com.example.project=a"]])
        #expect(kept.map(\.RepoTags) == [["web:latest"]])
    }

    @Test("label=key keeps images that have the label, whatever its value")
    func applyLabelKeyOnly() throws {
        let a = Self.summary(repoTags: ["a:latest"], labels: ["com.example.project": "a"])
        let empty = Self.summary(repoTags: ["e:latest"], labels: ["com.example.project": ""])
        let unlabeled = Self.summary(repoTags: ["alpine:latest"])
        let kept = try ImageListRoute.applyFilters([a, empty, unlabeled], filters: ["label": ["com.example.project"]])
        #expect(kept.map(\.RepoTags) == [["a:latest"], ["e:latest"]])
    }

    @Test("A label filter that matches no image returns nothing")
    func applyLabelNoMatch() throws {
        let labeled = Self.summary(repoTags: ["web:latest"], labels: ["com.example.project": "a"])
        let unlabeled = Self.summary(repoTags: ["alpine:latest"])
        let kept = try ImageListRoute.applyFilters([labeled, unlabeled], filters: ["label": ["repro.none=1"]])
        #expect(kept.isEmpty)
    }

    @Test("Multiple label filters AND together")
    func applyLabelMultipleAnd() throws {
        let both = Self.summary(repoTags: ["both:latest"], labels: ["a": "1", "b": "2"])
        let onlyA = Self.summary(repoTags: ["onlya:latest"], labels: ["a": "1"])
        let kept = try ImageListRoute.applyFilters([both, onlyA], filters: ["label": ["a=1", "b"]])
        #expect(kept.map(\.RepoTags) == [["both:latest"]])
    }

    @Test("A label value may itself contain '='")
    func applyLabelValueWithEquals() throws {
        let image = Self.summary(repoTags: ["x:latest"], labels: ["opts": "k=v"])
        let kept = try ImageListRoute.applyFilters([image], filters: ["label": ["opts=k=v"]])
        #expect(kept.count == 1)
    }

    @Test("A label on any usable platform config matches, even when the displayed labels lack it")
    func applyLabelAnyPlatformConfig() throws {
        let image = Self.summary(repoTags: ["multi:latest"], labels: ["arch": "amd64"])
        let kept = try ImageListRoute.applyFilters([image], filters: ["label": ["arch=arm64"]]) { _ in
            [["arch": "amd64"], ["arch": "arm64"]]
        }
        #expect(kept.count == 1)
    }

    @Test("Label filters must all match the same platform config")
    func applyLabelNoCrossConfigCombination() throws {
        let image = Self.summary(repoTags: ["multi:latest"], labels: ["a": "1"])
        let kept = try ImageListRoute.applyFilters([image], filters: ["label": ["a=1", "b=2"]]) { _ in
            [["a": "1"], ["b": "2"]]
        }
        #expect(kept.isEmpty)
    }

    @Test("An image with no usable platform config matches no label filter")
    func applyLabelNoUsableConfig() throws {
        let image = Self.summary(repoTags: ["broken:latest"])
        let kept = try ImageListRoute.applyFilters([image], filters: ["label": ["a"]]) { _ in [] }
        #expect(kept.isEmpty)
    }

    @Test("label and reference AND together")
    func labelAndReferenceAnd() throws {
        let alpine = Self.summary(repoTags: ["docker.io/library/alpine:latest"], labels: ["a": "1"])
        let redis = Self.summary(repoTags: ["docker.io/library/redis:7"], labels: ["a": "1"])
        let kept = try ImageListRoute.applyFilters([alpine, redis], filters: ["label": ["a=1"], "reference": ["redis"]])
        #expect(kept.map(\.RepoTags) == [["docker.io/library/redis:7"]])
    }

    @Test("No filters returns everything unchanged")
    func noFilters() throws {
        let a = Self.summary(repoTags: ["docker.io/library/alpine:latest"])
        let b = Self.summary(repoTags: [])
        #expect(try ImageListRoute.applyFilters([a, b], filters: [:]).count == 2)
    }

    // MARK: - filters query parsing

    @Test("The three JSON filter shapes docker clients send all normalize to [key: [value]]")
    func parseFilterShapes() throws {
        let logger = Logger(label: "test")
        for shape in [#"{"reference": {"alpine:*": true}}"#, #"{"reference": ["alpine:*"]}"#, #"{"reference": "alpine:*"}"#] {
            let parsed = try DockerImageFilterUtility.parseImageListFilters(filterParam: shape, logger: logger)
            #expect(parsed == ["reference": ["alpine:*"]])
        }
    }

    @Test("An unknown filter key is a 400, like moby's filters.Validate")
    func parseUnknownKeyIs400() {
        let error = #expect(throws: Abort.self) {
            try DockerImageFilterUtility.parseImageListFilters(filterParam: #"{"bogus": ["x"]}"#, logger: Logger(label: "test"))
        }
        #expect(error?.status == .badRequest)
        #expect(error?.reason == "invalid filter 'bogus'")
    }

    @Test(
        "Malformed JSON, a non-object top level, and an unsupported value shape are all a 400, like real Docker",
        arguments: [
            "not-json",
            "[]",
            #"{"reference": 1}"#,
            #"{"reference": {"alpine": "yes"}}"#,
            #"{"reference": {"alpine": 1}}"#,
            #"{"reference": [1, 2]}"#,
        ])
    func parseInvalidShapeIs400(filterParam: String) {
        let error = #expect(throws: Abort.self) {
            try DockerImageFilterUtility.parseImageListFilters(filterParam: filterParam, logger: Logger(label: "test"))
        }
        #expect(error?.status == .badRequest, "filterParam: \(filterParam)")
    }

    @Test("An absent or empty filters param means no filter, not an error")
    func parseAbsentOrEmptyIsNoFilter() throws {
        let logger = Logger(label: "test")
        #expect(try DockerImageFilterUtility.parseImageListFilters(filterParam: nil, logger: logger).isEmpty)
        #expect(try DockerImageFilterUtility.parseImageListFilters(filterParam: "", logger: logger).isEmpty)
    }

    @Test("isJSONBool tells a real JSON boolean apart from a bridged NSNumber")
    func isJSONBoolDistinguishesFromNumber() throws {
        let data = #"{"a": true, "b": false, "c": 1, "d": 0, "e": "x"}"#.data(using: .utf8)!
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Issue.record("Expected a JSON object")
            return
        }
        #expect(DockerImageFilterUtility.isJSONBool(json["a"]!))
        #expect(DockerImageFilterUtility.isJSONBool(json["b"]!))
        #expect(!DockerImageFilterUtility.isJSONBool(json["c"]!), "a JSON 1 must not bridge to true")
        #expect(!DockerImageFilterUtility.isJSONBool(json["d"]!), "a JSON 0 must not bridge to false")
        #expect(!DockerImageFilterUtility.isJSONBool(json["e"]!))
    }

    // MARK: - since, before, until (issue #624)

    private static func dated(_ tag: String, created: Int) -> RESTImageSummary {
        RESTImageSummary(
            Id: "sha256:\(String(repeating: "a", count: 8))\(created)", ParentId: "", RepoTags: [tag], RepoDigests: [], Created: created, Size: 0,
            SharedSize: -1, Labels: [:], Containers: 0, Manifests: nil, Descriptor: nil)
    }
    private static let timeline = [
        dated("docker.io/library/old:v1", created: 1000), dated("docker.io/library/mid:latest", created: 2000),
        dated("quay.io/team/new:v1", created: 3000),
    ]
    private func tags(_ filters: [String: [String]]) throws -> [String] {
        try ImageListRoute.applyFilters(Self.timeline, filters: filters).flatMap(\.RepoTags)
    }

    @Test("since keeps the images created after the reference image")
    func since() throws {
        #expect(try tags(["since": ["mid"]]) == ["quay.io/team/new:v1"])
        #expect(try tags(["since": ["old:v1"]]) == ["docker.io/library/mid:latest", "quay.io/team/new:v1"])
        #expect(try tags(["since": ["quay.io/team/new:v1"]]).isEmpty)
    }

    @Test("before keeps the images created before the reference image")
    func before() throws {
        #expect(try tags(["before": ["docker.io/library/mid:latest"]]) == ["docker.io/library/old:v1"])
        #expect(try tags(["before": ["old:v1"]]).isEmpty)
        // The reference may be an image id, and is looked up whatever the other filters keep.
        #expect(try tags(["before": ["sha256:aaaaaaaa3000"], "reference": ["old*"]]) == ["docker.io/library/old:v1"])
        #expect(try tags(["before": ["aaaaaaaa3000"], "since": ["old:v1"]]) == ["docker.io/library/mid:latest"])
    }

    @Test("an unknown reference image is not found")
    func unknownReferenceImage() {
        #expect(throws: Abort.self) { try ImageListRoute.applyFilters(Self.timeline, filters: ["since": ["tck-none"]]) }
        do {
            _ = try ImageListRoute.applyFilters(Self.timeline, filters: ["before": ["tck-none"]])
        } catch let abort as Abort {
            #expect(abort.status == .notFound)
        } catch {
            Issue.record("expected an Abort")
        }
    }

    @Test("until keeps the images created before a time")
    func until() throws {
        #expect(try tags(["until": ["2500"]]) == ["docker.io/library/old:v1", "docker.io/library/mid:latest"])
        #expect(try tags(["until": ["1h"]]).count == 3, "all three are decades older than an hour ago")
        #expect(try tags(["until": ["500"]]).isEmpty)
        #expect(throws: Abort.self) { try ImageListRoute.applyFilters(Self.timeline, filters: ["until": ["not-a-time"]]) }
    }

    // MARK: - Helpers

    private static func summary(repoTags: [String], labels: [String: String] = [:]) -> RESTImageSummary {
        RESTImageSummary(
            Id: "sha256:\(repoTags.first ?? "none")",
            ParentId: "",
            RepoTags: repoTags,
            RepoDigests: [],
            Created: 0,
            Size: 0,
            SharedSize: -1,
            Labels: labels,
            Containers: 0,
            Manifests: nil,
            Descriptor: nil)
    }
}
