import AppKit
import ApplicationServices

/// Finds Accessibility elements for windows on other Spaces, which `kAXWindowsAttribute` leaves out.
///
/// The only way to reach them is to build elements from guessed remote tokens and keep the ones that are
/// windows. Element IDs are sparse and grow over an app's lifetime (thousands for a busy browser), so the
/// search runs in the background and is incremental: IDs below `nextID` have been checked and their windows
/// cached, and since IDs are handed out in increasing order, later searches start where the last one ended.
final class OffSpaceWindows: @unchecked Sendable {
    private struct App {
        var windows: [CGWindowID: AXUIElement] = [:]
        var nextID: UInt64 = 0
        /// Not found by the last search; searched for again only along with a newly missing window.
        var unresolved: Set<CGWindowID> = []
    }

    private typealias CreateWithRemoteToken = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private static let createWithRemoteToken: CreateWithRemoteToken? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementCreateWithRemoteToken")
            .map { unsafeBitCast($0, to: CreateWithRemoteToken.self) } // RTLD_DEFAULT

    private static let searchSpan: UInt64 = 100_000
    private static let searchTimeLimit: TimeInterval = 2

    private let queue = DispatchQueue(label: "MacTweaks.OffSpaceWindows", qos: .userInitiated)
    private let lock = NSLock()
    private var apps: [pid_t: App] = [:] // guarded by lock

    /// Records windows already known, so one later moved to another Space needs no search.
    func remember(_ windows: [AXUIElement], pid: pid_t) {
        lock.withLock {
            apps = apps.filter { NSRunningApplication(processIdentifier: $0.key) != nil }
            for window in windows {
                if let id = window.windowID { apps[pid, default: App()].windows[id] = window }
            }
        }
    }

    /// Returns the cached elements for `ids`. If any are new, searches for them in the background and calls
    /// `onFound` on the main thread when that turns up at least one.
    func elements(for ids: Set<CGWindowID>, pid: pid_t,
                  onFound: @escaping @MainActor @Sendable () -> Void) -> [AXUIElement] {
        let (cached, needsSearch) = lock.withLock {
            let app = apps[pid] ?? App()
            let cached = ids.compactMap { app.windows[$0] }
            return (cached, !ids.subtracting(app.windows.keys).subtracting(app.unresolved).isEmpty)
        }
        if needsSearch, Self.createWithRemoteToken != nil {
            queue.async { [self] in
                if search(for: ids, pid: pid) { DispatchQueue.main.async { onFound() } }
            }
        }
        return cached
    }

    private func search(for ids: Set<CGWindowID>, pid: pid_t) -> Bool {
        guard let createWithRemoteToken = Self.createWithRemoteToken else { return false }
        let start = lock.withLock { apps[pid] ?? App() }
        var missing = ids.subtracting(start.windows.keys)
        guard !missing.isEmpty else { return false }

        // Remote token layout: pid, zero, magic "coco", element ID.
        var token = Data(count: 20)
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: pid) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: UInt32(0x636f636f)) { Data($0) })

        var found: [CGWindowID: AXUIElement] = [:]
        var nextID = start.nextID
        let deadline = Date().addingTimeInterval(Self.searchTimeLimit)
        var elementID = start.nextID
        while !missing.isEmpty, elementID < start.nextID + Self.searchSpan, Date() < deadline {
            defer { elementID += 1 }
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: elementID) { Data($0) })
            guard let element = createWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(element, 0.1)
            guard let role = element.string(kAXRoleAttribute) else { continue } // unused ID
            nextID = elementID + 1
            guard role == kAXWindowRole, let windowID = element.windowID else { continue }
            found[windowID] = element
            missing.remove(windowID)
        }

        lock.withLock {
            var app = apps[pid] ?? App()
            app.windows.merge(found) { _, new in new }
            app.nextID = max(app.nextID, nextID)
            app.unresolved = missing
            apps[pid] = app
        }
        return !ids.isDisjoint(with: found.keys)
    }
}
