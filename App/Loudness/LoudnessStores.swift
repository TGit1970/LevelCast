import Foundation
import LoudnessKit

protocol LoudnessProfileStoring {
    func profile(for episodeID: String) -> LoudnessProfile?
    func save(_ profile: LoudnessProfile, for episodeID: String)
}

/// Caches measurements on disk (binary plist, ~300 KB per hour of audio) so an episode is
/// analyzed once, and re-leveling after changing settings or ad marks is instant.
struct FileLoudnessProfileStore: LoudnessProfileStoring {
    let directory: URL

    init(directory: URL? = nil) {
        let fm = FileManager.default
        let base = (try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        self.directory = directory ?? base.appendingPathComponent("LoudnessProfiles", isDirectory: true)
        try? fm.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    private func url(for id: String) -> URL {
        directory.appendingPathComponent(StableHash.hex(id)).appendingPathExtension("plist")
    }

    func profile(for episodeID: String) -> LoudnessProfile? {
        guard let data = try? Data(contentsOf: url(for: episodeID)) else { return nil }
        // A corrupt cache entry is just a cache miss.
        return try? PropertyListDecoder().decode(LoudnessProfile.self, from: data)
    }

    func save(_ profile: LoudnessProfile, for episodeID: String) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(profile) else { return }
        try? data.write(to: url(for: episodeID), options: .atomic)
    }
}

protocol LoudnessSettingsStoring {
    func load() -> LoudnessSettings
    func save(_ settings: LoudnessSettings)
}

struct UserDefaultsLoudnessSettingsStore: LoudnessSettingsStoring {
    var defaults: UserDefaults = .standard
    static let key = "loudness.settings.v1"

    func load() -> LoudnessSettings {
        guard let data = defaults.data(forKey: Self.key),
              let settings = try? JSONDecoder().decode(LoudnessSettings.self, from: data) else {
            return LoudnessSettings()
        }
        return settings.sanitized()
    }

    func save(_ settings: LoudnessSettings) {
        if let data = try? JSONEncoder().encode(settings.sanitized()) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
