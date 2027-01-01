//
//  ModelContainer+.swift
//  Cedar
//
//  Created by Hongshen on 20/2/26.
//

import Foundation
import Synchronization
import SwiftData

extension ModelContainer {

    public static let schema = Schema([
        Message.self, Thread.self, ModelTask.self,
        Project.self, Schedule.self, WorkdayException.self,
        Ticket.self, MemoryNote.self,
    ])

    private struct ConfigurationState: Sendable {
        var storeURL: URL?
        var isStoredInMemoryOnly: Bool?
    }

    private static let configurationState = Mutex(ConfigurationState())

    /// Whether `shared` uses an in-memory store rather than an on-disk SQLite store.
    public static var isStoredInMemoryOnly: Bool {
        if let configured = configurationState.withLock({ $0.isStoredInMemoryOnly }) {
            return configured
        }
#if DEBUG
        return true
#else
        return false
#endif
    }

    static let storeFileName = "Cedar.store"

    /// Default on-disk SwiftData store path inside `URL.storageDirectory`.
    public static var defaultStoreURL: URL {
        URL.storageDirectory.appending(path: storeFileName)
    }

    /// Configures `shared` and session storage before first access. Call at process launch
    /// when a host needs to override the session storage directory, store file URL, or
    /// persistent/in-memory mode.
    public static func configureShared(
        storageDirectory: URL? = nil,
        url: URL? = nil,
        isStoredInMemoryOnly: Bool = false
    ) {
        if let storageDirectory {
            URL.setStorageDirectory(storageDirectory)
        }
        configurationState.withLock { state in
            state.storeURL = url
            state.isStoredInMemoryOnly = url == nil ? isStoredInMemoryOnly : false
        }
    }

    public static let shared: ModelContainer = {
        let state = configurationState.withLock { $0 }
        let modelConfiguration: ModelConfiguration
        if let url = state.storeURL {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            modelConfiguration = ModelConfiguration(schema: schema, url: url)
        } else if isStoredInMemoryOnly {
            modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        } else {
            let url = defaultStoreURL
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            modelConfiguration = ModelConfiguration(schema: schema, url: url)
        }

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

}
