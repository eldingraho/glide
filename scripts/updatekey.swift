import CryptoKit
import Foundation

func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }
let args = CommandLine.arguments
guard args.count >= 3 else { fail("usage: generate <file> | sign <file> | verify <pubkey> <file> <sigfile>") }

switch args[1] {
case "generate":
    let key = Curve25519.Signing.PrivateKey()
    let secret = Data(key.rawRepresentation.base64EncodedString().utf8)
    guard FileManager.default.createFile(atPath: args[2], contents: secret, attributes: [.posixPermissions: 0o600]) else {
        fail("can't write \(args[2])")
    }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard let b64 = ProcessInfo.processInfo.environment["GLIDE_UPDATE_KEY"],
          let raw = Data(base64Encoded: b64.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else { fail("GLIDE_UPDATE_KEY is missing or invalid") }
    guard let data = FileManager.default.contents(atPath: args[2]) else { fail("can't read \(args[2])") }
    print(try key.signature(for: data).base64EncodedString())
case "verify":
    guard args.count == 5, let pub = Data(base64Encoded: args[2]), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pub),
          let data = FileManager.default.contents(atPath: args[3]),
          let sigText = try? String(contentsOfFile: args[4], encoding: .utf8),
          let sig = Data(base64Encoded: sigText.trimmingCharacters(in: .whitespacesAndNewlines)) else { fail("bad arguments") }
    guard key.isValidSignature(sig, for: data) else { fail("INVALID signature") }
    print("valid")
default:
    fail("unknown command \(args[1])")
}
