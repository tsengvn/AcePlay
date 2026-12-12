import CryptoKit
import Foundation

public enum BencodeInfohashExtractor {
    private static let maxNestingDepth = 128
    private static let infoKeyBytes: [UInt8] = Array("info".utf8)

    public static func extractInfohash(from data: Data) throws -> String {
        try data.withUnsafeBytes { rawBuffer -> String in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            guard !bytes.isEmpty else {
                throw AceParseError.invalidTransportData("Transport data is empty")
            }
            guard bytes[0] == 0x64 else { // 'd'
                throw AceParseError.invalidTransportData(
                    "Unsupported transport file format: does not begin with a bencode dictionary"
                )
            }

            var index = 1
            var infoRange: Range<Int>?

            while index < bytes.count {
                if bytes[index] == 0x65 { // 'e'
                    index += 1
                    guard let range = infoRange else {
                        throw AceParseError.invalidTransportData("Missing 'info' key in top-level dictionary")
                    }
                    let slice = UnsafeRawBufferPointer(rebasing: rawBuffer[range])
                    let digest = Insecure.SHA1.hash(data: slice)
                    return formatLowercaseHex(digest)
                }

                let keyRange = try parseByteString(bytes: bytes, index: &index)
                let valueStart = index
                try skipValue(bytes: bytes, index: &index, depth: 1)
                let valueEnd = index

                if infoRange == nil, matchesInfoKey(bytes: bytes, range: keyRange) {
                    infoRange = valueStart..<valueEnd
                }
            }

            throw AceParseError.invalidTransportData("Unterminated top-level bencode dictionary")
        }
    }

    // MARK: - Private Bencode Parser

    private static func matchesInfoKey(bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> Bool {
        guard range.count == infoKeyBytes.count else { return false }
        for offset in 0..<infoKeyBytes.count {
            if bytes[range.lowerBound + offset] != infoKeyBytes[offset] {
                return false
            }
        }
        return true
    }

    private static func skipValue(
        bytes: UnsafeBufferPointer<UInt8>,
        index: inout Int,
        depth: Int
    ) throws {
        guard depth <= maxNestingDepth else {
            throw AceParseError.invalidTransportData("Maximum bencode nesting depth exceeded")
        }
        guard index < bytes.count else {
            throw AceParseError.invalidTransportData("Unexpected end of bencode data")
        }

        let token = bytes[index]
        switch token {
        case 0x69: // 'i' -> integer
            try parseInteger(bytes: bytes, index: &index)
        case 0x6C: // 'l' -> list
            index += 1
            while index < bytes.count {
                if bytes[index] == 0x65 { // 'e'
                    index += 1
                    return
                }
                try skipValue(bytes: bytes, index: &index, depth: depth + 1)
            }
            throw AceParseError.invalidTransportData("Unterminated bencode list")
        case 0x64: // 'd' -> dictionary
            index += 1
            while index < bytes.count {
                if bytes[index] == 0x65 { // 'e'
                    index += 1
                    return
                }
                _ = try parseByteString(bytes: bytes, index: &index)
                try skipValue(bytes: bytes, index: &index, depth: depth + 1)
            }
            throw AceParseError.invalidTransportData("Unterminated bencode dictionary")
        case 0x30...0x39: // '0'...'9' -> byte string
            _ = try parseByteString(bytes: bytes, index: &index)
        default:
            throw AceParseError.invalidTransportData("Unexpected bencode token byte 0x\(String(token, radix: 16))")
        }
    }

    private static func parseByteString(
        bytes: UnsafeBufferPointer<UInt8>,
        index: inout Int
    ) throws -> Range<Int> {
        guard index < bytes.count else {
            throw AceParseError.invalidTransportData("Unexpected end of data while reading byte string")
        }

        let firstByte = bytes[index]
        guard firstByte >= 0x30 && firstByte <= 0x39 else {
            throw AceParseError.invalidTransportData("Invalid byte string length prefix")
        }

        var length = 0
        var digitCount = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x3A { // ':'
                index += 1
                guard digitCount > 0 else {
                    throw AceParseError.invalidTransportData("Empty byte string length")
                }
                let remaining = bytes.count - index
                guard length >= 0 && length <= remaining else {
                    throw AceParseError.invalidTransportData("Byte string length exceeds remaining data")
                }
                let start = index
                index += length
                return start..<index
            }

            guard byte >= 0x30 && byte <= 0x39 else {
                throw AceParseError.invalidTransportData("Non-digit character in byte string length")
            }

            let digit = Int(byte - 0x30)
            let (mul, mulOverflow) = length.multipliedReportingOverflow(by: 10)
            guard !mulOverflow else {
                throw AceParseError.invalidTransportData("Byte string length overflow")
            }
            let (sum, addOverflow) = mul.addingReportingOverflow(digit)
            guard !addOverflow else {
                throw AceParseError.invalidTransportData("Byte string length overflow")
            }
            length = sum
            digitCount += 1
            index += 1
        }

        throw AceParseError.invalidTransportData("Unterminated byte string length prefix")
    }

    private static func parseInteger(
        bytes: UnsafeBufferPointer<UInt8>,
        index: inout Int
    ) throws {
        // Consume 'i'
        index += 1
        guard index < bytes.count else {
            throw AceParseError.invalidTransportData("Truncated bencode integer")
        }

        var isNegative = false
        if bytes[index] == 0x2D { // '-'
            isNegative = true
            index += 1
            guard index < bytes.count else {
                throw AceParseError.invalidTransportData("Truncated negative bencode integer")
            }
        }

        let digitsStart = index
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x65 { // 'e'
                let digitCount = index - digitsStart
                guard digitCount > 0 else {
                    throw AceParseError.invalidTransportData("Empty bencode integer")
                }
                if isNegative && digitCount == 1 && bytes[digitsStart] == 0x30 {
                    throw AceParseError.invalidTransportData("Invalid negative zero bencode integer")
                }
                index += 1
                return
            }

            guard byte >= 0x30 && byte <= 0x39 else {
                throw AceParseError.invalidTransportData("Invalid character in bencode integer")
            }
            index += 1
        }

        throw AceParseError.invalidTransportData("Unterminated bencode integer")
    }

    private static func formatLowercaseHex(_ digest: Insecure.SHA1Digest) -> String {
        let hexTable: [UInt8] = Array("0123456789abcdef".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(40)
        for byte in digest {
            output.append(hexTable[Int(byte >> 4)])
            output.append(hexTable[Int(byte & 0x0F)])
        }
        return String(decoding: output, as: UTF8.self)
    }
}
