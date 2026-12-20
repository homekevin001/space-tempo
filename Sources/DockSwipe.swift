import CoreGraphics
import Foundation

struct DockSwipe {
    // Mark frames posted by Space Tempo so they can pass through the tap
    // without being mistaken for a new physical gesture.
    static let forwardedEvent: Int64 = 0x5350_4143_4554_454d

    let event: CGEvent
    let phase: SwipePhase

    init?(_ event: CGEvent) {
        guard event.type.rawValue == 30,
              event.getIntegerValueField(.eventSourceUnixProcessID) == 0,
              integerField(event, 55) == 30,
              integerField(event, 110) == 23,
              integerField(event, 123) == 1,
              doubleField(event, 138) == 3,
              let phase = SwipePhase(rawValue: integerField(event, 132)),
              integerField(event, 134) == phase.rawValue else { return nil }
        self.event = event
        self.phase = phase
    }

    var progress: Double { doubleField(event, 124) }
    var velocity: Double { doubleField(event, 129) }
    var age: TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return event.timestamp > 0 && event.timestamp < now ? Double(now - event.timestamp) * 1e-9 : 0
    }

    func payload() -> SwipePayload? {
        guard let data = event.data, let payload = SwipePayload(data as Data),
              payload.phase == phase.rawValue,
              equalFixed(payload.progress, -progress) else { return nil }
        return payload
    }

    func replacingVelocity(with target: Double, payload: SwipePayload) -> CGEvent? {
        let speed = (target * 65_536).rounded(.towardZero) / 65_536
        let x = velocity
        let y = doubleField(event, 130)
        guard phase == .ended || phase == .cancelled,
              (0.08...ReleaseProfile.maximumSpeed).contains(abs(speed)), speed * x > 0,
              abs(speed - x) > 1 / 65_536, equalFixed(x, y),
              let xField = payload.records[129], let yField = payload.records[130],
              let rawX = payload.float(xField), let rawY = payload.float(yField),
              equalFixed(rawX, x), equalFixed(rawY, y),
              let hidSpeed = payload.velocityOffset,
              let hidX = payload.fixed(at: hidSpeed), let hidY = payload.fixed(at: hidSpeed + 4),
              equalFixed(hidX, -x), equalFixed(hidY, -y), payload.fixed(at: hidSpeed + 8) == 0
        else { return nil }

        var bytes = payload.bytes
        writeFloat(speed, field: xField, bytes: &bytes)
        writeFloat(speed, field: yField, bytes: &bytes)
        writeFixed(-speed, at: hidSpeed, bytes: &bytes)
        writeFixed(-speed, at: hidSpeed + 4, bytes: &bytes)
        let data = Data(bytes)
        guard let replacement = CGEvent(withDataAllocator: nil, data: data as CFData) else { return nil }
        for field: CGEventField in [.eventSourceUnixProcessID, .eventSourceUserID, .eventSourceGroupID,
                                    .eventSourceUserData, .eventSourceStateID] {
            let identity = event.getIntegerValueField(field)
            replacement.setIntegerValueField(field, value: identity)
            guard replacement.getIntegerValueField(field) == identity else { return nil }
        }
        guard replacement.timestamp == event.timestamp, replacement.location == event.location,
              replacement.flags == event.flags, replacement.type == event.type,
              replacement.data.map({ $0 as Data }) == data,
              equalFixed(doubleField(replacement, 129), speed),
              equalFixed(doubleField(replacement, 130), speed)
        else { return nil }
        return replacement
    }
}

// The Dock event carries the same data at the top level and inside the serialized HID event.
// Validate both encodings before touching either copy.
struct SwipePayload {
    fileprivate struct Record {
        let tag: Int
        let offset: Int
        let length: Int
    }

