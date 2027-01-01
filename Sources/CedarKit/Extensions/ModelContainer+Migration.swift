import CoreData
import Foundation
import SwiftData

extension URL {
    public static func moveLegacyAppSupportDirectory() throws {
        for name in [UserDefaults.legacyDomain, "ModelCraft"] {
            let previous = applicationSupportDirectory.appending(path: name, directoryHint: .isDirectory)
            try ModelContainer.importLegacyStorage(from: previous, to: appSupportDirectory)
        }
    }
}

extension ModelContainer {
    /// Publish the entire directory at once. The original remains usable if the import fails.
    public static func importLegacyStorage(from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path), manager.fileExists(atPath: source.path) else { return }

        let staging = try manager.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: destination.deletingLastPathComponent(), create: true)
        defer { try? manager.removeItem(at: staging) }

        let oldStore = source.appending(path: "ModelCraft.store")
        let storeFiles = ["", "-wal", "-shm", "-journal"].map { oldStore.lastPathComponent + $0 }
        for item in try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        where !storeFiles.contains(item.lastPathComponent) {
            try manager.copyItem(at: item, to: staging.appending(path: item.lastPathComponent))
        }

        if manager.fileExists(atPath: oldStore.path) {
            // Take a consistent SQLite snapshot including committed changes in the write-ahead log.
            let store = staging.appending(path: storeFileName)
            let coordinator = NSPersistentStoreCoordinator(managedObjectModel: NSManagedObjectModel())
            try coordinator.replacePersistentStore(at: store, withPersistentStoreFrom: oldStore, type: .sqlite)
            try relocateFiles(in: store, from: source, to: destination)
        }
        do {
            try manager.moveItem(at: staging, to: destination)
        } catch CocoaError.fileWriteFileExists {
            // Another Cedar process finished importing the same directory first.
        }
    }

    private static func relocateFiles(in store: URL, from source: URL, to destination: URL) throws {
        let configuration = ModelConfiguration(schema: schema, url: store)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)
        let prefix = source.path + "/"
        func relocated(_ url: URL) -> URL {
            guard url.isFileURL, url.path.hasPrefix(prefix) else { return url }
            return destination.appending(
                path: String(url.path.dropFirst(prefix.count)),
                directoryHint: url.hasDirectoryPath ? .isDirectory : .notDirectory)
        }

        for message in try context.fetch(FetchDescriptor<Message>(), batchSize: 256) {
            let files = message.files.map(relocated)
            if files != message.files { message.files = files }
            if var group = message.generationGroup {
                var changed = false
                for index in group.items.indices {
                    guard let url = group.items[index].url else { continue }
                    let newURL = relocated(url)
                    guard newURL != url else { continue }
                    group.items[index].url = newURL
                    changed = true
                }
                if changed { message.generationGroupData = try JSONEncoder().encode(group) }
            }
            if var result = message.toolCallResult {
                var changed = false
                for index in result.content.indices {
                    guard case .resourceLink(let link) = result.content[index] else { continue }
                    let newURL = relocated(link.url)
                    guard newURL != link.url else { continue }
                    result.content[index] = .resourceLink(ResourceLink(
                        name: link.name, title: link.title, url: newURL,
                        description: link.description, mimeType: link.mimeType,
                        annotations: link.annotations, size: link.size))
                    changed = true
                }
                if changed { message.toolCallResult = result }
            }
        }
        for project in try context.fetch(FetchDescriptor<Project>()) {
            if let folder = project.workingDirectory {
                let moved = relocated(folder)
                if moved != folder { project.workingDirectory = moved }
            }
            let resources = project.resources.map(relocated)
            if resources != project.resources { project.resources = resources }
        }
        try context.save()
    }
}
