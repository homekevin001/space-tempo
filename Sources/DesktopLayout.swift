import ApplicationServices
import CoreGraphics
import Foundation

struct WorkspaceDisplay {
    let identifier: String
    let supportedSpaces: Set<UInt64>
    var displayID: CGDirectDisplayID? = nil
}

struct WorkspaceRoute: Equatable {
    let display: String
    let origin: UInt64
    let destination: UInt64
    let width: Double
    var displayID: CGDirectDisplayID? = nil
}

struct WorkspaceVisibility: Equatable {
    let current: UInt64
    let visible: Set<UInt64>
}

struct DesktopLayout {
    let bounds: CGRect
    let index: Int
    let spaceIDs: [UInt64]
    let refreshRate: Double
    var workspace: WorkspaceDisplay? = nil

    var count: Int { spaceIDs.count }
    var isAtEdge: Bool { count > 1 && (index == 0 || index == count - 1) }

    func isPastEdge(_ progress: Double) -> Bool {
        guard isAtEdge, progress.isFinite else { return false }
        return index == 0 ? progress < 0 : progress > 0
    }

    func neighbor(for progress: Double) -> UInt64? {
        guard progress.isFinite, progress != 0 else { return nil }
        let neighbor = index + (progress > 0 ? 1 : -1)
        return spaceIDs.indices.contains(neighbor) ? spaceIDs[neighbor] : nil
    }

    func route(direction: Int) -> WorkspaceRoute? {
        guard let workspace, spaceIDs.indices.contains(index),
              let destination = neighbor(for: Double(direction)) else { return nil }
        let origin = spaceIDs[index]
        guard workspace.supportedSpaces.contains(origin), workspace.supportedSpaces.contains(destination),
              bounds.width.isFinite, bounds.width > 0 else { return nil }
        return WorkspaceRoute(display: workspace.identifier, origin: origin, destination: destination,
                              width: Double(bounds.width) * Double(direction), displayID: workspace.displayID)
    }
}

final class DesktopLayoutReader {
    private let queue = DispatchQueue(label: "space-tempo.desktop-layout", qos: .userInitiated)
    private lazy var source = SpaceInventory()

    func read(at point: CGPoint, completion: @escaping (DesktopLayout?) -> Void) {
        queue.async { [self] in
            let layout = source?.read(at: point)
            DispatchQueue.main.async { completion(layout) }
        }
    }
}

final class SpaceInventory {
    typealias Connection = @convention(c) () -> UInt32
    typealias CopySpaces = @convention(c) (UInt32) -> Unmanaged<CFArray>?
    private typealias CopyVisibleSpaces = @convention(c) (UInt32, Int32) -> Unmanaged<CFArray>?
    private typealias IsAnimating = @convention(c) (UInt32, CFString) -> Bool
    private static let fullscreenSpaceType = 4
    private let library: UnsafeMutableRawPointer
    private let connection: Connection
    private let copySpaces: CopySpaces
    private let copyVisibleSpaces: CopyVisibleSpaces?
    private let isAnimating: IsAnimating?

