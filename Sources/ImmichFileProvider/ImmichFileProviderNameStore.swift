import Foundation
import os

struct ImmichFPNameRequest: Sendable {
    let key: String
    let baseName: String
    let isFile: Bool
    let firstAppearance: Date?

    init(
        key: String,
        baseName: String,
        isFile: Bool = true,
        firstAppearance: Date? = nil
    ) {
        self.key = key
        self.baseName = baseName
        self.isFile = isFile
        self.firstAppearance = firstAppearance
    }
}

/// Persistente, NFC-normalisierte und case-insensitive Namenszuordnung je Container (`fp_names.json`).
///
/// Einmal vergebene Dateinamen bleiben stabil, solange ihr Item existiert; beim Löschen
/// entsteht eine Lücke und Geschwister werden nicht umnummeriert.
final class ImmichFileProviderNameStore: @unchecked Sendable {
    static let shared = ImmichFileProviderNameStore(
        directoryURL: FileProviderSharedConfigStore.containerURL()
    )

    private static let maxExtensionUTF8Bytes = 16
    private static let logger = Logger(subsystem: "com.ralksta.immichmac", category: "FileProviderNameStore")

    private let lock = NSLock()
    private let fileURL: URL?
    private var containers: [String: [String: String]] = [:]

    init(directoryURL: URL?) {
        self.fileURL = directoryURL?.appendingPathComponent(
            FileProviderSharedConfigStore.nameStoreFileName,
            isDirectory: false
        )
        loadFromDisk()
    }

    init(fileURL: URL?) {
        self.fileURL = fileURL
        loadFromDisk()
    }

    /// Vergleicht zwei Namen NFC-normalisiert und unabhängig von Groß-/Kleinschreibung.
    static func clashKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Hängt einen Zähler (`-1`, `-2`, …) bei Dateien vor die Endung, bei Ordnern ans Ende.
    static func withCounter(_ base: String, counter: Int, isFile: Bool) -> String {
        let (stem, ext) = splitExtension(base, isFile: isFile)
        if let ext {
            return "\(stem)-\(counter).\(ext)"
        }
        return "\(base)-\(counter)"
    }

    /// Liefert den Zähler, falls `name` exakt `base` mit `-<n>`-Suffix entspricht.
    static func counterOf(_ name: String, base: String, isFile: Bool) -> Int? {
        let nameKey = clashKey(name)
        let (baseStem, baseExt) = splitExtension(base, isFile: isFile)
        let prefix = clashKey(baseStem) + "-"
        guard nameKey.hasPrefix(prefix) else { return nil }

        var rest = String(nameKey.dropFirst(prefix.count))
        if let baseExt {
            let suffix = "." + clashKey(baseExt)
            guard rest.hasSuffix(suffix) else { return nil }
            rest = String(rest.dropLast(suffix.count))
        }
        guard !rest.isEmpty,
              rest.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(rest),
              value >= 1 else {
            return nil
        }
        return value
    }

    static func derivesFrom(_ name: String, base: String, isFile: Bool) -> Bool {
        clashKey(name) == clashKey(base) || counterOf(name, base: base, isFile: isFile) != nil
    }

    @discardableResult
    func assignNames(
        inContainer containerID: String,
        requests: [ImmichFPNameRequest],
        pruneMissing: Bool = true
    ) -> [String: String] {
        var sessionTaken = Set<String>()
        return assignNames(
            inContainer: containerID,
            requests: requests,
            sessionTaken: &sessionTaken,
            pruneMissing: pruneMissing
        )
    }

