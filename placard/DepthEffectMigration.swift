import Foundation
import OSLog

nonisolated private let depthEffectLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Placard",
    category: "DepthEffectMigration"
)

/// Restores Lock Screen depth effect support for imported `.tendies` packages.
///
/// `WallpaperKit` only reports `supportsDepthEffect` when the poster resources
/// carry Apple's internal `Clownfish` marker:
///
/// - `LayeredAnimation` posters need it in the file name referenced by
///   `assets.lockAndHome.default.floatingAnimationFileNameKey`.
/// - `ParameterizedCA` posters need it in the `.wallpaper` bundle name.
///
/// Without the marker the system folds the floating layer into the plain
/// foreground layer (`Depth not supported, collapsing floating view into
/// foreground view`), so the subject can never cover the Lock Screen clock.
/// Community packages keep the stock resource names, which is why an imported
/// wallpaper installs fine but has no depth effect.
///
/// The repair mirrors Camlo's `migrateClockDepthBundleNames(in:fm:)`: the
/// bundles are renamed and every plist that references them is rewritten.
///
///    7400.WWDC_2022-390w-844h@3x~iphone.wallpaper
///      → 7400.Clownfish_WWDC_2022-390w-844h@3x~iphone.wallpaper
///    7400.WWDC_2022_Floating-390w-844h@3x~iphone.ca
///      → 7400.WWDC_2022_Clownfish_Floating-390w-844h@3x~iphone.ca
enum DepthEffectMigration {
    /// The marker `WallpaperKit` looks for in resource names.
    nonisolated private static let marker = "Clownfish"
    nonisolated private static let wallpaperExtension = "wallpaper"
    nonisolated private static let wallpaperPlistName = "Wallpaper.plist"
    /// Key in `versions/<n>/contents/com.apple.posterkit.provider.contents.userInfo`.
    nonisolated private static let fileNameKey = "wallpaperRepresentingFileName"
    /// Key in the poster's `Wallpaper.plist`.
    nonisolated private static let floatingAnimationKey = "floatingAnimationFileNameKey"

    /// Renames the poster bundles inside one extracted descriptor.
    ///
    /// The package is only touched when every rename is known to be safe: if a
    /// target name is taken or a referenced layer is missing the descriptor is
    /// left untouched, so the wallpaper still installs exactly as before.
    ///
    /// - Returns: The renames that were applied, for logging. Empty when the
    ///   package needs no repair or cannot be repaired.
    @discardableResult
    nonisolated static func migrateClockDepthBundleNames(
        in descriptor: URL,
        fileManager: FileManager = .default
    ) throws -> [String] {
        let bundles = wallpaperBundles(in: descriptor, fileManager: fileManager)
        guard !bundles.isEmpty else { return [] }

        var plans: [(bundle: URL, bundleName: String?, floatingLayers: [(from: String, to: String)])] = []
        for bundle in bundles {
            var bundleName: String?
            var floatingLayers: [(from: String, to: String)] = []

            let currentName = bundle.lastPathComponent
            if !carriesMarker(currentName) {
                let repaired = renamedWallpaperName(currentName)
                if repaired != currentName { bundleName = repaired }
            }

            // `Wallpaper.plist` is the only file that names the layered `.ca`
            // resources, and only the floating layer takes part in the depth
            // effect check.
            let wallpaperPlist = bundle.appending(path: wallpaperPlistName)
            if let document = try? readPlist(at: wallpaperPlist) {
                for floating in stringValues(in: document.contents, forKey: floatingAnimationKey)
                    where !carriesMarker(floating) {
                    let repaired = renamedLayerName(floating)
                    guard repaired != floating else { continue }
                    floatingLayers.append((from: floating, to: repaired))
                }
            }

            if bundleName != nil || !floatingLayers.isEmpty {
                plans.append((bundle: bundle, bundleName: bundleName, floatingLayers: floatingLayers))
            }
        }
        guard !plans.isEmpty else { return [] }

        // Validate first: never leave a half renamed package behind.
        for plan in plans {
            if let bundleName = plan.bundleName {
                let target = plan.bundle.deletingLastPathComponent()
                    .appending(path: bundleName, directoryHint: .isDirectory)
                guard !fileManager.fileExists(atPath: target.path) else {
                    depthEffectLogger.notice(
                        "Skipping depth effect repair, \(bundleName, privacy: .public) already exists"
                    )
                    return []
                }
            }
            for layer in plan.floatingLayers {
                let source = plan.bundle.appending(path: layer.from, directoryHint: .isDirectory)
                guard isDirectory(source, fileManager: fileManager) else {
                    depthEffectLogger.notice(
                        "Skipping depth effect repair, \(layer.from, privacy: .public) is missing"
                    )
                    return []
                }
                let target = plan.bundle.appending(path: layer.to, directoryHint: .isDirectory)
                guard !fileManager.fileExists(atPath: target.path) else {
                    depthEffectLogger.notice(
                        "Skipping depth effect repair, \(layer.to, privacy: .public) already exists"
                    )
                    return []
                }
            }
        }

        var changes: [String] = []
        var bundleRenames: [String: String] = [:]
        var layerRenames: [String: String] = [:]
        for plan in plans {
            var bundle = plan.bundle
            if let bundleName = plan.bundleName {
                let target = bundle.deletingLastPathComponent()
                    .appending(path: bundleName, directoryHint: .isDirectory)
                try move(bundle, to: target, fileManager: fileManager)
                changes.append("\(bundle.lastPathComponent) -> \(bundleName)")
                bundleRenames[bundle.lastPathComponent] = bundleName
                bundle = target
            }
            for layer in plan.floatingLayers {
                let source = bundle.appending(path: layer.from, directoryHint: .isDirectory)
                let target = bundle.appending(path: layer.to, directoryHint: .isDirectory)
                try move(source, to: target, fileManager: fileManager)
                changes.append("\(layer.from) -> \(layer.to)")
                layerRenames[layer.from] = layer.to
            }
        }

        try rewriteReferences(
            in: descriptor,
            key: fileNameKey,
            mapping: bundleRenames,
            fileManager: fileManager
        )
        try rewriteReferences(
            in: descriptor,
            key: floatingAnimationKey,
            mapping: layerRenames,
            fileManager: fileManager
        )
        try verifyNoStaleReferences(
            in: descriptor,
            key: fileNameKey,
            names: Set(bundleRenames.keys),
            fileManager: fileManager
        )
        try verifyNoStaleReferences(
            in: descriptor,
            key: floatingAnimationKey,
            names: Set(layerRenames.keys),
            fileManager: fileManager
        )
        return changes
    }

