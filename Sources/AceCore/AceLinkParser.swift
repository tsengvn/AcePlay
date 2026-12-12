import Darwin
import Foundation

public enum AceLinkParser {
    public static func parse(_ raw: String) throws -> AceStreamSource {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AceParseError.emptyInput
        }

        if containsDisallowedControlCharacters(trimmed) {
            throw AceParseError.invalidContentID("Input contains control characters")
        }

        let lowercased = trimmed.lowercased()

        // acestream://<40-hex>
        if lowercased.hasPrefix("acestream://") {
            let value = String(trimmed.dropFirst("acestream://".count))
            guard isValidHex40(value) else {
                throw AceParseError.invalidContentID(trimmed)
            }
            return .contentID(value.lowercased())
        }

        // infohash:<40-hex>
        if lowercased.hasPrefix("infohash:") {
            let value = String(trimmed.dropFirst("infohash:".count))
            guard isValidHex40(value) else {
                throw AceParseError.invalidContentID(trimmed)
            }
            return .infohash(value.lowercased())
        }

        // magnet:?xt=urn:btih:...
        if lowercased.hasPrefix("magnet:") {
            guard isValidMagnetURI(trimmed) else {
                throw AceParseError.invalidMagnet(trimmed)
            }
            return .magnet(trimmed)
        }

        // file:// URL — only allow local .acelive files
        if lowercased.hasPrefix("file://") {
            guard let url = URL(string: trimmed),
                  url.isFileURL,
                  !url.path.isEmpty,
                  url.host == nil || url.host?.isEmpty == true || url.host?.lowercased() == "localhost",
                  url.pathExtension.lowercased() == "acelive"
            else {
                throw AceParseError.unsupportedScheme("file")
            }
            return .localFile(url)
        }

