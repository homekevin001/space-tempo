import CoreGraphics
import Foundation

struct DockSwipe {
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

    func closeWithoutMotion() {
        // Complete the input sequence without giving Dock an independent desktop animation.
        event.setIntegerValueField(CGEventField(rawValue: 123)!, value: 0)
    }

    func payload() -> SwipePayload? {
        guard let data = event.data, let payload = SwipePayload(data as Data),
              payload.phase == phase.rawValue,
              equalFixed(payload.progress, -progress) else { return nil }
        return payload
    }

    func applying(_ profile: ReleaseProfile, payload: SwipePayload) -> CGEvent? {
        guard let speed = profile.velocity(phase: phase, progress: progress, original: velocity) else { return nil }
        return replacingVelocity(with: speed, payload: payload)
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
