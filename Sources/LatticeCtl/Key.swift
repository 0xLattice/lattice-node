// Wallet keys: a key file holds an address, its private key, and its public
// key. `tx` and `child add` sign with one; its address is what `mine`
// names as a chain's recipient. Moved here from the retired lattice-rewards.

import Foundation
import ArgumentParser
import Lattice
import Multikey

struct Key: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Wallet key files.",
        subcommands: [Generate.self]
    )

    struct Generate: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a key file (address, privateKey, publicKey) with mode 0600."
        )

        @Option(name: .long, help: "Destination path; refuses to overwrite.")
        var out: String

        @Option(name: .long, help: "Signature scheme: ed25519, or slh-dsa-sha2-128s (hash-based: security rests on SHA-256 alone; signatures are 7,856 bytes).")
        var type: String = KeyType.ed25519.name

        private struct KeyFile: Encodable {
            let address: String
            let privateKey: String
            let publicKey: String
        }

        func run() throws {
            let url = URL(fileURLWithPath: out)
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw ValidationError("refusing to overwrite existing key file: \(out)")
            }
            guard let keyType = KeyType.allCases.first(where: { $0.name == type }),
                  let pair = CryptoUtils.generateKeyPair(keyType: keyType) else {
                throw ValidationError("unknown key type \(type); use ed25519 or slh-dsa-sha2-128s")
            }
            let file = KeyFile(
                address: CryptoUtils.createAddress(from: pair.publicKey),
                privateKey: pair.privateKey,
                publicKey: pair.publicKey
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            // Created with its final mode so the private key is never readable
            // through a permissive umask, even briefly.
            guard FileManager.default.createFile(
                atPath: url.path,
                contents: try encoder.encode(file),
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw ValidationError("could not create key file: \(out)")
            }
            print("address:   \(file.address)")
            print("publicKey: \(file.publicKey)")
        }
    }
}
