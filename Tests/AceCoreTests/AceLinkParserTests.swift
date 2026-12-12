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
            "host/path",
            "/path",
            "host?foo=bar",
            "host#frag",
            "http://192.168.1.40",
            "192.168.1.40:6878",
            "example.com:6878",
            "host:1:2",
            "[::1]:6878",
            "[example.com]",
            "host name",
            "host\nname",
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
}