    // MARK: - Naming

    /// `7400.WWDC_2022-390w-844h@3x~iphone.wallpaper`
    /// → `7400.Clownfish_WWDC_2022-390w-844h@3x~iphone.wallpaper`
    nonisolated private static func renamedWallpaperName(_ name: String) -> String {
        let parts = splitName(name)
        let identifier = splitIdentifierPrefix(parts.stem)
        guard !identifier.rest.isEmpty else { return name }
        return identifier.prefix + marker + "_" + identifier.rest + parts.extensionPart
    }

    /// `7400.WWDC_2022_Floating-390w-844h@3x~iphone.ca`
    /// → `7400.WWDC_2022_Clownfish_Floating-390w-844h@3x~iphone.ca`
    ///
    /// The marker goes right before the layer component, which keeps the
    /// identifier, poster name and screen class layout the system expects.
    nonisolated private static func renamedLayerName(_ name: String) -> String {
        let parts = splitName(name)
        let identifier = splitIdentifierPrefix(parts.stem)
        guard !identifier.rest.isEmpty else { return name }
        let components = identifier.rest
            .split(separator: "_", omittingEmptySubsequences: false)
            .map(String.init)
        guard !components.isEmpty else { return name }

        var updated = components
        if let layerIndex = components.firstIndex(where: {
            $0.lowercased().hasPrefix("floating")
        }), layerIndex > 0 {
            updated.insert(marker, at: layerIndex)
        } else if components.count > 1 {
            updated.insert(marker, at: updated.count - 1)
        } else {
            return identifier.prefix + marker + "_" + identifier.rest + parts.extensionPart
        }
        return identifier.prefix + updated.joined(separator: "_") + parts.extensionPart
    }

