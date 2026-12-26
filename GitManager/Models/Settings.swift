import Foundation

public struct AppSettings: Codable, Equatable, Sendable {
    public var fetchIntervalMinutes: Int
    public var fetchesAutomatically: Bool
    public var repositoryEditors: [String: RepositoryEditor]
    public init(fetchIntervalMinutes: Int = 5, fetchesAutomatically: Bool = true, repositoryEditors: [String: RepositoryEditor] = [:]) {
        self.fetchIntervalMinutes = fetchIntervalMinutes
        self.fetchesAutomatically = fetchesAutomatically
        self.repositoryEditors = repositoryEditors
    }

    private enum CodingKeys: String, CodingKey { case fetchIntervalMinutes, fetchesAutomatically, repositoryEditors }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fetchIntervalMinutes = (try? values.decodeIfPresent(Int.self, forKey: .fetchIntervalMinutes)) ?? 5
        fetchesAutomatically = (try? values.decodeIfPresent(Bool.self, forKey: .fetchesAutomatically)) ?? true
        let editors = (try? values.decodeIfPresent([String: String].self, forKey: .repositoryEditors)) ?? [:]
        repositoryEditors = editors.compactMapValues(RepositoryEditor.init(rawValue:))
    }

    public var validatedInterval: Int { min(1440, max(1, fetchIntervalMinutes)) }
}

public struct StoredState: Codable, Equatable, Sendable {
    public var sources: [RepoSource]
    public var settings: AppSettings
    public var organization: RepoOrganization
    /// Raise this when an older version would lose something by reading and saving the file.
    let version = Self.currentVersion
    private static let currentVersion = 1

    public init(sources: [RepoSource] = [], settings: AppSettings = AppSettings(), organization: RepoOrganization = RepoOrganization()) {
        self.sources = sources
        self.settings = settings
        self.organization = organization
    }

    private enum CodingKeys: String, CodingKey { case version, sources, settings, organization }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Not a DecodingError: the file is fine and must stay where it is.
        if let version = try? values.decode(Int.self, forKey: .version), version > Self.currentVersion {
            throw ValidationError.message("The list was saved by a newer version of Git Manager. Update the app to use it.")
        }
        sources = try values.decode([RepoSource].self, forKey: .sources)
        settings = (try? values.decodeIfPresent(AppSettings.self, forKey: .settings)) ?? AppSettings()
        organization = ((try? values.decodeIfPresent(RepoOrganization.self, forKey: .organization)) ?? RepoOrganization())
            .normalized.withUsableNames
    }
}
