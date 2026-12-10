import Foundation

enum FPAdmission: Equatable, Sendable {
    case upload
    case staged
    case refused
}

enum FPFileCompleteness: Equatable, Sendable {
    case complete
    case truncated
    case unknown
}

struct FPMediaTypes: Equatable, Sendable {
    static let knownExtensions: [String] = [
        ".3fr", ".ari", ".arw", ".avif", ".bmp", ".cap", ".cin", ".cr2", ".cr3", ".crw",
        ".dcr", ".dng", ".erf", ".fff", ".gif", ".heic", ".heif", ".hif", ".iiq", ".insp",
        ".jp2", ".jpe", ".jpeg", ".jpg", ".jxl", ".k25", ".kdc", ".mrw", ".nef", ".nrw",
        ".orf", ".ori", ".pef", ".png", ".psd", ".raf", ".raw", ".rw2", ".rwl", ".sr2",
        ".srf", ".srw", ".svg", ".tif", ".tiff", ".webp", ".x3f",
        ".3gp", ".3gpp", ".avi", ".flv", ".insv", ".m2t", ".m2ts", ".m4v", ".mkv", ".mov",
        ".mp4", ".mpe", ".mpeg", ".mpg", ".mts", ".vob", ".webm", ".wmv",
    ]

    static let `default` = FPMediaTypes(extensions: knownExtensions)

    let extensions: Set<String>

    init(extensions: [String]) {
        self.extensions = Set(extensions.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { return nil }
            return trimmed.hasPrefix(".") ? trimmed : ".\(trimmed)"
        })
    }

    init(imageExtensions: [String], videoExtensions: [String]) {
        self.init(extensions: imageExtensions + videoExtensions)
    }

    func accepts(_ filename: String) -> Bool {
        guard let dot = filename.lastIndex(of: "."), dot > filename.startIndex else {
            return false
        }
        let ext = String(filename[dot...]).lowercased()
        return extensions.contains(ext)
    }

    func admission(for filename: String) -> FPAdmission {
        if filename.caseInsensitiveCompare(".DS_Store") == .orderedSame {
            return .refused
        }
        if filename.hasPrefix("._") {
            return .refused
        }
        if accepts(filename) {
            return .upload
        }
        if isTemporaryName(filename) {
            return .staged
        }
        return .refused
    }

    private func isTemporaryName(_ filename: String) -> Bool {
        if filename.hasPrefix(".goutputstream-") {
            return true
        }
        guard filename.hasPrefix(".") else { return false }
        let inner = String(filename.dropFirst())
        guard let dot = inner.lastIndex(of: ".") else { return false }
        let base = String(inner[..<dot])
        let suffix = String(inner[inner.index(after: dot)...])
        return suffix.count == 6
            && suffix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
            && accepts(base)
            && !base.hasPrefix("._")
    }
}

/// Pure Swift-Prüfung der Aufnahme-Zulässigkeit und strukturellen Datei-Vollständigkeit.
enum ImmichFileProviderUploadValidator {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let pngIENDChunk: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
    private static let matroskaHeader: [UInt8] = [0x1A, 0x45, 0xDF, 0xA3]
    private static let matroskaSegment: [UInt8] = [0x18, 0x53, 0x80, 0x67]

    static func admission(for filename: String, mediaTypes: FPMediaTypes = .default) -> FPAdmission {
        mediaTypes.admission(for: filename)
    }

    static func completeness(ofFileAt url: URL) throws -> FPFileCompleteness {
        let reader = try FileByteReader(url: url)
        return try completeness(using: reader)
    }

    static func completeness(of data: Data) -> FPFileCompleteness {
        let reader = DataByteReader(data: data)
        return (try? completeness(using: reader)) ?? .unknown
    }