    fileprivate let bytes: [UInt8]
    fileprivate let records: [Int: Record]
    fileprivate let velocityOffset: Int?
    let sender: UInt64
    let phase: Int64
    let progress: Double

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard (4...4096).contains(bytes.count), bytes.prefix(4).elementsEqual([0, 0, 0, 2]),
              let records = Self.readRecords(bytes), let hid = records[4205], hid.tag == 0, hid.length >= 28,
              let sender = readLE(bytes, hid.offset + 8, 8), sender != 0,
              let attributes = readLE(bytes, hid.offset + 20, 4),
              let count = readLE(bytes, hid.offset + 24, 4),
              attributes <= UInt64(hid.length - 28), count <= 32
        else { return nil }

        let end = hid.offset + hid.length
        var offset = hid.offset + 28 + Int(attributes)
        var gesture: (phase: Int64, progress: Double)?
        var velocityOffset: Int?
        for _ in 0..<Int(count) {
            guard offset + 16 <= end, let size = readLE(bytes, offset, 4), size >= 16,
                  size <= UInt64(end - offset),
                  let type = readLE(bytes, offset + 4, 4),
                  let options = readLE(bytes, offset + 8, 4)
            else { return nil }
            switch type {
            case 23:
                guard gesture == nil, size >= 40,
                      readLE(bytes, offset + 32, 2) == 1, readLE(bytes, offset + 34, 2) == 3,
                      let distance = readFixed(bytes, offset + 36) else { return nil }
                gesture = (Int64((options >> 24) & 255), distance)
            case 9:
                guard velocityOffset == nil, size >= 28 else { return nil }
                velocityOffset = offset + 16
            default:
                break
            }
            offset += Int(size)
        }
        guard let gesture else { return nil }
        self.bytes = bytes
        self.records = records
        self.velocityOffset = velocityOffset
        self.sender = sender
        phase = gesture.phase
        progress = gesture.progress
    }

    private static func readRecords(_ bytes: [UInt8]) -> [Int: Record]? {
        var offset = 4
        var records = [Int: Record]()
        while offset < bytes.count {
            guard offset + 4 <= bytes.count else { return nil }
            let count = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            let kind = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            let tag = kind >> 14
            let length: Int
            switch (tag, count) {
            case (0, 1): length = 8
            case (0, 2...): length = count
            case (1, 1), (3, 1): length = 4
            case (3, 2): length = 8
            default: return nil
            }
            let field = kind & 0x3fff
            let valueStart = offset + 4
            guard valueStart + length <= bytes.count else { return nil }
            if field == 129 || field == 130 || field == 4205 {
                guard records[field] == nil else { return nil }
                records[field] = Record(tag: tag, offset: valueStart, length: length)
            }
            offset = valueStart + length
        }
        return records
    }

    fileprivate func float(_ field: Record) -> Double? {
        guard field.tag == 3, field.length == 4 || field.length == 8 else { return nil }
        var bits: UInt64 = 0
        for offset in field.offset..<(field.offset + field.length) {
            bits = (bits << 8) | UInt64(bytes[offset])
        }
        return field.length == 4 ? Double(Float(bitPattern: UInt32(bits))) : Double(bitPattern: bits)
    }

    fileprivate func fixed(at offset: Int) -> Double? { readFixed(bytes, offset) }
}

private func integerField(_ event: CGEvent, _ field: UInt32) -> Int64 {
    event.getIntegerValueField(CGEventField(rawValue: field)!)
}

private func doubleField(_ event: CGEvent, _ field: UInt32) -> Double {
    event.getDoubleValueField(CGEventField(rawValue: field)!)
}

