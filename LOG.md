## 2026-04-24 11:56:02 WEST

- Refactored `Sources/AnalysisEngine.swift` to introduce a thin `AnalysisContext` wrapper around `URLQueue.shared`.
- Routed AnalysisEngine queue reads/writes through the context for offline queue transitions, online placeholder/upsert flow, warning insertion, redirect enqueue checks, and MAX_HOP bookkeeping.
- Preserved existing public API and UI bindings; `URLQueue.shared` remains the backing state store.
- Clarified the current decoded-URL policy in code: PQF/Lamai decoded URLs are analyzed but not enqueued yet; redirect and meta-refresh URLs remain the queue-extending paths.
- Fixed the MAX_HOP finalization inconsistency by calling the same finalization helper used by normal online completion, while preserving the existing `-100` score adjustment and internal error message when the last online response is not 200.
- Validation: `swiftc -parse Sources/AnalysisEngine.swift` passed. `xcodebuild -list -project LegitURL.xcodeproj` could not run because the active developer directory is `/Library/Developer/CommandLineTools`, not full Xcode.
