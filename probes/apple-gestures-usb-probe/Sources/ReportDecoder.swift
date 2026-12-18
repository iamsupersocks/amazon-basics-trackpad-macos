enum ProbeLayout {
    static let vendorID = 0x248a
    static let productID = 0x8278
    static let mouseInterfaceNumber = 0
    static let touchInterfaceNumber = 1
    static let expectedInterfaceClass = 3
    static let expectedInterfaceSubclass = 1
    static let expectedInterfaceProtocol = 2
    static let mouseEndpointAddress: UInt8 = 0x82
    static let touchEndpointAddress: UInt8 = 0x84
    static let mouseMaxPacketSize = 8
    static let touchMaxPacketSize = 64
    static let mouseReportDescriptorLength = 52
    static let touchReportDescriptorLength = 581
    static let mouseReportLength = 4
    static let touchReportID: UInt8 = 0x04
    static let touchReportLength = 30
    static let slotCount = 5
    static let slotStride = 5
    static let firstSlotOffset = 1
    static let scanTimeOffset = 26
    static let contactCountOffset = 28
    static let buttonOffset = 29
    static let maximumX = 1973
    static let maximumY = 1458
    static let maximumInputLineLength = 4096
}

struct TouchContact: Equatable, Sendable {
    let slot: Int
    let contactID: Int
    let confidence: Bool
    let tip: Bool
    let positionX: Int
    let positionY: Int
}

struct TouchReport: Equatable, Sendable {
    let reportedContacts: [TouchContact]
    let scanTime: Int
    let buttonPressed: Bool

    var activeContacts: [TouchContact] {
        reportedContacts.filter { contact in contact.tip }
    }
}

struct MouseReport: Equatable, Sendable {
    let buttons: UInt8
    let deltaX: Int
    let deltaY: Int
    let wheel: Int
}

enum DecodedReport: Equatable, Sendable {
    case mouse(MouseReport)
    case touch(TouchReport)
}

enum ReportRejection: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyInput
    case inputTooLong(Int)
    case oddHexDigitCount(Int)
    case invalidHexCharacter(Character)
    case unexpectedLength(Int)
    case unexpectedReportID(UInt8)
    case contactCountOutOfRange(Int)
    case reservedFlagBits(slot: Int, flags: UInt8)
    case coordinateOutOfRange(slot: Int, positionX: Int, positionY: Int)
    case duplicateContactID(Int)
    case unusedSlotNotEmpty(slot: Int)
    case reservedButtonBits(UInt8)

    var description: String {
        switch self {
        case .emptyInput:
            return "empty input"
        case .inputTooLong(let length):
            return "input too long (\(length) characters)"
        case .oddHexDigitCount(let count):
            return "odd hex digit count \(count)"
        case .invalidHexCharacter(let character):
            return "invalid hex character \"\(character)\""
        case .unexpectedLength(let length):
            return "unexpected report length \(length)"
        case .unexpectedReportID(let reportID):
            return "unexpected report id \(HexCodec.number(reportID, digits: 2))"
        case .contactCountOutOfRange(let count):
            return "contact count \(count) above \(ProbeLayout.slotCount) slots"
        case .reservedFlagBits(let slot, let flags):
            return "reserved flag bits set in slot \(slot) flags \(HexCodec.number(flags, digits: 2))"
        case .coordinateOutOfRange(let slot, let positionX, let positionY):
            return "coordinate out of range in slot \(slot) x=\(positionX) y=\(positionY)"
        case .duplicateContactID(let contactID):
            return "duplicate contact id \(contactID)"
        case .unusedSlotNotEmpty(let slot):
            return "slot \(slot) beyond contact count is not empty"
        case .reservedButtonBits(let value):
            return "reserved button bits set \(HexCodec.number(value, digits: 2))"
        }
    }
}

enum HexCodec {
    static let digitTable: [Character] = Array("0123456789abcdef")

    static func parse(_ text: String) throws(ReportRejection) -> [UInt8] {
        guard text.count <= ProbeLayout.maximumInputLineLength else {
            throw .inputTooLong(text.count)
        }
        var nibbles: [UInt8] = []
        for character in text {
            if character == " " || character == "\t" || character == "\r" {
                continue
            }
            guard character.isASCII, let value = character.hexDigitValue else {
                throw .invalidHexCharacter(character)
            }
            nibbles.append(UInt8(value))
        }
        guard !nibbles.isEmpty else {
            throw .emptyInput
        }
        guard nibbles.count % 2 == 0 else {
            throw .oddHexDigitCount(nibbles.count)
        }
        return stride(from: 0, to: nibbles.count, by: 2).map { position in
            nibbles[position] << 4 | nibbles[position + 1]
        }
    }

    static func format(_ bytes: [UInt8]) -> String {
        var output = ""
        for (position, byte) in bytes.enumerated() {
            if position > 0 {
                output.append(" ")
            }
            output.append(digitTable[Int(byte >> 4)])
            output.append(digitTable[Int(byte & 0x0f)])
        }
        return output
    }