    /// Splits `name.ext` without touching the rest of the name.
    nonisolated private static func splitName(_ name: String) -> (stem: String, extensionPart: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return (name, "")
        }
        return (String(name[name.startIndex..<dot]), String(name[dot...]))
    }

    /// Splits the `<identifier>.` prefix (`7400.`) used by poster resources.
    nonisolated private static func splitIdentifierPrefix(_ stem: String) -> (prefix: String, rest: String) {
        guard let dot = stem.firstIndex(of: ".") else { return ("", stem) }
        let head = stem[stem.startIndex..<dot]
        guard !head.isEmpty, Int(head) != nil else { return ("", stem) }
        return (String(stem[stem.startIndex...dot]), String(stem[stem.index(after: dot)...]))
    }

    nonisolated private static func carriesMarker(_ name: String) -> Bool {
        name.range(of: marker, options: .caseInsensitive) != nil
    }

    // MARK: - File system

    nonisolated private static func wallpaperBundles(in root: URL, fileManager: FileManager) -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var bundles: [URL] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            let name = url.lastPathComponent
            if name == "__MACOSX" {
                enumerator.skipDescendants()
                continue
            }
            if name.lowercased().hasSuffix("." + wallpaperExtension) {
                bundles.append(url)
            }
        }
        return bundles
    }

    nonisolated private static func plistURLs(in root: URL, fileManager: FileManager) -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var urls: [URL] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                continue
            }
            let name = url.lastPathComponent
            if name.hasSuffix(".plist") || name == "com.apple.posterkit.provider.contents.userInfo" {
                urls.append(url)
            }
        }
        return urls
    }

    nonisolated private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        return isDirectory.boolValue
    }

    nonisolated private static func move(
        _ source: URL,
        to destination: URL,
        fileManager: FileManager
    ) throws {
        do {
            try fileManager.moveItem(at: source, to: destination)
        } catch {
            depthEffectLogger.error(
                "Could not rename \(source.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            throw InstallError.depthEffectMigrationFailed
        }
    }

    // MARK: - Plists

    nonisolated private static func readPlist(
        at url: URL
    ) throws -> (contents: [String: Any], format: PropertyListSerialization.PropertyListFormat)? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let plist = try PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: &format
        ) as? [String: Any] else { return nil }
        return (plist, format)
    }

    /// Points every `key` reference in `root` at the renamed bundles. Binary and
    /// XML plists are both rewritten in the format they were read in.
    nonisolated private static func rewriteReferences(
        in root: URL,
        key: String,
        mapping: [String: String],
        fileManager: FileManager
    ) throws {
        guard !mapping.isEmpty else { return }
        for url in plistURLs(in: root, fileManager: fileManager) {
            guard let document = try? readPlist(at: url),
                  !stringValues(in: document.contents, forKey: key).isEmpty else {
                continue
            }
            let result = replacingValues(in: document.contents, forKey: key, mapping: mapping)
            guard result.changed, let updated = result.value as? [String: Any] else { continue }
            let data = try PropertyListSerialization.data(
                fromPropertyList: updated,
                format: document.format,
                options: 0
            )
            try data.write(to: url, options: .atomic)
        }
    }

    nonisolated private static func verifyNoStaleReferences(
        in root: URL,
        key: String,
        names: Set<String>,
        fileManager: FileManager
    ) throws {
        guard !names.isEmpty else { return }
        for url in plistURLs(in: root, fileManager: fileManager) {
            guard let document = try? readPlist(at: url) else { continue }
            let values = stringValues(in: document.contents, forKey: key)
            guard values.contains(where: names.contains) else { continue }
            depthEffectLogger.error(
                "Stale \(key, privacy: .public) in \(url.lastPathComponent, privacy: .public): \(values.joined(separator: ", "), privacy: .public)"
            )
            throw InstallError.depthEffectMigrationFailed
        }
    }

    nonisolated private static func stringValues(in object: Any, forKey key: String) -> [String] {
        if let dictionary = object as? [String: Any] {
            var values: [String] = []
            for (name, value) in dictionary {
                if name == key, let string = value as? String { values.append(string) }
                values += stringValues(in: value, forKey: key)
            }
            return values
        }
        if let array = object as? [Any] {
            return array.flatMap { stringValues(in: $0, forKey: key) }
        }
        return []
    }

    nonisolated private static func replacingValues(
        in object: Any,
        forKey key: String,
        mapping: [String: String]
    ) -> (value: Any, changed: Bool) {
        if let dictionary = object as? [String: Any] {
            var updated = dictionary
            var changed = false
            for (name, value) in dictionary {
                if name == key, let string = value as? String, let replacement = mapping[string] {
                    updated[name] = replacement
                    changed = true
                    continue
                }
                let result = replacingValues(in: value, forKey: key, mapping: mapping)
                if result.changed {
                    updated[name] = result.value
                    changed = true
                }
            }
            return (changed ? updated : dictionary, changed)
        }
        if let array = object as? [Any] {
            var updated = array
            var changed = false
            for (index, value) in array.enumerated() {
                let result = replacingValues(in: value, forKey: key, mapping: mapping)
                if result.changed {
                    updated[index] = result.value
                    changed = true
                }
            }
            return (changed ? updated : array, changed)
        }
        return (object, false)
    }
}