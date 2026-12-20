import CryptoKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("Usage: swift verify-update-signature.swift PUBLIC_KEY FILE SIGNATURE\n".utf8))
    exit(2)
}

func decodeBase64(_ value: String, bytes: Int) -> Data? {
    guard let data = Data(base64Encoded: value), data.count == bytes,
          data.base64EncodedString() == value else { return nil }
    return data
}

guard let publicKey = decodeBase64(arguments[1], bytes: 32),
      let signature = decodeBase64(arguments[3], bytes: 64),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
      let file = try? Data(contentsOf: URL(fileURLWithPath: arguments[2]), options: .mappedIfSafe),
      key.isValidSignature(signature, for: file) else {
    FileHandle.standardError.write(Data("Could not verify the update signature.\n".utf8))
    exit(1)
}