    @discardableResult
    func assignNames(
        inContainer containerID: String,
        requests: [ImmichFPNameRequest],
        sessionTaken: inout Set<String>,
        pruneMissing: Bool
    ) -> [String: String] {
        lock.lock()
        let previous = containers[containerID] ?? [:]
        var assigned: [String: String] = [:]

        // 1. Bestehende Zuordnungen zuerst sichern, damit Geschwister nie umnummeriert werden.
        for request in requests {
            guard let remembered = previous[request.key] else { continue }
            let normalizedBase = request.baseName.precomposedStringWithCanonicalMapping
            let rememberedNFC = remembered.precomposedStringWithCanonicalMapping
            guard Self.derivesFrom(rememberedNFC, base: normalizedBase, isFile: request.isFile) else {
                continue
            }
            if sessionTaken.insert(Self.clashKey(rememberedNFC)).inserted {
                assigned[request.key] = rememberedNFC
            }
        }

        // 2. Neue Einträge in Erst-Erscheinungsreihenfolge zuweisen.
        let newcomers = requests.enumerated()
            .filter { assigned[$0.element.key] == nil }
            .sorted { lhs, rhs in
                let lhsDate = lhs.element.firstAppearance ?? .distantFuture
                let rhsDate = rhs.element.firstAppearance ?? .distantFuture
                if lhsDate != rhsDate {
                    return lhsDate < rhsDate
                }
                if lhs.offset != rhs.offset {
                    return lhs.offset < rhs.offset
                }
                return lhs.element.key < rhs.element.key
            }

        for (_, request) in newcomers {
            let normalizedBase = request.baseName.precomposedStringWithCanonicalMapping
            let baseKey = Self.clashKey(normalizedBase)

            var chosen: String
            if !sessionTaken.contains(baseKey) {
                chosen = normalizedBase
            } else {
                var counter = Self.highestCounterInUse(taken: sessionTaken, base: normalizedBase, isFile: request.isFile) + 1
                while true {
                    let candidate = Self.withCounter(normalizedBase, counter: counter, isFile: request.isFile)
                    if !sessionTaken.contains(Self.clashKey(candidate)) {
                        chosen = candidate
                        break
                    }
                    counter += 1
                }
            }

            sessionTaken.insert(Self.clashKey(chosen))
            assigned[request.key] = chosen
        }

        var updatedContainer: [String: String]
        if pruneMissing {
            updatedContainer = assigned
        } else {
            updatedContainer = previous
            for (key, value) in assigned {
                updatedContainer[key] = value
            }
        }

        let changed = updatedContainer != previous
        if changed {
            if updatedContainer.isEmpty {
                containers.removeValue(forKey: containerID)
            } else {
                containers[containerID] = updatedContainer
            }
        }
        let snapshot = changed ? containers : nil
        lock.unlock()

        if let snapshot {
            writeToDisk(snapshot)
        }
        return assigned
    }

    func assignedName(inContainer containerID: String, key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return containers[containerID]?[key]
    }

    func clear(containerID: String? = nil) {
        lock.lock()
        let snapshot: [String: [String: String]]?
        if let containerID {
            let existed = containers.removeValue(forKey: containerID) != nil
            snapshot = existed ? containers : nil
        } else {
            containers.removeAll()
            snapshot = nil
        }
        lock.unlock()

        if containerID == nil, let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        } else if let snapshot {
            writeToDisk(snapshot)
        }
    }

    // MARK: - Hilfsmethoden

    private static func splitExtension(_ filename: String, isFile: Bool) -> (stem: String, ext: String?) {
        guard isFile, let dot = filename.lastIndex(of: "."), dot > filename.startIndex else {
            return (filename, nil)
        }
        let stem = String(filename[..<dot])
        let ext = String(filename[filename.index(after: dot)...])
        guard !stem.isEmpty,
              !ext.isEmpty,
              !ext.contains(" "),
              ext.utf8.count <= maxExtensionUTF8Bytes else {
            return (filename, nil)
        }
        return (stem, ext)
    }

    private static func highestCounterInUse(taken: Set<String>, base: String, isFile: Bool) -> Int {
        var highest = 0
        for existing in taken {
            if let value = counterOf(existing, base: base, isFile: isFile), value > highest {
                highest = value
            }
        }
        return highest
    }

    private func loadFromDisk() {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) else {
            return
        }
        lock.lock()
        containers = decoded
        lock.unlock()
    }

    private func writeToDisk(_ snapshot: [String: [String: String]]) {
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = fileURL
            try? mutableURL.setResourceValues(values)
        } catch {
            Self.logger.debug("Namenszuordnung konnte nicht gespeichert werden: \(error.localizedDescription, privacy: .public)")
        }
    }
}