private func readLE(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> UInt64? {
    guard offset >= 0, (1...8).contains(count), offset + count <= bytes.count else { return nil }
    var result: UInt64 = 0
    for index in 0..<count { result |= UInt64(bytes[offset + index]) << (index * 8) }
    return result
}

private func readFixed(_ bytes: [UInt8], _ offset: Int) -> Double? {
    readLE(bytes, offset, 4).map { Double(Int32(bitPattern: UInt32($0))) / 65_536 }
}

private func equalFixed(_ a: Double, _ b: Double) -> Bool {
    a.isFinite && b.isFinite && abs(a - b) <= max(1 / 65_536, max(abs(a), abs(b)) * 0.000001)
}

private func writeFloat(_ value: Double, field: SwipePayload.Record, bytes: inout [UInt8]) {
    let bits = field.length == 4 ? UInt64(Float(value).bitPattern) : value.bitPattern
    for index in 0..<field.length {
        bytes[field.offset + index] = UInt8(truncatingIfNeeded: bits >> ((field.length - 1 - index) * 8))
    }
}

private func writeFixed(_ value: Double, at offset: Int, bytes: inout [UInt8]) {
    let bits = UInt32(bitPattern: Int32(value * 65_536))
    for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: bits >> (index * 8)) }
}

// Horizontal Dock gestures use logical progress in Quartz and device coordinates
// in the embedded HID record. Both parts must describe a single motion.
struct DockFrame {
    let event: CGEvent
    let companion: CGEvent

    init?(phase: SwipePhase, progress: Double, delta: Double, velocity: Double = 0, at location: CGPoint, natural: Bool, sender: UInt64 = 0) {
        guard progress.isFinite, velocity.isFinite, delta.isFinite, abs(delta) < 32768, abs(progress) < 32768, abs(velocity) < 32768,
              let event = CGEvent(source: nil), let companion = CGEvent(source: nil) else { return nil }
        let tick = mach_absolute_time()
        let terminal = phase == .ended || phase == .cancelled
        event.location = location
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        let value = phase.rawValue
        func integer(_ id: UInt32, _ n: Int64) { event.setIntegerValueField(CGEventField(rawValue: id)!, value: n) }
        func real(_ id: UInt32, _ n: Double) { event.setDoubleValueField(CGEventField(rawValue: id)!, value: n) }
        integer(55, 30)
        integer(110, 23)
        integer(123, 1)
        integer(132, value)
        integer(134, value)
        integer(CGEventField.eventSourceUserData.rawValue, DockSwipe.forwardedEvent)
        real(138, 3)
        real(169, Double(tick))
        real(124, progress)
        real(125, delta)
        real(129, velocity)
        real(130, velocity)
        companion.setIntegerValueField(CGEventField(rawValue: 55)!, value: 29)
        companion.location = location
        self.companion = companion
        if #unavailable(macOS 27.0) { self.event = event; return }

        guard let data = event.data else { return nil }
        var bytes = data as Data
        func put<T: FixedWidthInteger>(_ n: T) {
            var little = n.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        func fixed(_ x: Double) -> Int32 { Int32(((natural ? -x : x) * 65_536).rounded()) }
        bytes.append(contentsOf: [0, terminal ? 96 : 68, 0x10, 0x6d])
        put(tick)
        put(sender)
        put(UInt64(0))
        put(UInt32(terminal ? 2 : 1))
        put(UInt32(40))
        put(UInt32(23))
        put(UInt32(value) << 24)
        put(UInt32(0))
        put(fixed(delta))
        put(UInt32(0))
        put(UInt64(0))
        put(UInt16(1))
        put(UInt16(3))
        put(fixed(progress))
        if terminal {
            put(UInt32(28))
            put(UInt32(9))
            put(UInt32(0))
            put(UInt32(1))
            put(fixed(velocity))
            put(fixed(velocity))
            put(UInt32(0))
        }
        guard let compiled = CGEvent(withDataAllocator: nil, data: bytes as CFData) else { return nil }
        compiled.setIntegerValueField(.eventSourceUserData, value: DockSwipe.forwardedEvent)
        self.event = compiled
    }

    func send(after proxy: CGEventTapProxy?) {
        if let proxy {
            event.tapPostEvent(proxy)
            companion.tapPostEvent(proxy)
        } else {
            event.post(tap: .cgSessionEventTap)
            companion.post(tap: .cgSessionEventTap)
        }
    }
}
