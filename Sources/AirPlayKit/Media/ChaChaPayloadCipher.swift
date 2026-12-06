import CryptoKit
import Foundation

/// AirPlay 2 realtime audio (stream type 96) payload encryption: ChaCha20-Poly1305 with the
/// 32-byte `shk` key sent in the stream SETUP. The AAD is the RTP timestamp and SSRC (header
/// bytes 4…11); the nonce is four zero bytes plus a 64-bit little-endian packet counter, and
/// the counter's 8 bytes follow the tag at the end of the packet:
///
///     RTP header (12) ‖ ciphertext (n) ‖ tag (16) ‖ nonce counter (8)
///
/// Real-time safe (runs on the sender thread): no allocation, no locks.
final class ChaChaPayloadCipher: AudioPayloadCipher {
    private let aead: ChaCha20Poly1305InPlace
    private var counter: UInt64 = 0
    private let nonce = UnsafeMutablePointer<UInt8>.allocate(capacity: 12)

    init(key: [UInt8]) {
        aead = ChaCha20Poly1305InPlace(key: key)
        nonce.initialize(repeating: 0, count: 12)
    }

    deinit { nonce.deallocate() }

    var overhead: Int { 24 }

    func encrypt(payload: UnsafeMutablePointer<UInt8>, count: Int, header: UnsafePointer<UInt8>) -> Int {
        var c = counter
        counter &+= 1
        for i in 0..<8 {
            nonce[4 + i] = UInt8(truncatingIfNeeded: c)
            c >>= 8
        }
        aead.seal(payload, count: count, nonce: nonce, aad: header + 4, aadCount: 8, tag: payload + count)
        for i in 0..<8 { payload[count + 16 + i] = nonce[4 + i] }
        return count + 24
    }

    /// Receiver side (loopback test), deliberately through CryptoKit rather than the in-place
    /// implementation above: `packet` is the whole UDP payload; returns the plaintext.
    static func open(packet: [UInt8], key: [UInt8]) -> [UInt8]? {
        guard packet.count >= 12 + 24 else { return nil }
        let n = packet.count - 12 - 24
        let nonce = [0, 0, 0, 0] + Array(packet[(packet.count - 8)...])
        guard let cryptoNonce = try? ChaChaPoly.Nonce(data: nonce),
              let box = try? ChaChaPoly.SealedBox(nonce: cryptoNonce, ciphertext: packet[12..<(12 + n)],
                                                  tag: packet[(12 + n)..<(12 + n + 16)]),
              let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: packet[4..<12]) else {
            return nil
        }
        return Array(plain)
    }
}