    private static func completeness(using reader: RandomAccessByteSource) throws -> FPFileCompleteness {
        let length = reader.length
        let head = try reader.readBytes(at: 0, count: min(Int(min(length, 12)), 12))
        let bytes = [UInt8](head)

        if bytes.starts(with: [0xFF, 0xD8]) {
            let full = try reader.readAll()
            return jpegCompleteness([UInt8](full))
        }
        if bytes.starts(with: pngSignature) {
            let tailCount = min(length, 64 * 1024)
            let tail = try tailBytes(reader: reader, length: length, count: tailCount)
            let hasIEND = containsSubsequence(tail, pattern: pngIENDChunk)
            return hasIEND ? .complete : .truncated
        }
        if bytes.starts(with: Array("GIF8".utf8)) {
            let tail = try tailBytes(reader: reader, length: length, count: 1)
            return tail == [0x3B] ? .complete : .truncated
        }
        if bytes.count == 12 && bytes.starts(with: Array("RIFF".utf8)) {
            let declared = UInt64(littleEndianUInt32(bytes, at: 4)) + 8
            return length >= declared ? .complete : .truncated
        }
        if bytes.count >= 8 && Array(bytes[4..<8]) == Array("ftyp".utf8) {
            return try isoMediaCompleteness(reader: reader, length: length)
        }
        if bytes.count >= 6 && bytes.starts(with: Array("BM".utf8)) {
            let declared = UInt64(littleEndianUInt32(bytes, at: 2))
            if declared == 0 {
                return .unknown
            }
            return length >= declared ? .complete : .truncated
        }
        if bytes.starts(with: matroskaHeader) {
            return try matroskaCompleteness(reader: reader, length: length)
        }
        if bytes.count >= 8 && isTIFF(bytes) {
            return try tiffCompleteness(reader: reader, length: length, head: bytes)
        }
        return .unknown
    }

    // MARK: - Formate

    private static func jpegCompleteness(_ bytes: [UInt8]) -> FPFileCompleteness {
        var position = 2
        while position + 4 <= bytes.count {
            guard bytes[position] == 0xFF else {
                return .truncated
            }
            let marker = bytes[position + 1]
            switch marker {
            case 0xD9:
                return .complete
            case 0xFF:
                position += 1
            case 0x01, 0xD0...0xD7:
                position += 2
            default:
                let segment = Int(UInt16(bytes[position + 2]) << 8 | UInt16(bytes[position + 3]))
                position += 2 + segment
                if marker == 0xDA {
                    while position + 1 < bytes.count {
                        if bytes[position] == 0xFF {
                            let next = bytes[position + 1]
                            if next != 0x00 && !(0xD0...0xD7).contains(next) {
                                break
                            }
                        }
                        position += 1
                    }
                }
            }
        }
        if bytes.count >= 2,
           position + 2 == bytes.count,
           bytes[position] == 0xFF,
           bytes[position + 1] == 0xD9 {
            return .complete
        }
        return .truncated
    }

    private static func isoMediaCompleteness(reader: RandomAccessByteSource, length: UInt64) throws -> FPFileCompleteness {
        var position: UInt64 = 0
        var indexWhole = false
        var mediaWhole = false

        while position < length {
            if length - position < 8 {
                return .truncated
            }
            let headerData = try reader.readBytes(at: position, count: Int(min(16, length - position)))
            let header = [UInt8](headerData)
            guard header.count >= 8 else { return .truncated }

            let size = UInt64(bigEndianUInt32(header, at: 0))
            let boxLength: UInt64
            switch size {
            case 0:
                return .complete
            case 1:
                guard header.count >= 16 else { return .truncated }
                boxLength = bigEndianUInt64(header, at: 8)
            default:
                boxLength = size
            }

            if boxLength < 8 {
                return .unknown
            }
            let (next, overflow) = position.addingReportingOverflow(boxLength)
            guard !overflow && next <= length else {
                return .truncated
            }
            position = next

            let boxType = Array(header[4..<8])
            if boxType == Array("moov".utf8) || boxType == Array("meta".utf8) {
                indexWhole = true
            } else if boxType == Array("mdat".utf8) {
                mediaWhole = true
            }
            if indexWhole && mediaWhole {
                return .complete
            }
        }
        return .complete
    }

    private static func ebmlNumber(_ bytes: [UInt8], at index: Int) -> (value: UInt64, nextIndex: Int, isUnknown: Bool)? {
        guard index < bytes.count else { return nil }
        let first = bytes[index]
        guard first != 0 else { return nil }
        let width = first.leadingZeroBitCount + 1
        guard width <= 8, bytes.count >= index + width else { return nil }

        var value = UInt64(first) & (0xFF >> width)
        for offset in 1..<width {
            value = (value << 8) | UInt64(bytes[index + offset])
        }
        let allOnesMask: UInt64 = (width == 8) ? (UInt64.max >> 8) : ((1 << (7 * width)) - 1)
        let isUnknown = (value == allOnesMask)
        return (value, index + width, isUnknown)
    }

