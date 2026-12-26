import CryptoKit
import Foundation

// Signs for Sparkle, after checking the private key against the public key that is
// built into the app. The private key, a base64 32-byte seed, comes from SPARKLE_PRIVATE_KEY.
// sign-update.swift PUBLIC_KEY FILE prints the Ed25519 signature of a file.
// sign-update.swift --feed PUBLIC_KEY FILE adds the signature block to the end of an appcast.
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("sign-update: \(message)\n".utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
let isFeed = arguments.first == "--feed"
if isFeed { arguments.removeFirst() }
guard arguments.count == 2 else { fail("usage: sign-update.swift [--feed] PUBLIC_KEY FILE") }
let file = URL(fileURLWithPath: arguments[1])
let secret = (ProcessInfo.processInfo.environment["SPARKLE_PRIVATE_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
guard let seed = Data(base64Encoded: secret),
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
    fail("SPARKLE_PRIVATE_KEY is missing or is not a base64 32-byte key")
}
guard key.publicKey.rawRepresentation.base64EncodedString() == arguments[0] else {
    fail("SPARKLE_PRIVATE_KEY does not belong to the public key in the app")
}
guard let data = try? Data(contentsOf: file),
      let signature = try? key.signature(for: data),
      key.publicKey.isValidSignature(signature, for: data) else { fail("could not sign \(arguments[1])") }
let text = signature.base64EncodedString()
guard isFeed else {
    print(text)
    exit(0)
}

// The format of signAppcast in Sparkle's common_cli/Signing.swift: the signature
// covers every byte before the block.
let marker = "<!-- sparkle-signatures:"
guard data.range(of: Data(marker.utf8)) == nil else { fail("\(arguments[1]) already has a signature block") }
let block = "\(marker)\nedSignature: \(text)\nlength: \(data.count)\n-->\n"
do { try (data + Data(block.utf8)).write(to: file, options: .atomic) } catch { fail("could not write \(arguments[1])") }
