import CryptoKit
import Foundation

/// Integrates HedgehogWSI (`masterhej/HedgehogWSI`) universal MoltenVK 1.4.3
/// directly into CrossOver's `libMoltenVK.dylib` slots (with backup & undo) and
/// manages opt-in `MVK_CONFIG_DECOUPLED_PRESENTATION` bottle flags.
enum HedgehogIntegration {
    static let repo = "masterhej/HedgehogWSI"
    private static let decoupledMarker = Data("MVK_CONFIG_DECOUPLED_PRESENTATION".utf8)
    private static let candidateRelativePaths = [
        "lib/x86_64/libMoltenVK.dylib",
        "lib/aarch64/libMoltenVK.dylib",
        "lib/libMoltenVK.dylib",
        "lib64/libMoltenVK.dylib"
    ]

    static var installRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/BottleUtility", isDirectory: true)
    }

    /// Legacy v2.13.x external dylib location kept only for migration/cleanup.
    static var legacyManagedMoltenVKURL: URL {
        installRoot.appendingPathComponent("libMoltenVK.dylib")
    }

    private static var legacyVersionMarkerURL: URL {
        installRoot.appendingPathComponent(".moltenvk_version")
    }

    static var hasLegacyManagedInstall: Bool {
        FileManager.default.fileExists(atPath: legacyManagedMoltenVKURL.path)
    }

    static func versionMarkerURL(in cxAppPath: String) -> URL {
        URL(fileURLWithPath: cxAppPath)
            .appendingPathComponent("Contents/SharedSupport/CrossOver/lib/.bottleutility_moltenvk_version")
    }

    /// Returns existing relative paths under `Contents/SharedSupport/CrossOver/` containing `libMoltenVK.dylib`.
    static func moltenVKTargets(in cxAppPath: String) -> [String] {
        let fm = FileManager.default
        let sharedSupport = URL(fileURLWithPath: cxAppPath)
            .appendingPathComponent("Contents/SharedSupport/CrossOver", isDirectory: true)
        return candidateRelativePaths.filter { relPath in
            fm.fileExists(atPath: sharedSupport.appendingPathComponent(relPath).path)
        }
    }

    static func hasBackup(in cxAppPath: String) -> Bool {
        let fm = FileManager.default
        let backupDir = BottleUtilityViewModel.componentBackupDir(for: cxAppPath, component: "moltenvk")
        guard fm.fileExists(atPath: backupDir) else { return false }
        return candidateRelativePaths.contains { relPath in
            fm.fileExists(atPath: "\(backupDir)/\(relPath)")
        }
    }

    static func isPatched(in cxAppPath: String) -> Bool {
        let sharedSupport = URL(fileURLWithPath: cxAppPath)
            .appendingPathComponent("Contents/SharedSupport/CrossOver", isDirectory: true)
        let targets = moltenVKTargets(in: cxAppPath)
        guard !targets.isEmpty else { return false }

        if FileManager.default.fileExists(atPath: versionMarkerURL(in: cxAppPath).path),
           let firstData = try? Data(contentsOf: sharedSupport.appendingPathComponent(targets[0]), options: .mappedIfSafe),
           firstData.range(of: decoupledMarker) != nil {
            return true
        }

        return targets.contains { relPath in
            guard let data = try? Data(contentsOf: sharedSupport.appendingPathComponent(relPath), options: .mappedIfSafe) else {
                return false
            }
            return data.range(of: decoupledMarker) != nil
        }
    }

    static func installedMoltenVKTag(in cxAppPath: String) -> String {
        guard let tag = try? String(contentsOf: versionMarkerURL(in: cxAppPath), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !tag.isEmpty else {
            return ""
        }
        return tag
    }

    static func parseSHA256Sums(_ text: String, matching filename: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let candidateName = parts[1].hasPrefix("*") ? String(parts[1].dropFirst()) : String(parts[1])
            if candidateName == filename {
                return String(parts[0]).lowercased()
            }
        }
        return nil
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func installMoltenVK(
        from release: GitHubRelease,
        cxAppPath: String,
        bottlesPath: String,
        tempRoot: URL,
        download: (URL, URL) async throws -> Void,
        log: @escaping (String) async -> Void
    ) async throws {
        guard let dylibAsset = release.assets.first(where: {
            $0.name.hasPrefix("libMoltenVK-") && $0.name.hasSuffix("-macos-universal.dylib")
        }) else {
            throw BottleUtilityError.message("Could not locate universal libMoltenVK dylib in HedgehogWSI \(release.tagName).")
        }

        let targets = moltenVKTargets(in: cxAppPath)
        guard !targets.isEmpty else {
            throw BottleUtilityError.message("Could not locate libMoltenVK.dylib inside \(URL(fileURLWithPath: cxAppPath).lastPathComponent).")
        }

        let fm = FileManager.default
        let stagingURL = tempRoot.appendingPathComponent(dylibAsset.name)
        await log("Downloading HedgehogWSI MoltenVK \(release.tagName) (\(dylibAsset.name))...")
        try await download(dylibAsset.browserDownloadURL, stagingURL)

        if let sumsAsset = release.assets.first(where: { $0.name == "SHA256SUMS.txt" }) {
            let sumsURL = tempRoot.appendingPathComponent("SHA256SUMS.txt")
            try await download(sumsAsset.browserDownloadURL, sumsURL)
            let sumsText = try String(contentsOf: sumsURL, encoding: .utf8)
            guard let expectedHash = parseSHA256Sums(sumsText, matching: dylibAsset.name) else {
                throw BottleUtilityError.message("SHA-256 entry for \(dylibAsset.name) not found in SHA256SUMS.txt.")
            }
            let actualHash = try sha256Hex(of: stagingURL)
            guard actualHash == expectedHash else {
                throw BottleUtilityError.message("SHA-256 mismatch for \(dylibAsset.name) (expected \(expectedHash.prefix(12))…, got \(actualHash.prefix(12))…).")
            }
            await log("Verified SHA-256 checksum for \(dylibAsset.name).")
        } else {
            await log("Warning: SHA256SUMS.txt not present in \(release.tagName); skipping checksum verification.")
        }

        _ = try? BottleUtilityViewModel.runTool("/usr/bin/xattr", arguments: ["-c", stagingURL.path])
        try BottleUtilityViewModel.runTool(
            "/usr/bin/codesign",
            arguments: ["--force", "--sign", "-", "--timestamp=none", stagingURL.path]
        )

        let sharedSupport = URL(fileURLWithPath: cxAppPath)
            .appendingPathComponent("Contents/SharedSupport/CrossOver", isDirectory: true)
        let backupRoot = URL(fileURLWithPath: BottleUtilityViewModel.componentBackupDir(for: cxAppPath, component: "moltenvk"), isDirectory: true)

        if !hasBackup(in: cxAppPath) {
            await log("Backing up stock libMoltenVK.dylib (\(targets.count) target\(targets.count == 1 ? "" : "s"))...")
            try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
            for relPath in targets {
                let srcURL = sharedSupport.appendingPathComponent(relPath)
                let dstURL = backupRoot.appendingPathComponent(relPath)
                try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try BottleUtilityViewModel.runTool("/usr/bin/ditto", arguments: [srcURL.path, dstURL.path])
            }
        }

        for relPath in targets {
            let dstURL = sharedSupport.appendingPathComponent(relPath)
            await log("Patching \(relPath)...")
            if fm.fileExists(atPath: dstURL.path) {
                try fm.removeItem(at: dstURL)
            }
            try fm.copyItem(at: stagingURL, to: dstURL)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dstURL.path)
        }

        let markerURL = versionMarkerURL(in: cxAppPath)
        try fm.createDirectory(at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try release.tagName.write(to: markerURL, atomically: true, encoding: .utf8)

        // Clean up legacy v2.13.x external dylib and migrate bottle env vars.
        cleanupLegacyFiles()
        let legacyPath = legacyManagedMoltenVKURL.path
        for confURL in BottleUtilityViewModel.bottleConfURLs(in: bottlesPath) {
            let existing = (try? String(contentsOf: confURL, encoding: .utf8)) ?? ""
            if existing.contains(legacyPath) {
                try BottleUtilityViewModel.updateBottleEnvVar(at: confURL, key: "CX_LIBVULKAN", value: nil)
            }
            try BottleUtilityViewModel.updateBottleEnvVar(at: confURL, key: "MVK_CONFIG_DECOUPLED_PRESENTATION", value: "1")
        }
    }

    /// Restores stock `libMoltenVK.dylib` files from backup and clears decoupled env vars.
    /// Returns `true` if any file inside `cxAppPath` was modified.
    @discardableResult
    static func restoreMoltenVK(
        cxAppPath: String,
        bottlesPath: String,
        log: @escaping (String) async -> Void
    ) async throws -> Bool {
        let fm = FileManager.default
        let sharedSupport = URL(fileURLWithPath: cxAppPath)
            .appendingPathComponent("Contents/SharedSupport/CrossOver", isDirectory: true)
        let backupRoot = URL(fileURLWithPath: BottleUtilityViewModel.componentBackupDir(for: cxAppPath, component: "moltenvk"), isDirectory: true)
        var didModifyBundle = false

        if hasBackup(in: cxAppPath) {
            await log("Restoring stock libMoltenVK.dylib in \(URL(fileURLWithPath: cxAppPath).lastPathComponent)...")
            for relPath in candidateRelativePaths {
                let backedURL = backupRoot.appendingPathComponent(relPath)
                guard fm.fileExists(atPath: backedURL.path) else { continue }
                let targetURL = sharedSupport.appendingPathComponent(relPath)
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: targetURL)
                try BottleUtilityViewModel.runTool("/usr/bin/ditto", arguments: [backedURL.path, targetURL.path])
                didModifyBundle = true
            }
            try? fm.removeItem(at: backupRoot)
        }

        let markerURL = versionMarkerURL(in: cxAppPath)
        if fm.fileExists(atPath: markerURL.path) {
            try? fm.removeItem(at: markerURL)
        }

        cleanupLegacyFiles()
        let legacyPath = legacyManagedMoltenVKURL.path
        for confURL in BottleUtilityViewModel.bottleConfURLs(in: bottlesPath) {
            let existing = (try? String(contentsOf: confURL, encoding: .utf8)) ?? ""
            if existing.contains(legacyPath) {
                try BottleUtilityViewModel.updateBottleEnvVar(at: confURL, key: "CX_LIBVULKAN", value: nil)
            }
            try BottleUtilityViewModel.updateBottleEnvVar(at: confURL, key: "MVK_CONFIG_DECOUPLED_PRESENTATION", value: nil)
        }

        return didModifyBundle
    }

    private static func cleanupLegacyFiles() {
        let fm = FileManager.default
        if fm.fileExists(atPath: legacyManagedMoltenVKURL.path) {
            try? fm.removeItem(at: legacyManagedMoltenVKURL)
        }
        if fm.fileExists(atPath: legacyVersionMarkerURL.path) {
            try? fm.removeItem(at: legacyVersionMarkerURL)
        }
    }
}
