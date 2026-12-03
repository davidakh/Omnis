import Foundation

/// Moves what Omnis kept in its sandbox container (chats, downloaded models, settings) to
/// where it lives now that it runs outside the sandbox, so turning the sandbox off loses
/// nothing. Runs once at launch, before anything is read; anything already moved is left be.
nonisolated enum StorageMigration {
    static func run() {
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        // Still sandboxed: the home directory is the container itself, and there's nothing to move.
        guard !home.path.contains("/Library/Containers/"),
              let bundleID = Bundle.main.bundleIdentifier else { return }
        let container = home.appending(path: "Library/Containers/\(bundleID)/Data/Library", directoryHint: .isDirectory)
        guard fileManager.fileExists(atPath: container.path) else { return }

        let oldSupport = container.appending(path: "Application Support", directoryHint: .isDirectory)
        let omnis = URL.applicationSupportDirectory.appending(path: "Omnis", directoryHint: .isDirectory)
        try? fileManager.createDirectory(at: omnis, withIntermediateDirectories: true)

        // The chat store and anything else in the app's own folder.
        let oldOmnis = oldSupport.appending(path: "Omnis", directoryHint: .isDirectory)
        for item in (try? fileManager.contentsOfDirectory(atPath: oldOmnis.path)) ?? [] {
            move(oldOmnis.appending(path: item), to: omnis.appending(path: item))
        }
        // Downloaded models, now inside the app's folder rather than loose in Application Support.
        move(oldSupport.appending(path: "Models", directoryHint: .isDirectory), to: LocalModelStore.root)

        // Settings: keys the new location doesn't have yet.
        let oldDefaults = container.appending(path: "Preferences/\(bundleID).plist")
        if let values = NSDictionary(contentsOf: oldDefaults) as? [String: Any] {
            let defaults = UserDefaults.standard
            for (key, value) in values where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
    }

    /// Moves `source` to `destination` unless something's already there. A move within one
    /// volume is instant, even for gigabytes of model weights.
    private static func move(_ source: URL, to destination: URL) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: source.path), !fileManager.fileExists(atPath: destination.path) else { return }
        try? fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fileManager.moveItem(at: source, to: destination)
    }
}
