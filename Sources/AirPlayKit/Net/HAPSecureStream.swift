import CryptoKit
import Foundation
import SyncCastCore

/// HAP session framing over an established TCP stream (after pair-verify / transient
/// pair-setup): each frame is a 2-byte little-endian length (≤ 1024), the ChaCha20-Poly1305
/// ciphertext and its 16-byte tag; the length bytes are the AAD; the nonce is a per-direction
/// 64-bit little-endian frame counter behind four zero bytes.
final class HAPSecureStream: RTSPByteStream {
    static let maxFrame = 1024

    private let inner: RTSPByteStream
    private let writeKey: SymmetricKey
    private let readKey: SymmetricKey
    private let writeLock = NSLock()
    private var writeCounter: UInt64 = 0
    private var readCounter: UInt64 = 0
    private var raw: [UInt8] = []

    init(inner: RTSPByteStream, writeKey: [UInt8], readKey: [UInt8]) {
        self.inner = inner
        self.writeKey = SymmetricKey(data: writeKey)
        self.readKey = SymmetricKey(data: readKey)
    }

    var localAddress: SocketAddress? { inner.localAddress }
    var remoteAddress: SocketAddress? { inner.remoteAddress }
    func peerHasClosed() -> Bool { inner.peerHasClosed() }
    func abort() { inner.abort() }

    static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var n = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 { n[4 + i] = UInt8(truncatingIfNeeded: counter >> (8 * UInt64(i))) }
        return try! ChaChaPoly.Nonce(data: n)
    }

    /// Frames and encrypts `bytes` (exposed for the loopback receiver).
    static func seal(_ bytes: [UInt8], key: SymmetricKey, counter: inout UInt64) throws -> [UInt8] {
        var out: [UInt8] = []
        var offset = 0
        repeat {
            let n = min(maxFrame, bytes.count - offset)
            let aad = [UInt8(n & 0xff), UInt8(n >> 8)]
            let box = try ChaChaPoly.seal(bytes[offset..<(offset + n)], using: key, nonce: nonce(counter), authenticating: aad)
            counter += 1
            out += aad
            out += box.ciphertext
            out += box.tag
            offset += n
        } while offset < bytes.count
        return out
    }

    /// Decrypts every complete frame at the front of `raw` (consumed); nil if none complete.
    static func open(_ raw: inout [UInt8], key: SymmetricKey, counter: inout UInt64) throws -> [UInt8]? {
        var out: [UInt8] = []
        var consumed = 0
        while raw.count - consumed >= 2 {
            let n = Int(raw[consumed]) | Int(raw[consumed + 1]) << 8
            guard n <= maxFrame else { throw AirPlayError.protocolError("encrypted frame of \(n) bytes") }
            let total = 2 + n + 16
            guard raw.count - consumed >= total else { break }
            let aad = Array(raw[consumed..<(consumed + 2)])
            let box = try ChaChaPoly.SealedBox(nonce: nonce(counter), ciphertext: raw[(consumed + 2)..<(consumed + 2 + n)],
                                               tag: raw[(consumed + 2 + n)..<(consumed + total)])
            do {
                out += try ChaChaPoly.open(box, using: key, authenticating: aad)
            } catch {
                throw AirPlayError.protocolError("encrypted frame \(counter) failed authentication")
            }
            counter += 1
            consumed += total
        }
        if consumed > 0 { raw.removeFirst(consumed) }
        return out.isEmpty && consumed == 0 ? nil : out
    }

    func write(_ bytes: [UInt8], deadline: Double) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        try inner.write(try Self.seal(bytes, key: writeKey, counter: &writeCounter), deadline: deadline)
    }

    func read(deadline: Double) throws -> [UInt8] {
        while true {
            if let plain = try Self.open(&raw, key: readKey, counter: &readCounter), !plain.isEmpty { return plain }
            raw += try inner.read(deadline: deadline)
        }
    }
}