    private static func matroskaCompleteness(reader: RandomAccessByteSource, length: UInt64) throws -> FPFileCompleteness {
        let headCount = Int(min(length, 4096))
        guard let head = try readAt(reader: reader, length: length, offset: 0, count: headCount) else {
            return .unknown
        }
        let unreadable: FPFileCompleteness = (length <= 4096) ? .truncated : .unknown

        guard let headerField = ebmlNumber(head, at: 4),
              headerField.value <= UInt64(Int.max) else {
            return unreadable
        }
        let headerSize = Int(headerField.value)
        let (segment, overflow) = headerField.nextIndex.addingReportingOverflow(headerSize)
        guard !overflow, head.count >= segment + 4 else {
            return unreadable
        }
        guard Array(head[segment..<(segment + 4)]) == matroskaSegment else {
            return .unknown
        }
        guard let segmentField = ebmlNumber(head, at: segment + 4) else {
            return unreadable
        }
        if segmentField.isUnknown {
            return .unknown
        }
        let (declaredEnd, endOverflow) = UInt64(segmentField.nextIndex).addingReportingOverflow(segmentField.value)
        if endOverflow {
            return .truncated
        }
        return declaredEnd <= length ? .complete : .truncated
    }

    private static func isTIFF(_ head: [UInt8]) -> Bool {
        guard head.count >= 4 else { return false }
        let magic: UInt16
        if head[0] == UInt8(ascii: "I") && head[1] == UInt8(ascii: "I") {
            magic = littleEndianUInt16(head, at: 2)
        } else if head[0] == UInt8(ascii: "M") && head[1] == UInt8(ascii: "M") {
            magic = bigEndianUInt16(head, at: 2)
        } else {
            return false
        }
        return magic == 42 || magic == 0x4F52 || magic == 0x5352 || magic == 0x0055
    }

    private static func tiffCompleteness(
        reader: RandomAccessByteSource,
        length: UInt64,
        head: [UInt8]
    ) throws -> FPFileCompleteness {
        let little = head[0] == UInt8(ascii: "I")
        func readShort(_ bytes: [UInt8], at idx: Int) -> UInt16 {
            little ? littleEndianUInt16(bytes, at: idx) : bigEndianUInt16(bytes, at: idx)
        }
        func readLong(_ bytes: [UInt8], at idx: Int) -> UInt32 {
            little ? littleEndianUInt32(bytes, at: idx) : bigEndianUInt32(bytes, at: idx)
        }

        let directoryLimit = 64
        var pending: [UInt64] = [UInt64(readLong(head, at: 4))]
        var visited = Set<UInt64>()
        var pointsToData = false

        while let offset = pending.popLast() {
            if offset == 0 || visited.count >= directoryLimit || !visited.insert(offset).inserted {
                continue
            }
            guard let countBytes = try readAt(reader: reader, length: length, offset: offset, count: 2) else {
                return .truncated
            }
            let entries = Int(readShort(countBytes, at: 0))
            let tableByteCount = entries * 12 + 4
            guard let table = try readAt(reader: reader, length: length, offset: offset + 2, count: tableByteCount) else {
                return .truncated
            }

            var values: [UInt16: [UInt64]] = [:]
            for entryIndex in 0..<entries {
                let base = entryIndex * 12
                let entry = Array(table[base..<(base + 12)])
                let tag = readShort(entry, at: 0)
                guard [273, 279, 324, 325, 330, 513, 514].contains(tag) else {
                    continue
                }
                let fieldType = readShort(entry, at: 2)
                let width: UInt64
                switch fieldType {
                case 3:
                    width = 2
                case 4, 13:
                    width = 4
                default:
                    continue
                }
                let count = UInt64(readLong(entry, at: 4))
                if count == 0 || count > (1 << 20) {
                    continue
                }
                let byteLen = count * width
                let data: [UInt8]
                if byteLen <= 4 {
                    data = Array(entry[8..<12])
                } else {
                    let valueOffset = UInt64(readLong(entry, at: 8))
                    guard byteLen <= UInt64(Int.max),
                          let fetched = try readAt(reader: reader, length: length, offset: valueOffset, count: Int(byteLen)) else {
                        return .truncated
                    }
                    data = fetched
                }

                var parsed: [UInt64] = []
                parsed.reserveCapacity(Int(count))
                for idx in 0..<Int(count) {
                    if width == 2 {
                        parsed.append(UInt64(readShort(data, at: idx * 2)))
                    } else {
                        parsed.append(UInt64(readLong(data, at: idx * 4)))
                    }
                }
                values[tag] = parsed
            }

            for (startsTag, sizesTag) in [(UInt16(273), UInt16(279)), (324, 325), (513, 514)] {
                guard let starts = values[startsTag], let sizes = values[sizesTag] else { continue }
                for (start, size) in zip(starts, sizes) {
                    pointsToData = true
                    let (end, overflow) = start.addingReportingOverflow(size)
                    if overflow || end > length {
                        return .truncated
                    }
                }
            }

            if let subIFDs = values.removeValue(forKey: 330) {
                pending.append(contentsOf: subIFDs)
            }
            pending.append(UInt64(readLong(table, at: entries * 12)))
        }

        return pointsToData ? .complete : .unknown
    }