    init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let connection = dlsym(library, "SLSMainConnectionID"),
              let copy = dlsym(library, "SLSCopyManagedDisplaySpaces") else {
            dlclose(library)
            return nil
        }
        self.library = library
        self.connection = unsafeBitCast(connection, to: Connection.self)
        self.copySpaces = unsafeBitCast(copy, to: CopySpaces.self)
        copyVisibleSpaces = dlsym(library, "SLSCopySpaces").map { unsafeBitCast($0, to: CopyVisibleSpaces.self) }
        isAnimating = dlsym(library, "SLSManagedDisplayIsAnimating").map { unsafeBitCast($0, to: IsAnimating.self) }
    }

    deinit { dlclose(library) }

    private func displayRecords() -> [[String: Any]]? {
        copySpaces(connection())?.takeRetainedValue() as? [[String: Any]]
    }

    private func displayRecord(on identifier: String) -> [String: Any]? {
        displayRecords()?.first { ($0["Display Identifier"] as? String) == identifier }
    }

    func currentSpace(on identifier: String) -> UInt64? {
        (displayRecord(on: identifier)?["Current Space"] as? [String: Any])?["id64"]
            .flatMap { ($0 as? NSNumber)?.uint64Value }
    }

    var canCheckVisibility: Bool { copyVisibleSpaces != nil && isAnimating != nil }

    func settledVisibility(on identifier: String) -> WorkspaceVisibility? {
        // A Space can still be composited after another Space becomes current.
        let visibleSelector: Int32 = 5
        let cid = connection()
        guard let copyVisibleSpaces, let isAnimating,
              let visible = copyVisibleSpaces(cid, visibleSelector)?.takeRetainedValue() as? [NSNumber],
              let display = displayRecord(on: identifier),
              let current = display["Current Space"] as? [String: Any],
              let selected = (current["id64"] as? NSNumber)?.uint64Value,
              let spaces = display["Spaces"] as? [[String: Any]],
              !isAnimating(cid, identifier as CFString) else { return nil }
        let assigned = Set(spaces.compactMap { ($0["id64"] as? NSNumber)?.uint64Value })
        let shown = assigned.intersection(visible.map(\.uint64Value))
        guard assigned.contains(selected), !shown.isEmpty else { return nil }
        return WorkspaceVisibility(current: selected, visible: shown)
    }

    func fullscreenApplicationPID(on identifier: String, selected spaceID: UInt64) -> pid_t? {
        guard let display = displayRecord(on: identifier),
              let current = display["Current Space"] as? [String: Any],
              (current["id64"] as? NSNumber)?.uint64Value == spaceID,
              (current["type"] as? NSNumber)?.intValue == Self.fullscreenSpaceType,
              let spaces = display["Spaces"] as? [[String: Any]],
              let space = spaces.first(where: { ($0["id64"] as? NSNumber)?.uint64Value == spaceID }) else { return nil }
        return Self.fullscreenApplicationPID(in: space)
    }

    private static func fullscreenApplicationPID(in space: [String: Any]) -> pid_t? {
        guard (space["type"] as? NSNumber)?.intValue == fullscreenSpaceType,
              let pid = (space["pid"] as? NSNumber)?.int32Value, pid > 0,
              let layout = space["TileLayoutManager"] as? [String: Any],
              let tiles = layout["TileSpaces"] as? [Any], tiles.count == 1 else { return nil }
        return pid
    }

    static func workspaceDisplay(in displays: ArraySlice<CGDirectDisplayID>,
                                 mirrorSource: (CGDirectDisplayID) -> CGDirectDisplayID) -> CGDirectDisplayID? {
        let sources = Set(displays.map { display in
            let source = mirrorSource(display)
            return source == kCGNullDirectDisplay ? display : source
        })
        return sources.count == 1 ? sources.first : nil
    }

    func read(at point: CGPoint) -> DesktopLayout? {
        var matches: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 0, nil, &matches) == .success, matches > 0 else { return nil }
        var hits = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(matches))
        guard CGGetDisplaysWithPoint(point, matches, &hits, &matches) == .success,
              Int(matches) <= hits.count,
              let display = Self.workspaceDisplay(in: hits.prefix(Int(matches)), mirrorSource: CGDisplayMirrorsDisplay),
              CGDisplayIsActive(display) != 0,
              let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
              let key = CFUUIDCreateString(nil, uuid) as String?,
              let displays = displayRecords()
        else { return nil }

        let record = displays.first { ($0["Display Identifier"] as? String) == key }
        let primary = display == CGMainDisplayID() && displays.count == 1 ? displays.first : nil
        guard let record = record ?? primary,
              let current = (record["Current Space"] as? [String: Any])?["id64"] as? NSNumber,
              let spaces = record["Spaces"] as? [[String: Any]], spaces.count >= 2
        else { return nil }
        let ids = spaces.compactMap { ($0["id64"] as? NSNumber)?.uint64Value }
        guard ids.count == spaces.count, Set(ids).count == ids.count,
              let index = ids.firstIndex(of: current.uint64Value) else { return nil }
        let refreshRate = CGDisplayCopyDisplayMode(display)?.refreshRate ?? 0
        let supportedSpaces = Set(zip(spaces, ids).compactMap { space, id in
            let isDesktop = (space["type"] as? NSNumber)?.intValue == 0
            return isDesktop || Self.fullscreenApplicationPID(in: space) != nil ? id : nil
        })
        let workspace = (record["Display Identifier"] as? String).flatMap { identifier -> WorkspaceDisplay? in
            guard canCheckVisibility else { return nil }
            return WorkspaceDisplay(identifier: identifier, supportedSpaces: supportedSpaces, displayID: display)
        }
        return DesktopLayout(bounds: CGDisplayBounds(display), index: index,
                             spaceIDs: ids, refreshRate: refreshRate, workspace: workspace)
    }
}
