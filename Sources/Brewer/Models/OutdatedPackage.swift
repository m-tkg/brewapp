import Foundation

public struct OutdatedPackage: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case formula, cask }
    public var name: String
    public var installedVersions: [String]
    public var currentVersion: String
    public var pinned: Bool
    public var kind: Kind
    public var id: String { "\(kind.rawValue):\(name)" }

    enum CodingKeys: String, CodingKey {
        case name, installedVersions = "installed_versions", currentVersion = "current_version", pinned, kind
    }

    public init(name: String, installedVersions: [String], currentVersion: String, pinned: Bool = false, kind: Kind) {
        self.name = name
        self.installedVersions = installedVersions
        self.currentVersion = currentVersion
        self.pinned = pinned
        self.kind = kind
    }
}

private struct OutdatedPackageDTO: Decodable {
    var name: String
    var installed_versions: [String]?
    var current_version: String
    var pinned: Bool?

    func package(kind: OutdatedPackage.Kind) -> OutdatedPackage {
        OutdatedPackage(name: name, installedVersions: installed_versions ?? [], currentVersion: current_version,
                        pinned: pinned ?? false, kind: kind)
    }
}

private struct OutdatedPayload: Decodable {
    var formulae: [OutdatedPackageDTO]?
    var casks: [OutdatedPackageDTO]?
}

public enum BrewOutputParser {
    public static func parseOutdated(_ data: Data) throws -> [OutdatedPackage] {
        let payload = try JSONDecoder().decode(OutdatedPayload.self, from: data)
        return (payload.formulae ?? []).map { $0.package(kind: .formula) }
            + (payload.casks ?? []).map { $0.package(kind: .cask) }
    }
}
