#if DEBUG
import Foundation
import LegatoCore
import LegatoDevHarness

/// Debug builds only: copies History (`history.jsonl`) and `Corrections/` from the App Group root, which devicectl
/// cannot read, into `Library/Caches/learning-export/` in the App Group, which it can. Reports counts and sizes, never text.
@MainActor enum DebugLearningExport {
    static func register(_ harness: DevHarness) {
        harness.register("export-learning-data") { _ in try export() }
        harness.register("export-learning-data-clear") { _ in
            let folder = try exportFolder()
            if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
            return ["exists": FileManager.default.fileExists(atPath: folder.path)]
        }
    }

    private static func root() throws -> URL {
        guard let root = AppGroup.containerURL else { throw Failure.noContainer }
        return root
    }
    private static func exportFolder() throws -> URL {
        try root().appending(path: "Library/Caches/learning-export", directoryHint: .isDirectory)
    }

    private static func export() throws -> [String: Any] {
        let files = FileManager.default
        let root = try root(), folder = try exportFolder()
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var result: [String: Any] = ["folder": "Library/Caches/learning-export"]
        let history = root.appending(path: "history.jsonl")
        if files.fileExists(atPath: history.path) {
            let copy = folder.appending(path: "history.jsonl")
            try files.copyItem(at: history, to: copy)
            let data = try Data(contentsOf: copy)
            result["historyBytes"] = data.count
            result["historyLines"] = data.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        } else {
            result["historyBytes"] = NSNull()
        }
        let corrections = root.appending(path: CorrectionStore.directoryName, directoryHint: .isDirectory)
        if files.fileExists(atPath: corrections.path) {
            let copy = folder.appending(path: CorrectionStore.directoryName, directoryHint: .isDirectory)
            try files.copyItem(at: corrections, to: copy)
            var sizes: [String: Int] = [:]
            let enumerator = files.enumerator(at: copy, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
            while let url = enumerator?.nextObject() as? URL {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values.isRegularFile == true else { continue }
                sizes[String(url.path.dropFirst(copy.path.count + 1))] = values.fileSize ?? 0
            }
            result["correctionFiles"] = sizes.count
            result["correctionBytes"] = sizes.values.reduce(0, +)
            result["correctionSizes"] = sizes
        } else {
            result["correctionFiles"] = NSNull()
        }
        return result
    }
    private enum Failure: Error { case noContainer }
}
#endif
