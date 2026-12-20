import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

enum PhoneQRImage {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let softwareContext = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])

    static func make(for url: URL, maxModules: Int) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage, output.extent.width > 0,
              output.extent.width == output.extent.height, output.extent.width <= CGFloat(maxModules) else { return nil }
        let extent = output.extent
        return context.createCGImage(output, from: extent) ?? softwareContext.createCGImage(output, from: extent)
    }

    static func companionInstall(for url: URL, maxModules: Int) -> CGImage? {
        guard url.absoluteString == "https://hmetcalfew.github.io/bellhop/remote/app/" else { return nil }
        return render(installCode, maxModules: maxModules)
    }

    /// Only the explicitly selected snapshot route can use the inert demo URLs.
    static func snapshot(for url: URL, maxModules: Int) -> CGImage? {
        let rows: [UInt64]
        switch url.absoluteString {
        case "https://pairing.example/bellhop/#example-pairing": rows = browserExample
        case "ntfy://relay.example/bellhop-example-private-topic": rows = manualExample
        case "ntfy://relay.example/bhwdwytwbi53m2auvfisyf2otgcl72ylx2": rows = pairedExample
        default: return nil
        }
        return render(rows, maxModules: maxModules)
    }

    private static func render(_ rows: [UInt64], maxModules: Int) -> CGImage? {
        // Match the generator's one-module border before the view adds the rest of the quiet zone.
        let side = rows.count + 2
        guard side <= maxModules else { return nil }
        var pixels = Data(repeating: 255, count: side * side)
        for (y, row) in rows.enumerated() {
            for (x, shift) in (0..<rows.count).reversed().enumerated() {
                if row & (1 << shift) != 0 { pixels[(y + 1) * side + x + 1] = 0 }
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // Version 4/M module rows from qrcode-terminal, without the view's white quiet zone.
    private static let installCode: [UInt64] = [
        0x1fd840c7f, 0x10571a041, 0x175e0eb5d, 0x17402295d, 0x17536dc5d,
        0x104f89641, 0x1fd55557f, 0x0008c7600, 0x13fe7a397, 0x0a257661c,
        0x19ea7cbdf, 0x17306b6a4, 0x08e0df360, 0x043d1afa0, 0x17e554864,
        0x029b2649d, 0x0acc036f8, 0x1c92a3455, 0x12c3a3e2d, 0x0232cc05f,
        0x105541509, 0x1db815638, 0x147f78713, 0x158a98624, 0x1d68733f3,
        0x001fb5916, 0x1fdf37354, 0x10596231f, 0x17514dbf3, 0x1751c95af,
        0x174d558bf, 0x1044f4637, 0x1fd7dd370,
    ]

    private static let browserExample: [UInt64] = [
        0x1fd57c27f, 0x104a0b841, 0x174cb0e5d, 0x175b4d15d, 0x17504fa5d,
        0x105512c41, 0x1fd55557f, 0x001478e00, 0x117b0aff9, 0x0fbdb4a8e,
        0x0e7439eca, 0x0c326d803, 0x11dfe5d5b, 0x1637122ac, 0x1b49de3f2,
        0x0d148faf0, 0x12732d85a, 0x1aadbca0e, 0x1a7cf53a8, 0x099160ea3,
        0x0c7db2ff8, 0x1e254faa2, 0x07522521a, 0x06027ce00, 0x1cf4cbdf3,
        0x001d34116, 0x1fd568158, 0x104c6c910, 0x1752451fb, 0x174692374,
        0x174b92a70, 0x104d4b9c0, 0x1fdce8f41,
    ]

    private static let manualExample: [UInt64] = [
        0x1fc54447f, 0x105ad9541, 0x1758bfe5d, 0x175c22b5d, 0x174b24f5d,
        0x10495d441, 0x1fd55557f, 0x001244400, 0x1057e85ce, 0x01ab373be,
        0x03d425c16, 0x012c4117e, 0x08f6ff148, 0x038a51a67, 0x07f142926,
        0x03b5a241c, 0x034a1a4b3, 0x091e7fa4d, 0x156a23289, 0x100cfd5be,
        0x12dcd2498, 0x1db01d2b8, 0x12c371886, 0x1207c65bd, 0x1cd8333fb,
        0x001577111, 0x1fc124b5e, 0x104f91715, 0x174ac45f9, 0x174ddb99f,
        0x174f9a8b7, 0x1048f4494, 0x1fd58b772,
    ]

    private static let pairedExample: [UInt64] = [
        0x1fc1c447f, 0x105711d41, 0x175d57e5d, 0x17595bb5d, 0x174873e5d,
        0x1041ad541, 0x1fd55557f, 0x001334700, 0x1052da5ce, 0x0f17ef3bc,
        0x064ae5c96, 0x072a9517f, 0x1847a606b, 0x0a920bb6b, 0x1def3493e,
        0x0cb097634, 0x145f784bb, 0x01377324f, 0x1af5e728b, 0x080d055be,
        0x1ec1c759a, 0x11a1076b4, 0x11cf89882, 0x1617b35af, 0x1d47031f9,
        0x0018ff113, 0x1fccf835c, 0x104bed317, 0x174fb15f9, 0x174b06997,
        0x1744ab8b7, 0x104b4561c, 0x1fd27b7fa,
    ]
}
