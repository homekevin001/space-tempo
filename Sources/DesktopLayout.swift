import ApplicationServices
import CoreGraphics
import Foundation

struct WorkspaceDisplay {
    let identifier: String
    let ordinarySpaces: Set<UInt64>
    var displayID: CGDirectDisplayID? = nil
}

struct WorkspaceRoute: Equatable {
    let display: String
    let origin: UInt64
    let destination: UInt64
    let width: Double
    var displayID: CGDirectDisplayID? = nil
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
        guard workspace.ordinarySpaces.contains(origin), workspace.ordinarySpaces.contains(destination),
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
        self.copySpaces = unsafeBitCast(copy, to: CopySpaces.self)
    }

    deinit { dlclose(library) }

    private func displayRecords() -> [[String: Any]]? {
        copySpaces(connection())?.takeRetainedValue() as? [[String: Any]]
    }

    func currentSpace(on identifier: String) -> UInt64? {
        let display = displayRecords()?.first { ($0["Display Identifier"] as? String) == identifier }
        return (display?["Current Space"] as? [String: Any])?["id64"]
            .flatMap { ($0 as? NSNumber)?.uint64Value }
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
        let ordinarySpaces = Set(zip(spaces, ids).compactMap { space, id in
            (space["type"] as? NSNumber)?.intValue == 0 ? id : nil
        })
        let workspace = (record["Display Identifier"] as? String).map {
            WorkspaceDisplay(identifier: $0, ordinarySpaces: ordinarySpaces, displayID: display)
        }
        return DesktopLayout(bounds: CGDisplayBounds(display), index: index,
                             spaceIDs: ids, refreshRate: refreshRate, workspace: workspace)
    }
}
