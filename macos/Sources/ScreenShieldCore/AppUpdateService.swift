import Foundation
import CryptoKit

public struct UpdateCheckResult: Equatable, Sendable {
    public let updateAvailable: Bool
    public let currentVersion: String
    public let remoteTag: String?
    public let downloadURL: String?
    public let assetName: String
    public let message: String

    public init(
        updateAvailable: Bool,
        currentVersion: String,
        remoteTag: String?,
        downloadURL: String?,
        assetName: String,
        message: String
    ) {
        self.updateAvailable = updateAvailable
        self.currentVersion = currentVersion
        self.remoteTag = remoteTag
        self.downloadURL = downloadURL
        self.assetName = assetName
        self.message = message
    }
}

private struct GitHubReleaseDTO: Decodable {
    let tag_name: String?
    let assets: [GitHubAssetDTO]?
}

private struct GitHubAssetDTO: Decodable {
    let name: String?
    let browser_download_url: String?
    let digest: String?
}

public final class AppUpdateService {
    public static let appVersion = "v2.1.1"
    public static let defaultReleaseAPIURL = URL(string: "https://api.github.com/repos/Vibe-coding-nvm-delete-repo/screenshield/releases/latest")!
    public static let macAssetName = "ScreenShield-macOS.dmg"

    private let fetchReleaseData: () async throws -> Data
    public let currentVersion: String

    public init(
        currentVersion: String = AppUpdateService.appVersion,
        fetchReleaseData: (() async throws -> Data)? = nil
    ) {
        self.currentVersion = currentVersion
        self.fetchReleaseData = fetchReleaseData ?? {
            var req = URLRequest(url: Self.defaultReleaseAPIURL)
            req.timeoutInterval = 15
            req.setValue("ScreenShield-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, _) = try await URLSession.shared.data(for: req)
            return data
        }
    }

    public func checkForUpdate() async -> UpdateCheckResult {
        do {
            let data = try await fetchReleaseData()
            let release = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
            let remoteTag = release.tag_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let asset = release.assets?.first {
                $0.name?.caseInsensitiveCompare(Self.macAssetName) == .orderedSame
            } ?? release.assets?.first {
                $0.name?.lowercased().hasSuffix(".dmg") == true || $0.name?.lowercased().contains("macos") == true
            }

            guard let asset, let url = asset.browser_download_url, !url.isEmpty else {
                return UpdateCheckResult(
                    updateAvailable: false,
                    currentVersion: currentVersion,
                    remoteTag: remoteTag.isEmpty ? nil : remoteTag,
                    downloadURL: nil,
                    assetName: Self.macAssetName,
                    message: "No macOS release asset found on GitHub yet."
                )
            }

            let isNewer = Self.isRemoteVersionNewer(current: currentVersion, remote: remoteTag)
            let name = asset.name ?? Self.macAssetName
            if isNewer {
                return UpdateCheckResult(
                    updateAvailable: true,
                    currentVersion: currentVersion,
                    remoteTag: remoteTag,
                    downloadURL: url,
                    assetName: name,
                    message: "ScreenShield \(remoteTag) is available (current: \(currentVersion))."
                )
            }

            return UpdateCheckResult(
                updateAvailable: false,
                currentVersion: currentVersion,
                remoteTag: remoteTag.isEmpty ? nil : remoteTag,
                downloadURL: url,
                assetName: name,
                message: "You're on the latest macOS build (\(currentVersion))."
            )
        } catch {
            return UpdateCheckResult(
                updateAvailable: false,
                currentVersion: currentVersion,
                remoteTag: nil,
                downloadURL: nil,
                assetName: Self.macAssetName,
                message: "Update check failed: \(error.localizedDescription)"
            )
        }
    }

    public static func isRemoteVersionNewer(current: String, remote: String) -> Bool {
        let curParts = parseSemver(current)
        let remParts = parseSemver(remote)
        guard !curParts.isEmpty && !remParts.isEmpty else {
            return !remote.isEmpty && remote.caseInsensitiveCompare(current) != .orderedSame
        }
        let maxLen = max(curParts.count, remParts.count)
        for i in 0..<maxLen {
            let c = i < curParts.count ? curParts[i] : 0
            let r = i < remParts.count ? remParts[i] : 0
            if r != c { return r > c }
        }
        return false
    }

    public static func parseSha256Digest(_ digest: String?) -> String {
        guard let digest else { return "" }
        let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("sha256:") {
            return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    public static func computeSha256Hex(fileURL: URL) -> String {
        guard let data = try? Data(contentsOf: fileURL) else { return "" }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    private static func parseSemver(_ raw: String) -> [Int] {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s = String(s.dropFirst())
        }
        if let dash = s.firstIndex(of: "-") {
            s = String(s[..<dash])
        }
        let parts = s.split(separator: ".").compactMap { Int($0) }
        return parts
    }
}
