import CryptoKit
import Foundation

// Prints the Ed25519 signature of a file for Sparkle, after checking it against
// the public key that is built into the app. The private key, a base64 32-byte
// seed, comes from SPARKLE_PRIVATE_KEY.
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("sign-update: \(message)\n".utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 3 else { fail("usage: sign-update.swift PUBLIC_KEY FILE") }
let secret = (ProcessInfo.processInfo.environment["SPARKLE_PRIVATE_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
guard let seed = Data(base64Encoded: secret),
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
    fail("SPARKLE_PRIVATE_KEY is missing or is not a base64 32-byte key")
}
guard key.publicKey.rawRepresentation.base64EncodedString() == arguments[1] else {
    fail("SPARKLE_PRIVATE_KEY does not belong to the public key in the app")
}
guard let data = try? Data(contentsOf: URL(fileURLWithPath: arguments[2])),
      let signature = try? key.signature(for: data),
      key.publicKey.isValidSignature(signature, for: data) else { fail("could not sign \(arguments[2])") }
print(signature.base64EncodedString())
