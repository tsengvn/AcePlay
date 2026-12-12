import AceCore
import CryptoKit
import Foundation
import Testing

@Suite("BencodeInfohashExtractor Tests")
struct BencodeInfohashExtractorTests {
    @Test("Extracts exact SHA-1 infohash for standard torrent test vector")
    func extractsKnownTorrentVector() throws {
        // Minimal valid torrent dictionary:
        // info = d6:lengthi12345e4:name8:test.bin12:piece lengthi16384e6:pieces20:01234567890123456789e
        let infoRaw = "d6:lengthi12345e4:name8:test.bin12:piece lengthi16384e6:pieces20:01234567890123456789e"
        let torrent = "d8:announce25:http://tracker.local/test13:creation datei1700000000e4:info\(infoRaw)e"

        // Verified independently via `printf '%s' "$infoRaw" | shasum -a 1`
        let expectedHex = "4de4422902159b455029cf706938c4ef19600ec6"

        let extracted = try BencodeInfohashExtractor.extractInfohash(from: Data(torrent.utf8))
        #expect(extracted == expectedHex)
    }

    @Test("Hashes exact raw byte span without re-encoding non-canonical unsorted info dict")
    func preservesRawByteSpanWithoutReencoding() throws {
        // Intentionally unsorted keys inside 'info' ('z' before 'a')
        let rawUnsortedInfo = "d1:zi1e1:ai-42e1:lli0e0:ee"
        let sortedEquivalentInfo = "d1:ai-42e1:lli0e0:e1:zi1ee"
        let torrent = "d7:comment4:test4:info\(rawUnsortedInfo)e"

        let rawHash = Insecure.SHA1.hash(data: Data(rawUnsortedInfo.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let sortedHash = Insecure.SHA1.hash(data: Data(sortedEquivalentInfo.utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(rawHash != sortedHash)

        let extracted = try BencodeInfohashExtractor.extractInfohash(from: Data(torrent.utf8))
        #expect(extracted == rawHash)
        #expect(extracted != sortedHash)
    }

    @Test("Rejects non-bencode transport data and malformed/adversarial inputs")
    func rejectsMalformedAndAdversarialBencode() {
        let invalidPayloads: [Data] = [
            Data(),                                          // empty
            Data([0x00, 0x01, 0x02, 0x03]),                  // binary non-bencode transport version
            Data("{\"info\":{}}".utf8),                      // JSON instead of bencode
            Data("li1ee".utf8),                              // list instead of dict
            Data("d4:name4:teste".utf8),                     // missing 'info' key
            Data("d4:infod1:ai1e".utf8),                     // unterminated dicts
            Data("d4:infod1:ai12".utf8),                     // truncated integer
            Data("d4:infod1:aiee".utf8),                     // empty integer
            Data("d4:infod1:ai-ee".utf8),                    // minus with no digits
            Data("d4:infod1:ai-0ee".utf8),                   // invalid negative zero
            Data("d4:infod1:ai12xee".utf8),                  // non-digit in integer
            Data("d4:infod-1:a1:bee".utf8),                  // negative byte string length
            Data("d4:info99999:abcde".utf8),                 // oversized byte string
            Data("d4:info9999999999999999999999999:ae".utf8), // integer overflow length
            Data("d4:infoli1e".utf8),                        // unterminated list
            Data(("d4:info" + String(repeating: "l", count: 200) + String(repeating: "e", count: 200) + "e").utf8), // excessive depth
        ]

        for payload in invalidPayloads {
            #expect(throws: AceParseError.self) {
                try BencodeInfohashExtractor.extractInfohash(from: payload)
            }
        }
    }
}
