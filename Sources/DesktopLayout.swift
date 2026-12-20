import ApplicationServices
import Foundation
import CoreGraphics

struct DesktopLayout {
    let bounds: CGRect
    var index: Int
    let spaceIDs: [UInt64]
    let refreshRate: Double
    var displayID: CGDirectDisplayID = kCGNullDirectDisplay

    var count: Int { spaceIDs.count }
    var isAtEdge: Bool { count > 1 && (index == 0 || index == count - 1) }
    // Dock measures a full swipe against the entire row, including the last desktop.
    var progressPerSpace: Double { Double(count) / Double(max(1, count - 1)) }

    func isPastEdge(_ progress: Double) -> Bool {
        guard isAtEdge, progress.isFinite else { return false }
        return index == 0 ? progress < 0 : progress > 0
    }

    func neighbor(for progress: Double) -> UInt64? {
        guard progress.isFinite, progress != 0 else { return nil }
        let neighbor = index + (progress > 0 ? 1 : -1)
        return spaceIDs.indices.contains(neighbor) ? spaceIDs[neighbor] : nil
    }

    func matches(_ other: Self) -> Bool {
        displayID == other.displayID && spaceIDs == other.spaceIDs
    }

    func remainingDistance(to index: Int, translation: (UInt64) -> Double) -> Double? {
        guard count > 1, spaceIDs.indices.contains(index), bounds.width > 0 else { return nil }
        let neighbor = index == 0 ? 1 : index - 1
        let offset = translation(spaceIDs[index])
        guard offset.isFinite else { return nil }
        let pitch = (translation(spaceIDs[neighbor]) - offset) / Double(index - neighbor)
        guard (bounds.width...bounds.width * 1.2).contains(pitch) else { return nil }
        return -offset / pitch * progressPerSpace
    }
}

final class DesktopLayoutReader {
    private let queue = DispatchQueue(label: "space-tempo.desktop-layout", qos: .userInitiated)
    private lazy var source = SpaceInventory()
    private(set) var layouts: [DesktopLayout] = []
    private var updating = false
    private var requested = false

    // Only the main run loop touches the cache. WindowServer reads never run in the tap.
    func refresh(discard: Bool = false) {
        if discard { layouts.removeAll() }
        if updating { requested = true; return }
        updating = true
        queue.async { [self] in
            let result = source?.readAll() ?? []
            DispatchQueue.main.async { [self] in
                updating = false
                if requested {
                    requested = false
                    refresh()
                } else {
                    layouts = result
                }
            }
        }
    }

    func layout(at point: CGPoint) -> DesktopLayout? {
        let matches = layouts.filter { $0.bounds.contains(point) }
        return matches.count == 1 ? matches.first : nil
    }

    // The Space selection notification can follow the next gesture's begin.
    func landed(on index: Int, in layout: DesktopLayout) {
        guard let i = layouts.firstIndex(where: { $0.matches(layout) }),
              layout.spaceIDs.indices.contains(index) else { return }
        layouts[i].index = index
    }
}

final class SpaceInventory {
    typealias Connection = @convention(c) () -> UInt32
    typealias CopySpaces = @convention(c) (UInt32) -> Unmanaged<CFArray>?
    private let library: UnsafeMutableRawPointer
    private let connection: Connection
    private let copySpaces: CopySpaces

    init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let connection = dlsym(library, "SLSMainConnectionID"),
              let copy = dlsym(library, "SLSCopyManagedDisplaySpaces") else {
            dlclose(library)
            return nil
        }
        self.library = library
        self.connection = unsafeBitCast(connection, to: Connection.self)
        copySpaces = unsafeBitCast(copy, to: CopySpaces.self)
    }

    deinit { dlclose(library) }

    static func workspaceDisplay(in displays: ArraySlice<CGDirectDisplayID>,
                                 mirrorSource: (CGDirectDisplayID) -> CGDirectDisplayID) -> CGDirectDisplayID? {
        let sources = Set(displays.map { display in
            let source = mirrorSource(display)
            return source == kCGNullDirectDisplay ? display : source
        })
        return sources.count == 1 ? sources.first : nil
    }

    func readAll() -> [DesktopLayout] {
        guard let records = copySpaces(connection())?.takeRetainedValue() as? [[String: Any]] else { return [] }
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        var seen = Set<CGDirectDisplayID>()
        return displays.prefix(Int(count)).compactMap { id in
            guard let display = Self.workspaceDisplay(in: [id], mirrorSource: CGDisplayMirrorsDisplay),
                  seen.insert(display).inserted,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
                  let key = CFUUIDCreateString(nil, uuid) as String? else { return nil }
            let identified = records.first { ($0["Display Identifier"] as? String) == key }
            let primary = display == CGMainDisplayID() && records.count == 1 ? records.first : nil
            guard let record = identified ?? primary,
                  let current = (record["Current Space"] as? [String: Any])?["id64"] as? NSNumber,
                  let spaces = record["Spaces"] as? [[String: Any]], spaces.count > 1 else { return nil }
            let ids = spaces.compactMap { ($0["id64"] as? NSNumber)?.uint64Value }
            guard ids.count == spaces.count, Set(ids).count == ids.count,
                  let index = ids.firstIndex(of: current.uint64Value) else { return nil }
            return DesktopLayout(bounds: CGDisplayBounds(display), index: index, spaceIDs: ids,
                                 refreshRate: CGDisplayCopyDisplayMode(display)?.refreshRate ?? 0, displayID: display)
        }
    }
}
