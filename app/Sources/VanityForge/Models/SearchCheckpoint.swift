import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Portable continuation of a wallet search. It carries the search condition
/// and cumulative counters, but never wallet keys or generator state.
struct SearchCheckpoint: Codable, Hashable {
    static let currentVersion = 1
    static let formatName = "vanityforge-search-checkpoint"

    let format: String
    let version: Int
    let createdAt: Date
    let appVersion: String
    let configuration: Configuration
    let progress: Progress

    struct Configuration: Codable, Hashable {
        let networks: [String]
        let preset: String
        let customPatternEnabled: Bool
        let customPattern: String
        let customPatternMode: String
        let customPatternCaseSensitive: Bool
        let selectedWords: [String]
        let customWords: [String]
        let splitKeyEnabled: Bool
        let splitKeyPublic: String
        let workerCount: Int
        let useGPU: Bool
        let gpuLoad: Int
        let bycatchEnabled: Bool
        let language: String
    }

    struct Progress: Codable, Hashable {
        let totalChecked: UInt64
        let foundCount: Int
        let elapsedSeconds: Double
    }

    init(appVersion: String, configuration: Configuration, progress: Progress, createdAt: Date = .now) {
        self.format = Self.formatName
        self.version = Self.currentVersion
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.configuration = configuration
        self.progress = progress
    }

    func validate() throws {
        guard format == Self.formatName else { throw CheckpointError.unsupportedFormat }
        guard version == Self.currentVersion else { throw CheckpointError.unsupportedVersion(version) }
        guard !configuration.networks.isEmpty,
              configuration.networks.allSatisfy({ ["eth", "trx", "sol", "ton", "btc", "btc1"].contains($0) }) else {
            throw CheckpointError.invalidNetworks
        }
        guard configuration.workerCount > 0,
              configuration.workerCount <= 1_024,
              configuration.gpuLoad > 0,
              configuration.gpuLoad <= 100 else {
            throw CheckpointError.invalidSettings
        }
        guard configuration.customPattern.count <= 128,
              configuration.selectedWords.count <= 10_000,
              configuration.customWords.count <= 10_000,
              configuration.selectedWords.allSatisfy({ $0.count <= 256 }),
              configuration.customWords.allSatisfy({ $0.count <= 256 }),
              AppLanguage(rawValue: configuration.language) != nil else {
            throw CheckpointError.invalidSettings
        }
        guard !configuration.customPatternEnabled || !configuration.customPattern.isEmpty else {
            throw CheckpointError.invalidSettings
        }
        guard progress.elapsedSeconds.isFinite, progress.elapsedSeconds >= 0 else {
            throw CheckpointError.invalidProgress
        }
        guard progress.foundCount >= 0 else { throw CheckpointError.invalidProgress }
    }
}

enum CheckpointError: LocalizedError {
    case unsupportedFormat
    case unsupportedVersion(Int)
    case invalidNetworks
    case invalidSettings
    case invalidProgress
    case activeSearch
    case unsupportedSearchMode
    case searchMustBePaused
    case demoMode
    case invalidPatternMode
    case invalidSplitKey
    case checkpointSettingsLocked

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            return "This is not a VanityForge search checkpoint."
        case .unsupportedVersion(let version):
            return "Checkpoint version \(version) is not supported by this app."
        case .invalidNetworks:
            return "The checkpoint contains an invalid network selection."
        case .invalidSettings:
            return "The checkpoint contains invalid search settings."
        case .invalidProgress:
            return "The checkpoint contains invalid progress data."
        case .activeSearch:
            return "Import a checkpoint after stopping the current search."
        case .unsupportedSearchMode:
            return "Portable checkpoints currently support wallet searches only."
        case .searchMustBePaused:
            return "Pause the wallet search before exporting its checkpoint."
        case .demoMode:
            return "Demo searches cannot be exported as portable checkpoints."
        case .invalidPatternMode:
            return "The checkpoint contains an invalid custom pattern mode."
        case .invalidSplitKey:
            return "The checkpoint contains an invalid split-key public key."
        case .checkpointSettingsLocked:
            return "Resume or discard the imported checkpoint before changing search settings."
        }
    }
}

extension SearchCheckpoint {
    static func decode(_ data: Data) throws -> SearchCheckpoint {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let checkpoint = try decoder.decode(SearchCheckpoint.self, from: data)
        try checkpoint.validate()
        return checkpoint
    }
}

struct SearchCheckpointDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    static var writableContentTypes: [UTType] { [.json] }

    let checkpoint: SearchCheckpoint

    init(checkpoint: SearchCheckpoint) {
        self.checkpoint = checkpoint
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CheckpointError.unsupportedFormat
        }
        checkpoint = try SearchCheckpoint.decode(data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try checkpoint.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return FileWrapper(regularFileWithContents: try encoder.encode(checkpoint))
    }
}
