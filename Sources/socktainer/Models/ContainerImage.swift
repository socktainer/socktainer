struct TarManifest: Codable {
    let config: String?
    let repoTags: [String]?
    let layers: [String]?

    enum CodingKeys: String, CodingKey {
        case config = "Config"
        case repoTags = "RepoTags"
        case layers = "Layers"
    }
}