    static func compact(_ bytes: [UInt8]) -> String {
        var output = ""
        output.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            output.append(digitTable[Int(byte >> 4)])
            output.append(digitTable[Int(byte & 0x0f)])
        }
        return output
    }

    static func number<Value: BinaryInteger>(_ value: Value, digits: Int) -> String {
        let raw = String(value, radix: 16)
        return "0x" + String(repeating: "0", count: max(0, digits - raw.count)) + raw
    }
}

enum ReportDecoder {
    static func decodeMouse(_ bytes: [UInt8]) throws(ReportRejection) -> MouseReport {
        guard bytes.count == ProbeLayout.mouseReportLength else {
            throw .unexpectedLength(bytes.count)
        }
        return MouseReport(
            buttons: bytes[0],
            deltaX: Int(Int8(bitPattern: bytes[1])),
            deltaY: Int(Int8(bitPattern: bytes[2])),
            wheel: Int(Int8(bitPattern: bytes[3]))
        )
    }

    static func decodeTouch(_ bytes: [UInt8]) throws(ReportRejection) -> TouchReport {
        guard bytes.count == ProbeLayout.touchReportLength else {
            throw .unexpectedLength(bytes.count)
        }
        guard bytes[0] == ProbeLayout.touchReportID else {
            throw .unexpectedReportID(bytes[0])
        }
        let reportedCount = Int(bytes[ProbeLayout.contactCountOffset])
        guard reportedCount <= ProbeLayout.slotCount else {
            throw .contactCountOutOfRange(reportedCount)
        }
        let buttonByte = bytes[ProbeLayout.buttonOffset]
        guard buttonByte & 0xfe == 0 else {
            throw .reservedButtonBits(buttonByte)
        }
        var contacts: [TouchContact] = []
        var seenContactIDs = Set<Int>()
        for slot in 0..<ProbeLayout.slotCount {
            let base = ProbeLayout.firstSlotOffset + ProbeLayout.slotStride * slot
            if slot >= reportedCount {
                let slotBytes = bytes[base..<(base + ProbeLayout.slotStride)]
                guard slotBytes.allSatisfy({ byte in byte == 0 }) else {
                    throw .unusedSlotNotEmpty(slot: slot)
                }
                continue
            }
            let flags = bytes[base]
            guard flags & 0xe0 == 0 else {
                throw .reservedFlagBits(slot: slot, flags: flags)
            }
            let contactID = Int((flags >> 2) & 0x07)
            let positionX = Int(bytes[base + 1]) | Int(bytes[base + 2]) << 8
            let positionY = Int(bytes[base + 3]) | Int(bytes[base + 4]) << 8
            guard positionX <= ProbeLayout.maximumX, positionY <= ProbeLayout.maximumY else {
                throw .coordinateOutOfRange(slot: slot, positionX: positionX, positionY: positionY)
            }
            guard seenContactIDs.insert(contactID).inserted else {
                throw .duplicateContactID(contactID)
            }
            contacts.append(TouchContact(
                slot: slot,
                contactID: contactID,
                confidence: flags & 0x01 != 0,
                tip: flags & 0x02 != 0,
                positionX: positionX,
                positionY: positionY
            ))
        }
        let scanTime = Int(bytes[ProbeLayout.scanTimeOffset]) | Int(bytes[ProbeLayout.scanTimeOffset + 1]) << 8
        return TouchReport(reportedContacts: contacts, scanTime: scanTime, buttonPressed: buttonByte & 0x01 != 0)
    }

    static func decodeStandalone(_ bytes: [UInt8]) throws(ReportRejection) -> DecodedReport {
        switch bytes.count {
        case ProbeLayout.mouseReportLength:
            return .mouse(try decodeMouse(bytes))
        case ProbeLayout.touchReportLength:
            return .touch(try decodeTouch(bytes))
        default:
            throw .unexpectedLength(bytes.count)
        }
    }

    static func describe(_ report: DecodedReport) -> String {
        switch report {
        case .mouse(let mouse):
            return "mouse buttons=\(HexCodec.number(mouse.buttons, digits: 2)) dx=\(mouse.deltaX) dy=\(mouse.deltaY) wheel=\(mouse.wheel)"
        case .touch(let touch):
            let contactText = touch.reportedContacts.map { contact in
                "id\(contact.contactID) tip=\(contact.tip ? 1 : 0) conf=\(contact.confidence ? 1 : 0) x=\(contact.positionX) y=\(contact.positionY)"
            }.joined(separator: "; ")
            return "touch reported=\(touch.reportedContacts.count) active=\(touch.activeContacts.count) button=\(touch.buttonPressed ? 1 : 0) scan=\(touch.scanTime) contacts=[\(contactText)]"
        }
    }
}
