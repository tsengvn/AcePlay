import AceCore
import Foundation
import Testing

@Suite("AceLinkParser Tests")
struct AceLinkParserTests {
    private let sampleHexUpper = "0123456789ABCDEF0123456789ABCDEF01234567"
    private let sampleHexLower = "0123456789abcdef0123456789abcdef01234567"
    private let sampleBase32 = "MFRGGZDFMZTWQ2LKNNWG23TPOBYXE43U"

    @Test("Parses valid acestream://, bare hex, and infohash: inputs")
    func parsesContentIDsAndInfohashes() throws {
        let fromScheme = try AceLinkParser.parse("  ACESTREAM://\(sampleHexUpper) \n")
        #expect(fromScheme == .contentID(sampleHexLower))

        let fromBare = try AceLinkParser.parse("\t\(sampleHexUpper)\r\n")
        #expect(fromBare == .contentID(sampleHexLower))

        let fromInfohash = try AceLinkParser.parse("infohash:\(sampleHexUpper)")
        #expect(fromInfohash == .infohash(sampleHexLower))
    }

    @Test("Parses valid magnet URIs with 40-hex and 32-base32 btih")
    func parsesValidMagnets() throws {
        let hexMagnet = "magnet:?xt=urn:btih:\(sampleHexUpper)&dn=Live+Sports#HD&tr=http://tracker.example/announce?a=1%202"
        #expect(try AceLinkParser.parse(" \(hexMagnet) ") == .magnet(hexMagnet))

        let base32Magnet = "magnet:?dn=Channel&xt=urn:btih:\(sampleBase32)&tr=udp://tracker.example:80"
        #expect(try AceLinkParser.parse(base32Magnet) == .magnet(base32Magnet))
    }

    @Test("Parses valid HTTP/HTTPS transport URLs and local .acelive files")
    func parsesTransportURLsAndLocalFiles() throws {
        let httpSource = try AceLinkParser.parse("http://192.168.1.50:8080/live/ch1.acelive")
        #expect(httpSource == .transportURL(URL(string: "http://192.168.1.50:8080/live/ch1.acelive")!))

        let httpsSource = try AceLinkParser.parse("https://streams.example.com/match.acelive?token=abc")
        #expect(httpsSource == .transportURL(URL(string: "https://streams.example.com/match.acelive?token=abc")!))

        let pathSource = try AceLinkParser.parse("/tmp/channel.acelive")
        #expect(pathSource == .localFile(URL(fileURLWithPath: "/tmp/channel.acelive")))

        let fileURLSource = try AceLinkParser.parse("file:///tmp/channel.ACELIVE")
        #expect(fileURLSource == .localFile(URL(string: "file:///tmp/channel.ACELIVE")!))
    }

    @Test("Rejects empty, control-char, invalid hex, invalid magnet, and unsafe schemes")
    func rejectsAdversarialAndMalformedInputs() {
        #expect(throws: AceParseError.emptyInput) {
            try AceLinkParser.parse("   \n\t  ")
        }

