//
//  UserSettings.swift
//  Cedar
//
//  Created by Hongshen on 26/2/25.
//

import Foundation
import Observation

@MainActor
@Observable
public class UserSettings {
    /// The app's one editor, shared with tools so the Settings window shows their changes.
    public static let shared = UserSettings()

    public internal(set) var modelEvolutionEnabled = UserDefaults.cedar.value(
        forKey: UserDefaults.modelEvolutionEnabled, default: UserDefaultSettings.modelEvolutionEnabled
    ) {
        didSet {
            UserDefaults.cedar.set(modelEvolutionEnabled, forKey: UserDefaults.modelEvolutionEnabled)
        }
    }

    public var imageGenerationModelID = UserDefaults.cedar.string(
        forKey: UserDefaults.imageGenerationModelID
    ) ?? "sdxl-turbo" {
        didSet {
            UserDefaults.cedar.set(imageGenerationModelID, forKey: UserDefaults.imageGenerationModelID)
        }
    }

    public var videoGenerationModelID = UserDefaults.cedar.string(
        forKey: UserDefaults.videoGenerationModelID
    ) ?? "ltx-video" {
        didSet {
            UserDefaults.cedar.set(videoGenerationModelID, forKey: UserDefaults.videoGenerationModelID)
        }
    }

    public var customSkillDirectories = UserDefaults.cedar
        .stringArray(forKey: UserDefaults.customSkillDirectories)?
        .map { URL(fileURLWithPath: $0).standardizedFileURL } ?? [] {
        didSet {
            UserDefaults.cedar.set(
                customSkillDirectories.map(\.path),
                forKey: UserDefaults.customSkillDirectories
            )
        }
    }
    
    public var loadToolsWhenNeeded: Bool = UserDefaults.cedar.value(
        forKey: UserDefaults.loadToolsWhenNeeded,
        default: UserDefaultSettings.loadToolsWhenNeeded
    ) {
        didSet {
            UserDefaults.cedar.set(loadToolsWhenNeeded, forKey: UserDefaults.loadToolsWhenNeeded)
        }
    }

    public var notifyWhenScheduledTasksFinish: Bool = UserDefaults.cedar.value(
        forKey: UserDefaults.notifyWhenScheduledTasksFinish,
        default: UserDefaultSettings.notifyWhenScheduledTasksFinish
    ) {
        didSet {
            UserDefaults.cedar.set(
                notifyWhenScheduledTasksFinish,
                forKey: UserDefaults.notifyWhenScheduledTasksFinish)
        }
    }

    public var appearance = UserDefaults.cedar.string(forKey: UserDefaults.appearance)
        .flatMap(Appearance.init(rawValue:)) ?? UserDefaultSettings.appearance {
        didSet { UserDefaults.cedar.set(appearance.rawValue, forKey: UserDefaults.appearance) }
    }

    public var language = UserDefaults.cedar.string(
        forKey: UserDefaults.language
    ) ?? UserDefaultSettings.language {
        didSet { UserDefaults.cedar.set(language, forKey: UserDefaults.language) }
    }

    public init() {
    }
}
