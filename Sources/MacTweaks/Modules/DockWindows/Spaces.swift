import AppKit
import ApplicationServices

/// A Mission Control Space, labeled the way Mission Control labels it.
struct Space: Equatable {
    let id: UInt64
    let label: String
    /// Position in Mission Control, counting across displays.
    let order: Int
    let isCurrent: Bool
}

/// Spaces and cross-Space window focusing through private SkyLight functions, looked up at runtime.
/// Every function degrades to "nothing known" when a symbol is missing.
enum Spaces {
    private typealias MainConnectionID = @convention(c) () -> Int32
    private typealias CopyManagedDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopySpacesForWindows = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias GetProcessForPID = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias SetFrontProcess = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> Int32
    private typealias PostEventRecord = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32

    private static let mainConnectionID: MainConnectionID? = symbol("SLSMainConnectionID")
    private static let copyManagedDisplaySpaces: CopyManagedDisplaySpaces? = symbol("SLSCopyManagedDisplaySpaces")
    private static let copySpacesForWindows: CopySpacesForWindows? = symbol("SLSCopySpacesForWindows")
    private static let getProcessForPID: GetProcessForPID? = symbol("GetProcessForPID")
    private static let setFrontProcess: SetFrontProcess? = symbol("_SLPSSetFrontProcessWithOptions")
    private static let postEventRecord: PostEventRecord? = symbol("SLPSPostEventRecordTo")

    private static let fullScreenType = 4
    private static let allSpacesMask: Int32 = 7

    /// All Spaces by ID. Desktops are numbered across displays, skipping full-screen Spaces, as Mission Control does.
    static func all() -> [UInt64: Space] {
        guard let mainConnectionID, let copyManagedDisplaySpaces,
              let displays = copyManagedDisplaySpaces(mainConnectionID())?.takeRetainedValue() as? [[String: Any]]
        else { return [:] }
        var spaces: [UInt64: Space] = [:]
        var desktop = 0
        for display in displays {
            let current = ((display["Current Space"] as? [String: Any])?["id64"] as? NSNumber)?.uint64Value
            for info in display["Spaces"] as? [[String: Any]] ?? [] {
                guard let id = (info["id64"] as? NSNumber)?.uint64Value else { continue }
                let label: String
                if (info["type"] as? NSNumber)?.intValue == fullScreenType {
                    label = "Full Screen"
                } else {
                    desktop += 1
                    label = "Desktop \(desktop)"
                }
                spaces[id] = Space(id: id, label: label, order: spaces.count, isCurrent: id == current)
            }
        }
        return spaces
    }

    /// IDs of the Spaces holding each of `pid`'s normal-layer windows, including windows on other Spaces.
    static func windowSpaces(of pid: pid_t) -> [CGWindowID: [UInt64]] {
        guard let mainConnectionID, let copySpacesForWindows,
              let info = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]]
        else { return [:] }
        let connection = mainConnectionID()
        var result: [CGWindowID: [UInt64]] = [:]
        for window in info where (window[kCGWindowOwnerPID as String] as? pid_t) == pid
            && (window[kCGWindowLayer as String] as? Int) == 0 {
            guard let id = window[kCGWindowNumber as String] as? CGWindowID else { continue }
            // Asked one window at a time: given several, SkyLight returns the union of their Spaces.
            let spaces = copySpacesForWindows(connection, allSpacesMask, [id] as CFArray)?.takeRetainedValue()
            result[id] = (spaces as? [NSNumber])?.map(\.uint64Value) ?? []
        }
        return result
    }

    /// Makes the window key and its app frontmost, switching to the window's Space if needed
    /// (an Accessibility raise alone leaves the current Space showing).
    @discardableResult
    static func focus(_ windowID: CGWindowID, of pid: pid_t) -> Bool {
        guard let getProcessForPID, let setFrontProcess, let postEventRecord else { return false }
        var psn = ProcessSerialNumber()
        let userGenerated: UInt32 = 0x200
        guard getProcessForPID(pid, &psn) == noErr,
              setFrontProcess(&psn, windowID, userGenerated) == 0
        else { return false }

        // Synthesized "make key window" event, as the Window Server sends on a click; layout from AltTab.
        var event = [UInt8](repeating: 0, count: 0xf8)
        event[0x04] = 0xf8
        event[0x3a] = 0x10
        withUnsafeBytes(of: windowID) { event.replaceSubrange(0x3c..<0x40, with: $0) }
        for index in 0x20..<0x30 { event[index] = 0xff }
        event[0x08] = 0x01
        _ = postEventRecord(&psn, &event)
        event[0x08] = 0x02
        _ = postEventRecord(&psn, &event)
        return true
    }

    private static func symbol<T>(_ name: String) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) } // RTLD_DEFAULT
    }
}
