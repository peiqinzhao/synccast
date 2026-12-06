import CryptoKit
import Foundation
import SyncCastCore

/// Known-answer tests for the AirPlay 2 crypto building blocks. Published vectors where they
/// exist (RFC 5054 SRP, RFC 8439 ChaCha20-Poly1305, RFC 7748 X25519, RFC 8032 Ed25519,
/// RFC 5869 HKDF); for the HAP-specific combinations (SRP-6a with SHA-512 and the 3072-bit
/// group, HKDF-SHA-512 with the HAP labels) values computed with independent implementations
/// (Python `srptools` 1.0 and `cryptography`), noted per case. Returns the number of failures.
enum AirPlay2KnownAnswers {
    static func run(_ check: (Bool, String) -> Void) {
        func hex(_ s: String) -> [UInt8] { [UInt8](hexString: s.filter { !$0.isWhitespace })! }

        // ---- BigUInt sanity
        do {
            let m = MontgomeryModulus(BigUInt(1_000_000_007))
            check(m.pow(BigUInt(2), BigUInt(1_000_000_006)) == BigUInt(1), "BigUInt: Fermat 2^(p−1) ≡ 1 mod 1e9+7 (Montgomery modexp)")
            let a = BigUInt(hex: "123456789abcdef0fedcba9876543210")!, b = BigUInt(hex: "0fedcba987654321")!
            check((a * b).description == "0121fa00ad77d7423212849961ef529ccdeec6cd7a44a410"
                  && ((a + b) - b) == a, "BigUInt: 128×64-bit product and add/sub round trip")
        }

        // ---- SRP: RFC 5054 Appendix B (1024-bit group, SHA-1)
        do {
            let p = SRPParameters(group: .rfc5054_1024, hash: .sha1, username: "alice", password: "password123")
            let salt = hex("BEB25379D1A8581EB5A727673A2441EE")
            let g = SRPGroup.rfc5054_1024
            check(p.k.description == "7556aa045aef2cdd07abaf0f665c3e818913186f", "SRP RFC 5054: k")
            check(p.x(salt: salt).description == "94b7555aabe9127cc58ccf4993db6cf84d16c124", "SRP RFC 5054: x")
            let v = g.modulus.pow(g.g, p.x(salt: salt))
            check(v.description == """
                7e273de8696ffc4f4e337d05b4b375beb0dde1569e8fa00a9886d8129bada1f1822223ca1a605b530e379ba4729fdc59f105b478\
                7e5186f5c671085a1447b52a48cf1970b4fb6f8400bbf4cebfbb168152e08ab5ea53d15c1aff87b2b9da6e04e058ad51cc72bfc9\
                033b564e26480d78e955a5e29e7ab245db2be315e2099afb
                """, "SRP RFC 5054: verifier v")
            var client = SRPClient(params: p, privateKey: hex("60975527035CF2AD1989806F0407210BC81EDC04E2762A56AFD529DDDA2D4393"))
            check(client.A.description == """
                61d5e490f6f1b79547b0704c436f523dd0e560f0c64115bb72557ec44352e8903211c04692272d8b2d1a5358a2cf1b6e0bfcf99f\
                921530ec8e39356179eae45e42ba92aeaced825171e1e8b9af6d9c03e1327f44be087ef06530e69f66615261eef54073ca11cf58\
                58f0edfdfe15efeab349ef5d76988a3672fac47b0769447b
                """, "SRP RFC 5054: client public A")
            var server = SRPServer(params: p, salt: salt, privateKey: hex("E487CB59D31AC550471E81F00F6928E01DDA08E974A004F49E61F5D105284D20"))
            check(server.B.description == """
                bd0c61512c692c0cb6d041fa01bb152d4916a1e77af46ae105393011baf38964dc46a0670dd125b95a981652236f99d9b681cbf8\
                7837ec996c6da04453728610d0c6ddb58b318885d7d82c7f8deb75ce7bd4fbaa37089e6f9c6059f388838e7a00030b331eb76840\
                910440b1b27aaeaeeb4012b7d7665238a8e3fb004b117b58
                """, "SRP RFC 5054: server public B")
            check(p.u(A: client.A, B: server.B).description == "ce38b9593487da98554ed47d70a7ae5f462ef019", "SRP RFC 5054: u")
            let m1 = try client.respond(salt: salt, serverPublicKey: server.publicKey, allowAmbiguous: true)
            let premaster = """
                b0dc82babcf30674ae450c0287745e7990a3381f63b387aaf271a10d233861e359b48220f7c4693c9ae12b0a6f67809f0876e2d0\
                13800d6c41bb59b6d5979b5c00a172b4a2a5903a0bdcaf8a709585eb2afafa8f3499b200210dcc1f10eb33943cd67fc88a2f39a4\
                be5bec4ec0a3212dc346d7e474b29ede8a469ffeca686e5a
                """
            check(client.S.description == premaster, "SRP RFC 5054: client premaster secret S")
            let m2 = try server.verify(clientPublicKey: client.publicKey, clientProof: m1)
            check(server.S.description == premaster && m2 != nil && client.verifyServerProof(m2!),
                  "SRP RFC 5054: server premaster secret S, proofs M1/M2 agree")
        } catch {
            check(false, "SRP RFC 5054: \(error)")
        }

        // ---- SRP as HAP uses it: 3072-bit group, SHA-512, "Pair-Setup" (vs Python srptools 1.0)
        do {
            let p = SRPParameters(password: "3939")
            let salt = hex("a1b2c3d4e5f60718293a4b5c6d7e8f90")
            var client = SRPClient(params: p, privateKey: hex("5f3c8e0a1b2d4c6e8f9a0b1c2d3e4f5061728394a5b6c7d8e9fa0b1c2d3e4f50"))
            var server = SRPServer(params: p, salt: salt, privateKey: hex("7a6b5c4d3e2f1a0b9c8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b"))
            check(server.v.description.hasPrefix("f6a67de640c817d7daa9715b09e3c7fe09810305a0b19eb4cfca3a282abe85eeb1586586cef29bfe2f9bb03c87c2d5c121ae5baa68bad528ee"),
                  "SRP-3072/SHA-512: verifier v (srptools)")
            check(client.A.description.hasPrefix("1ce8007fed6dd7ef601190c99ed9320702461a07be5c86afd390775ca89c4cba48b9cb70d4839aa998dbe96359185cd215458a7207e5d182c7"),
                  "SRP-3072/SHA-512: client public A (srptools)")
            check(server.B.description.hasPrefix("290e96ae75fd79964aa3f86c66e447632a2a449e0b7118dd870473c0e70c885b1ef752884a498ce891cc4c8c35feada8bd8364d5410893902d"),
                  "SRP-3072/SHA-512: server public B (srptools)")
            let m1 = try client.respond(salt: salt, serverPublicKey: server.publicKey)
            check(client.S.description.hasPrefix("6987aa00bede467932a1b4ed783e5214f672080a1a53ec86eb8b7c8096f61540d9a210400f5b664cc9720e5f080d3f23100b62a0c2dd3cbc43"),
                  "SRP-3072/SHA-512: premaster S (srptools)")
            check(client.K.hexString.hasPrefix("215d363040d3bb852cbbd6dd1547bff73ff321bb6855f0a7a76d8a6f6dcfc4195956dcb67e77aa335a9453673f8fd18fe511f262981ca6a6c9"),
                  "SRP-3072/SHA-512: session key K = H(S) (srptools)")
            check(m1.hexString.hasPrefix("32cad2f8a629a57efc5454368f00f16335b16e8d6a2487c137c8201477d1abc0e34183a1335555b7e3d0f1c9414cf1ebb2552015106609f4e"),
                  "SRP-3072/SHA-512: client proof M1 (srptools)")
            let m2 = try server.verify(clientPublicKey: client.publicKey, clientProof: m1)
            check(m2?.hexString.hasPrefix("a737b30657a7b853e92331169d188efc4ccfad86f855a75706bcdbd04b34128edfbfae4891b33767a9958ccff53ff2806174d79399cce5ed3") == true
                  && client.verifyServerProof(m2!), "SRP-3072/SHA-512: server proof M2 (srptools) verifies")
            var wrong = SRPClient(params: SRPParameters(password: "3940"))
            let badProof = try wrong.respond(salt: salt, serverPublicKey: server.publicKey, allowAmbiguous: true)
            var server2 = server
            check(try server2.verify(clientPublicKey: wrong.publicKey, clientProof: badProof) == nil, "SRP: a wrong code is rejected by the server side")
            let t0 = HostClock.now()
            var timed = SRPClient(params: p)
            _ = try timed.respond(salt: salt, serverPublicKey: server.publicKey, allowAmbiguous: true)
            check(true, String(format: "SRP-3072 client exchange takes %.0f ms in this build", (HostClock.now() - t0) * 1000))
        } catch {
            check(false, "SRP-3072/SHA-512: \(error)")
        }

        // ---- ChaCha20-Poly1305 (RFC 8439 §2.8.2 and A.5), in-place implementation
        do {
            let pt = hex("4c616469657320616e642047656e746c656d656e206f662074686520636c617373206f66202739393a204966204920636f756c64206f6666657220796f75206f6e6c79206f6e652074697020666f7220746865206675747572652c2073756e73637265656e20776f756c642062652069742e")
            let aead = ChaCha20Poly1305InPlace(key: hex("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"))
            let (ct, tag) = aead.seal(pt, nonce: hex("070000004041424344454647"), aad: hex("50515253c0c1c2c3c4c5c6c7"))
            check(ct == hex("d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116")
                  && tag == hex("1ae10b594f09e26a7e902ecbd0600691"), "ChaCha20-Poly1305 RFC 8439 §2.8.2: ciphertext and tag")
            let a5 = ChaCha20Poly1305InPlace(key: hex("1c9240a5eb55d38af333888604f6b5f0473917c1402b80099dca5cbc207075c0"))
            let a5ct = hex("64a0861575861af460f062c79be643bd5e805cfd345cf389f108670ac76c8cb24c6cfc18755d43eea09ee94e382d26b0bdb7b73c321b0100d4f03b7f355894cf332f830e710b97ce98c8a84abd0b948114ad176e008d33bd60f982b1ff37c8559797a06ef4f0ef61c186324e2b3506383606907b6a7c02b0f9f6157b53c867e4b9166c767b804d46a59b5216cde7a4e99040c5a40433225ee282a1b0a06c523eaf4534d7f83fa1155b0047718cbc546a0d072b04b3564eea1b422273f548271a0bb2316053fa76991955ebd63159434ecebb4e466dae5a1073a6727627097a1049e617d91d361094fa68f0ff77987130305beaba2eda04df997b714d6c6f2c29a6ad5cb4022b02709b")
            let opened = a5.open(a5ct, tag: hex("eead9d67890cbb22392336fea1851f38"), nonce: hex("000000000102030405060708"), aad: hex("f33388860000000000004e91"))
            check(opened.map { String(decoding: $0, as: UTF8.self).hasPrefix("Internet-Drafts are draft documents") } == true,
                  "ChaCha20-Poly1305 RFC 8439 A.5: tag verifies, plaintext recovered")
            var tampered = a5ct; tampered[7] ^= 1
            check(a5.open(tampered, tag: hex("eead9d67890cbb22392336fea1851f38"), nonce: hex("000000000102030405060708"), aad: hex("f33388860000000000004e91")) == nil,
                  "ChaCha20-Poly1305: a flipped ciphertext bit is rejected")
            // Cross-check with CryptoKit over many lengths (block and Poly1305 boundaries).
            var mismatches = 0
            for len in [0, 1, 15, 16, 17, 63, 64, 65, 127, 128, 129, 352 * 4, 1408, 1411, 1500] {
                let key = Net.randomBytes(32), nonce = Net.randomBytes(12), aad = Net.randomBytes(len % 13), msg = Net.randomBytes(len)
                let mine = ChaCha20Poly1305InPlace(key: key).seal(msg, nonce: nonce, aad: aad)
                let ref = try ChaChaPoly.seal(msg, using: SymmetricKey(data: key), nonce: ChaChaPoly.Nonce(data: nonce), authenticating: aad)
                if Array(ref.ciphertext) != mine.ciphertext || Array(ref.tag) != mine.tag { mismatches += 1 }
            }
            check(mismatches == 0, "in-place ChaCha20-Poly1305 equals CryptoKit for 15 lengths 0…1500 (\(mismatches) mismatches)")
        } catch {
            check(false, "ChaCha20-Poly1305: \(error)")
        }

        // ---- Curve25519 / Ed25519 (CryptoKit) against RFC 7748 / RFC 8032
        do {
            let alice = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
            let bobPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"))
            let shared = try alice.sharedSecretFromKeyAgreement(with: bobPub).withUnsafeBytes { Array($0) }
            check(Array(alice.publicKey.rawRepresentation) == hex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
                  && shared == hex("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"), "X25519 RFC 7748 §6.1: public key and shared secret")
            let sk = try Curve25519.Signing.PrivateKey(rawRepresentation: hex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"))
            let sig = hex("e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")
            check(Array(sk.publicKey.rawRepresentation) == hex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
                  && sk.publicKey.isValidSignature(sig, for: [UInt8]()), "Ed25519 RFC 8032 test 1: public key derivation, signature verifies")
        } catch {
            check(false, "Curve25519: \(error)")
        }

        // ---- HKDF: RFC 5869 A.1 (SHA-256), and SHA-512 with HAP labels (vs Python cryptography)
        do {
            let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: hex("0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b")),
                                             salt: hex("000102030405060708090a0b0c"), info: hex("f0f1f2f3f4f5f6f7f8f9"), outputByteCount: 42)
            check(okm.withUnsafeBytes { Array($0) } == hex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"),
                  "HKDF RFC 5869 test case 1")
            let ikm = (1...32).map { UInt8($0) }
            check(HAPKeys.derive(ikm, salt: "Control-Salt", info: "Control-Write-Encryption-Key")
                  == hex("778d372c02be35f833ac8b625cf4c7912d44ddf6694660bc741adf0e5b901ffe")
                  && HAPKeys.derive(ikm, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
                  == hex("04a5d03c382154777edb295acd725dc96831d703568c7d3d5ace457ab03575b9"),
                  "HKDF-SHA-512 with HAP salts/infos (Python cryptography)")
            let sealed = try HAPKeys.seal(Array("hello airplay".utf8), key: (0..<32).map { UInt8($0) }, nonce: HAPKeys.messageNonce("PS-Msg05"))
            check(sealed == hex("5c9fee01068c4c4fc65fb04d0ba68e7c7b27c25ac4f12367aebcbc709d"), "pairing message nonce layout \"\\0\\0\\0\\0PS-Msg05\" (Python cryptography)")
        } catch {
            check(false, "HKDF: \(error)")
        }

        // ---- TLV8
        do {
            let long = (0..<600).map { UInt8($0 & 0xff) }
            var t = TLV8()
            t.append(.state, byte: 3)
            t.append(.publicKey, long)
            t.append(.proof, [1, 2, 3])
            let enc = t.encoded()
            check(enc.count == 3 + (2 + 255) + (2 + 255) + (2 + 90) + 5, "TLV8: 600-byte value split into 255/255/90 fragments")
            check(TLV8.decode(enc) == t && TLV8.decode(enc)?[.publicKey] == long, "TLV8: fragments joined on decode")
            check(TLV8.decode([0x06, 0x05, 0x01]) == nil, "TLV8: truncated input rejected")
            let err = TLV8.decode([0x06, 0x01, 0x02, 0x07, 0x01, 0x02])
            check(err?.state == 2 && err?.error == .authentication, "TLV8: error item parsed")
        }
    }
}
