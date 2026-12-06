# ModelCraftKit

Core Swift library powering [ModelCraft](https://github.com/zhang-hongshen/ModelCraft) and [modelcraft-cli](https://github.com/zhang-hongshen/modelcraft-cli).

## Overview

ModelCraftKit provides the headless runtime behind ModelCraft:

- **Language and multimodal inference**: local text, vision-language, speech-to-text, image, audio, and video generation runtimes with prompt-cache reuse and idle LoRA evolution.
- **Agent execution**: multi-step `AgentExecutor` and `ThreadService` loop with streaming `ExecutionEvent` callbacks, context compaction, scoped `MemoryNote` persistence, and `Ticket` task tracking.
- **Built-in tools**: file reading and patching, sandboxed shell command execution, project FTS5/code-structure search, web fetch, skills, MCP connectors, native Apple app tools, schedules, and screen/accessibility automation.
- **Model management**: Hugging Face search, hardware suitability assessment, snapshot downloads, and local cache discovery.
- **Persistence**: SwiftData schema (`Thread`, `Message`, `Ticket`, `Project`, `MemoryNote`, `Schedule`, `ModelTask`) with configurable storage via `ModelContainer.configureShared`.

## Requirements

- macOS 15 or later on Apple silicon
- Swift 6.0 toolchain (compiled in Swift 5 language mode)

## Installation

Add `ModelCraftKit` to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/zhang-hongshen/ModelCraftKit.git", from: "0.1.0"),
]
```

Then add `ModelCraftKit` to your target's dependencies:

```swift
.target(
    name: "YourTarget",
    dependencies: [
        .product(name: "ModelCraftKit", package: "ModelCraftKit"),
    ]
)
```

> **Note:** On macOS 15 hosts that deploy against newer SDKs containing `FoundationModels`, pass `-weak_framework FoundationModels` to your executable linker settings if needed.

## Quick start

```swift
import Foundation
import ModelCraftKit

@MainActor
func run() async throws {
    ModelContainer.configureShared(isStoredInMemoryOnly: false)
    SkillManager.shared.loadSkills()

    let modelStore = LocalModelStore()
    await modelStore.reload()
    guard let model = modelStore.models.first else { return }

    let service = ThreadService()
    service.onEvent = { event in
        if case .assistantChunk(let chunk) = event {
            print(chunk, terminator: "")
        }
    }

    let thread = service.createThread()
    let message = Message(role: .user, content: "Summarize the files in this folder.")
    try await service.sendMessage(model: model, thread: thread, message: message)
}
```

## License

MIT License. See [LICENSE](LICENSE).