    // MARK: - Byte-Helfer

    private static func readAt(
        reader: RandomAccessByteSource,
        length: UInt64,
        offset: UInt64,
        count: Int
    ) throws -> [UInt8]? {
        guard count >= 0 else { return nil }
        let (end, overflow) = offset.addingReportingOverflow(UInt64(count))
        guard !overflow && end <= length else {
            return nil
        }
        let data = try reader.readBytes(at: offset, count: count)
        guard data.count == count else { return nil }
        return [UInt8](data)
    }

    private static func tailBytes(
        reader: RandomAccessByteSource,
        length: UInt64,
        count: UInt64
    ) throws -> [UInt8] {
        guard count > 0, length >= count, count <= UInt64(Int.max) else {
            return []
        }
        let data = try reader.readBytes(at: length - count, count: Int(count))
        return [UInt8](data)
    }

    private static func containsSubsequence(_ haystack: [UInt8], pattern: [UInt8]) -> Bool {
        guard !pattern.isEmpty, haystack.count >= pattern.count else { return false }
        let limit = haystack.count - pattern.count
        for index in 0...limit where haystack[index] == pattern[0] {
            var matched = true
            for offset in 1..<pattern.count {
                if haystack[index + offset] != pattern[offset] {
                    matched = false
                    break
                }
            }
            if matched { return true }
        }
        return false
    }

    private static func littleEndianUInt16(_ bytes: [UInt8], at index: Int) -> UInt16 {
        UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
    }

    private static func bigEndianUInt16(_ bytes: [UInt8], at index: Int) -> UInt16 {
        (UInt16(bytes[index]) << 8) | UInt16(bytes[index + 1])
    }

    private static func littleEndianUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
        UInt32(bytes[index])
            | (UInt32(bytes[index + 1]) << 8)
            | (UInt32(bytes[index + 2]) << 16)
            | (UInt32(bytes[index + 3]) << 24)
    }

    private static func bigEndianUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (UInt32(bytes[index]) << 24)
            | (UInt32(bytes[index + 1]) << 16)
            | (UInt32(bytes[index + 2]) << 8)
            | UInt32(bytes[index + 3])
    }

    private static func bigEndianUInt64(_ bytes: [UInt8], at index: Int) -> UInt64 {
        var result: UInt64 = 0
        for offset in 0..<8 {
            result = (result << 8) | UInt64(bytes[index + offset])
        }
        return result
    }
}

private protocol RandomAccessByteSource {
    var length: UInt64 { get }
    func readBytes(at offset: UInt64, count: Int) throws -> Data
    func readAll() throws -> Data
}

private struct DataByteReader: RandomAccessByteSource {
    let data: Data
    var length: UInt64 { UInt64(data.count) }

    func readBytes(at offset: UInt64, count: Int) throws -> Data {
        let start = Int(offset)
        let end = min(data.count, start + count)
        guard start >= 0, start <= data.count, end >= start else { return Data() }
        return data.subdata(in: start..<end)
    }

    func readAll() throws -> Data {
        data
    }
}

private final class FileByteReader: RandomAccessByteSource {
    private let handle: FileHandle
    let length: UInt64

    init(url: URL) throws {
        self.handle = try FileHandle(forReadingFrom: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        self.length = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    }

    deinit {
        try? handle.close()
    }

    func readBytes(at offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }

    func readAll() throws -> Data {
        try handle.seek(toOffset: 0)
        return try handle.readToEnd() ?? Data()
    }
}
