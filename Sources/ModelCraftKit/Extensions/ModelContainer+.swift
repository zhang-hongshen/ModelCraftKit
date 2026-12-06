//
//  ModelContainer+.swift
//  ModelCraft
//
//  Created by Hongshen on 20/2/26.
//

import Foundation
import SwiftData

extension ModelContainer {

    public static let schema = Schema([
        Message.self, Thread.self, ModelTask.self,
        Project.self, Schedule.self, WorkdayException.self,
        Ticket.self, MemoryNote.self,
    ])

    private static var configuredStore: ModelConfiguration?

    /// Configures `shared` before its first access. Call at process launch when a host
    /// needs a custom store location or an explicit persistent/in-memory store.
    public static func configureShared(
        url: URL? = nil,
        isStoredInMemoryOnly: Bool = false
    ) {
        if let url {
            configuredStore = ModelConfiguration(schema: schema, url: url)
        } else {
            configuredStore = ModelConfiguration(
                schema: schema, isStoredInMemoryOnly: isStoredInMemoryOnly)
        }
    }

    public static let shared: ModelContainer = {
        let modelConfiguration: ModelConfiguration
        if let configuredStore {
            modelConfiguration = configuredStore
        } else {
#if DEBUG
            modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
#else
            modelConfiguration = ModelConfiguration(schema: schema)
#endif
        }

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

}