        // Internal control characters
        for bad in [
            "acestream://\(sampleHexLower)\n\(sampleHexLower)",
            "http://example.com/stream\r\nX-Injected: 1",
            "\(sampleHexLower)\u{0000}",
            "magnet:?xt=urn:btih:\(sampleHexLower)\t&dn=bad",
            "acestream://\(sampleHexLower)\u{001B}",
        ] {
            #expect(throws: AceParseError.self) {
                try AceLinkParser.parse(bad)
            }
        }

        // Invalid hex lengths & non-hex characters
        for badID in [
            "acestream://\(String(sampleHexLower.dropLast()))", // 39 chars
            "acestream://\(sampleHexLower)a",                   // 41 chars
            "acestream://\(String(repeating: "g", count: 40))", // non-hex
            "infohash:1234",
            String(sampleHexLower.dropLast()),
            "\(sampleHexLower)0",
            "not-a-valid-stream",
        ] {
            #expect(throws: AceParseError.self) {
                try AceLinkParser.parse(badID)
            }
        }

        // Invalid magnets
        for badMagnet in [
            "magnet:?",
            "magnet:?dn=NoHash",
            "magnet:?xt=urn:sha1:\(sampleHexLower)",
            "magnet:?xt=urn:btih:short",
            "magnet:?xt=urn:btih:11111111111111111111111111111111", // '1' invalid in RFC 4648 base32
        ] {
            #expect(throws: AceParseError.self) {
                try AceLinkParser.parse(badMagnet)
            }
        }

        // Unsupported schemes and non-.acelive local files
        for badScheme in [
            "file:///etc/passwd",
            "file:///tmp/movie.mp4",
            "/etc/passwd",
            "lavfi://testsrc",
            "javascript:alert(1)",
            "av://avfoundation:0",
            "ytdl://https://example.com",
            "ftp://example.com/stream.acelive",
        ] {
            #expect(throws: AceParseError.self) {
                try AceLinkParser.parse(badScheme)
            }
        }

        // Missing host on http/https
        #expect(throws: AceParseError.self) {
            try AceLinkParser.parse("http://")
        }
        #expect(throws: AceParseError.self) {
            try AceLinkParser.parse("https:///only-path")
        }
    }

    @Test("Percent-encodes RFC 3986 query values including +, &, #, %")
    func percentEncodesQueryValuesStrictly() {
        let unreserved = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        #expect(AceLinkParser.percentEncodeQueryValue(unreserved) == unreserved)

        let specials = "+&#%= :/?@"
        #expect(AceLinkParser.percentEncodeQueryValue(specials) == "%2B%26%23%25%3D%20%3A%2F%3F%40")

        let magnet = "magnet:?xt=urn:btih:\(sampleHexLower)&tr=http://t.co/a+b#c%20d"
        let encoded = AceLinkParser.percentEncodeQueryValue(magnet)
        #expect(!encoded.contains("+"))
        #expect(!encoded.contains("&"))
        #expect(!encoded.contains("#"))
        #expect(encoded.contains("%26tr%3D"))
        #expect(encoded.contains("%2B"))
        #expect(encoded.contains("%23"))
        #expect(encoded.contains("%2520"))
    }

    @Test("Validates remote hosts and rejects injection payloads")
    func validatesRemoteHost() throws {
        #expect(try AceLinkParser.validateRemoteHost(" 192.168.1.40 ") == "192.168.1.40")
        #expect(try AceLinkParser.validateRemoteHost("127.0.0.1") == "127.0.0.1")
        #expect(try AceLinkParser.validateRemoteHost("localhost") == "localhost")
        #expect(try AceLinkParser.validateRemoteHost("ace-box.local") == "ace-box.local")
        #expect(try AceLinkParser.validateRemoteHost("[::1]") == "[::1]")
        #expect(try AceLinkParser.validateRemoteHost("::1") == "[::1]")
        #expect(try AceLinkParser.validateRemoteHost("2001:db8::1") == "[2001:db8::1]")

        // Every validated host builds a valid URL via URLComponents.host
        for validInput in ["192.168.1.40", "ace.local", "[::1]", "::1"] {
            let validated = try AceLinkParser.validateRemoteHost(validInput)
            var components = URLComponents()
            components.scheme = "http"
            components.host = validated
            components.port = 6878
            #expect(components.url != nil)
        }

        for invalidHost in [
            "",
            "   ",
            "evil@host",
            "evil@127.0.0.1",
            "host/path",
            "127.0.0.1/path",
            "/path",
            "host?foo=bar",
            "host#frag",
            "http://192.168.1.40",
            "192.168.1.40:6878",
            "127.0.0.1:6878:9999",
            "example.com:6878",
            "host:1:2",
            "[::1]:6878",
            "[2001:db8::1]/path",
            "[example.com]",
            "host name",
            "host\nname",
            "127.0.0.1\r\nX-Injected: 1",
            "127.0.0.1\u{0000}",
            "127.0.0.1\\path",
            "999.999.999.999",
            "-invalid.local",
            "invalid-.local",
            "bad..host",
        ] {
            #expect(throws: AceParseError.invalidRemoteHost(invalidHost)) {
                try AceLinkParser.validateRemoteHost(invalidHost)
            }
        }
    }

    @Test("Adversarial fuzzing: control chars, scheme smuggling, mixed-case hex, base32 magnets, and IPv6 hosts (E16, E27)")
    func adversarialLinkParserFuzzing() throws {
        // Mixed-case 40-hex normalization across all three hex entry points
        let mixedHex = "aBcDeF0123456789AbCdEf0123456789aBcDeF01"
        let expectedLower = "abcdef0123456789abcdef0123456789abcdef01"
        #expect(try AceLinkParser.parse(mixedHex) == .contentID(expectedLower))
        #expect(try AceLinkParser.parse("AcEsTrEaM://\(mixedHex)") == .contentID(expectedLower))
        #expect(try AceLinkParser.parse("InFoHaSh:\(mixedHex)") == .infohash(expectedLower))

        // 32-char base32 magnet containing &tr=, +, #, and % (both uppercase and lowercase base32)
        let base32Magnet = "magnet:?xt=urn:btih:\(sampleBase32)&dn=A+B+C&tr=http://tracker.example/announce?p=1+2%203#live"
        #expect(try AceLinkParser.parse(base32Magnet) == .magnet(base32Magnet))

        let lowerBase32Magnet = "magnet:?xt=urn:btih:\(sampleBase32.lowercased())&tr=udp://t.example:80/a+b%2F#ch1"
        #expect(try AceLinkParser.parse(lowerBase32Magnet) == .magnet(lowerBase32Magnet))

        let encodedBase32Magnet = AceLinkParser.percentEncodeQueryValue(base32Magnet)
        #expect(!encodedBase32Magnet.contains("+"))
        #expect(!encodedBase32Magnet.contains("&"))
        #expect(!encodedBase32Magnet.contains("#"))
        #expect(encodedBase32Magnet.contains("%26tr%3D"))
        #expect(encodedBase32Magnet.contains("%2B"))
        #expect(encodedBase32Magnet.contains("%23"))
        #expect(encodedBase32Magnet.contains("%2520"))

        // Reject invalid base32 lengths and out-of-alphabet digits (0, 1, 8, 9)
        for badBase32 in [
            "magnet:?xt=urn:btih:\(String(sampleBase32.dropLast()))",   // 31 chars
            "magnet:?xt=urn:btih:\(sampleBase32)A",                     // 33 chars
            "magnet:?xt=urn:btih:00000000000000000000000000000000",     // '0' invalid in base32
            "magnet:?xt=urn:btih:88888888888888888888888888888888",     // '8' invalid in base32
            "magnet:?xt=urn:btih:99999999999999999999999999999999",     // '9' invalid in base32
        ] {
            #expect(throws: AceParseError.self) {
                try AceLinkParser.parse(badBase32)
            }
        }

        // Control character smuggling (\r, \n, \0, BEL, DEL) across all accepted formats
        for controlPayload in [
            "acestream://\(sampleHexLower)\r\(sampleHexLower)",
            "acestream://\u{0000}\(sampleHexLower)",
            "\u{0000}\(sampleHexLower)",
            "\(sampleHexLower)\r\n\(sampleHexLower)",
            "infohash:\(sampleHexLower)\u{0000}",
            "infohash:\(sampleHexLower)\rfoo",
            "magnet:?xt=urn:btih:\(sampleBase32)&tr=http://t.co\r\nX-Hdr:1",
            "magnet:?xt=urn:btih:\(sampleBase32)\u{0000}",
            "http://example.com/a.acelive\u{0000}",
            "http://example.com/a\rb.acelive",
            "http://example.com/a\nb.acelive",
            "file:///tmp/a\u{0000}.acelive",
            "/tmp/stream\u{007F}.acelive",
            "/tmp/stream\u{0007}.acelive",
        ] {
            #expect(throws: AceParseError.self) {
                try AceLinkParser.parse(controlPayload)
            }
        }

        // Explicit scheme smuggling (mixed case, remote file:// host, data:, lavfi://, av://, javascript:)
        for smuggled in [
            "javascript:alert(1)",
            "JAVASCRIPT:alert(1)",
            "lavfi://testsrc",
            "LaVfI://testsrc=duration=10",
            "av://avfoundation:0",
            "AV://avfoundation:0",
            "file:///etc/passwd",
            "file://evil.com/path/stream.acelive",
            "data:text/plain;base64,SGVsbG8=",
            "ytdl://https://example.com/live",
        ] {
            #expect(throws: AceParseError.self) {
                try AceLinkParser.parse(smuggled)
            }
        }

        // Valid IPv6 normalization ([fe80::1], [2001:db8::1])
        #expect(try AceLinkParser.validateRemoteHost("fe80::1") == "[fe80::1]")
        #expect(try AceLinkParser.validateRemoteHost("[fe80::1]") == "[fe80::1]")
        #expect(try AceLinkParser.validateRemoteHost("2001:db8::1") == "[2001:db8::1]")
        #expect(try AceLinkParser.validateRemoteHost("[2001:db8::1]") == "[2001:db8::1]")
    }
}