        // http:// or https:// transport URL
        if lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://") {
            guard let components = URLComponents(string: trimmed),
                  let scheme = components.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = components.host,
                  !host.isEmpty,
                  let url = components.url
            else {
                throw AceParseError.invalidTransportData(trimmed)
            }
            return .transportURL(url)
        }

        // Local filesystem path (.acelive only)
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expandedPath = trimmed.hasPrefix("~/")
                ? (trimmed as NSString).expandingTildeInPath
                : trimmed
            let fileURL = URL(fileURLWithPath: expandedPath)
            guard fileURL.pathExtension.lowercased() == "acelive" else {
                throw AceParseError.unsupportedScheme("file")
            }
            return .localFile(fileURL)
        }

        // Reject any other explicit URI scheme (e.g. lavfi://, javascript:, ftp://, av://)
        if let scheme = extractExplicitScheme(from: trimmed) {
            throw AceParseError.unsupportedScheme(scheme.lowercased())
        }

        // Bare 40-char hex content ID
        if isValidHex40(trimmed) {
            return .contentID(trimmed.lowercased())
        }

        throw AceParseError.invalidContentID(trimmed)
    }

    public static func validateRemoteHost(_ host: String) throws -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AceParseError.invalidRemoteHost(host)
        }

        if containsDisallowedControlCharacters(trimmed)
            || trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
        {
            throw AceParseError.invalidRemoteHost(host)
        }

        let forbiddenCharacters: [Character] = ["/", "\\", "@", "?", "#", "%"]
        if trimmed.contains("://") || trimmed.contains(where: { forbiddenCharacters.contains($0) }) {
            throw AceParseError.invalidRemoteHost(host)
        }

        // Bracketed IPv6 literal, e.g. [::1] or [2001:db8::1]
        if trimmed.hasPrefix("[") || trimmed.hasSuffix("]") {
            guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]"), trimmed.count > 2 else {
                throw AceParseError.invalidRemoteHost(host)
            }
            let inner = String(trimmed.dropFirst().dropLast())
            guard isValidIPv6(inner) else {
                throw AceParseError.invalidRemoteHost(host)
            }
            return trimmed
        }

        // Unbracketed colons: only allow if it's a valid IPv6 literal (not host:port or host:1:2)
        if trimmed.contains(":") {
            guard isValidIPv6(trimmed) else {
                throw AceParseError.invalidRemoteHost(host)
            }
            return "[\(trimmed)]"
        }

        // IPv4 literal
        if isValidIPv4(trimmed) {
            return trimmed
        }

        // DNS hostname
        if isValidDNSHostname(trimmed) {
            return trimmed
        }

        throw AceParseError.invalidRemoteHost(host)
    }

    public static func percentEncodeQueryValue(_ value: String) -> String {
        let hexTable: [UInt8] = Array("0123456789ABCDEF".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(value.utf8.count)

        for byte in value.utf8 {
            if isRFC3986Unreserved(byte) {
                output.append(byte)
            } else {
                output.append(0x25) // '%'
                output.append(hexTable[Int(byte >> 4)])
                output.append(hexTable[Int(byte & 0x0F)])
            }
        }

        return String(decoding: output, as: UTF8.self)
    }

    // MARK: - Private Helpers

    private static func isRFC3986Unreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A, // A-Z
             0x61...0x7A, // a-z
             0x30...0x39, // 0-9
             0x2D,        // -
             0x2E,        // .
             0x5F,        // _
             0x7E:        // ~
            return true
        default:
            return false
        }
    }

    private static func containsDisallowedControlCharacters(_ string: String) -> Bool {
        string.unicodeScalars.contains { scalar in
            CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.newlines.contains(scalar)
        }
    }

    private static func isValidHex40(_ value: String) -> Bool {
        guard value.utf8.count == 40 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)      // 0-9
                || (byte >= 0x41 && byte <= 0x46) // A-F
                || (byte >= 0x61 && byte <= 0x66) // a-f
        }
    }

    private static func isValidBase32Hash32(_ value: String) -> Bool {
        guard value.utf8.count == 32 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 0x41 && byte <= 0x5A)      // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x32 && byte <= 0x37) // 2-7
        }
    }

    private static func isValidMagnetURI(_ value: String) -> Bool {
        guard value.lowercased().hasPrefix("magnet:?") else { return false }
        let query = value.dropFirst("magnet:?".count)
        guard !query.isEmpty else { return false }

        for part in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard let eqIdx = part.firstIndex(of: "=") else { continue }
            let key = part[..<eqIdx].lowercased()
            guard key == "xt" else { continue }

            let rawVal = String(part[part.index(after: eqIdx)...])
            let decodedVal = rawVal.removingPercentEncoding ?? rawVal
            let lowerVal = decodedVal.lowercased()
            if lowerVal.hasPrefix("urn:btih:") {
                let hash = String(decodedVal.dropFirst("urn:btih:".count))
                if isValidHex40(hash) || isValidBase32Hash32(hash) {
                    return true
                }
            }
        }
        return false
    }

    private static func extractExplicitScheme(from value: String) -> String? {
        guard let colonIdx = value.firstIndex(of: ":") else { return nil }
        let scheme = String(value[..<colonIdx])
        guard let first = scheme.utf8.first, isASCIIAlpha(first) else { return nil }
        let validScheme = scheme.utf8.allSatisfy { byte in
            isASCIIAlpha(byte)
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x2B // '+'
                || byte == 0x2D // '-'
                || byte == 0x2E // '.'
        }
        return validScheme ? scheme : nil
    }

    private static func isASCIIAlpha(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func isValidIPv4(_ value: String) -> Bool {
        var addr = in_addr()
        return value.withCString { cstr in
            inet_pton(AF_INET, cstr, &addr) == 1
        }
    }

    private static func isValidIPv6(_ value: String) -> Bool {
        var addr = in6_addr()
        return value.withCString { cstr in
            inet_pton(AF_INET6, cstr, &addr) == 1
        }
    }

    private static func isValidDNSHostname(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 253 else { return false }

        // Reject leading or trailing dots (except single trailing dot for FQDN? Keep strict: reject empty labels)
        let candidate = value.hasSuffix(".") ? String(value.dropLast()) : value
        guard !candidate.isEmpty, !candidate.hasPrefix(".") else { return false }

        let labels = candidate.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }

        for label in labels {
            let bytes = Array(label.utf8)
            guard !bytes.isEmpty, bytes.count <= 63 else { return false }
            guard isASCIIAlphaNum(bytes[0]), isASCIIAlphaNum(bytes[bytes.count - 1]) else {
                return false
            }
            for byte in bytes {
                guard isASCIIAlphaNum(byte) || byte == 0x2D else { // '-'
                    return false
                }
            }
        }

        // Reject all-numeric last label (prevents bogus IPv4 like 999.999.999.999 or 1.2.3)
        if let lastLabel = labels.last,
           lastLabel.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
        {
            return false
        }

        return true
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        isASCIIAlpha(byte) || (byte >= 0x30 && byte <= 0x39)
    }
}
