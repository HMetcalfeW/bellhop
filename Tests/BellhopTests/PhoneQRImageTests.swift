import CoreGraphics
import Foundation
import Metal
import Testing
import Vision
@testable import Bellhop

@Suite struct PhoneQRImageTests {
    @Test(arguments: ["https://pairing.example/bellhop/#example-pairing",
                      "ntfy://relay.example/bellhop-example-private-topic",
                      "ntfy://relay.example/bhwdwytwbi53m2auvfisyf2otgcl72ylx2"])
    func snapshotFixturesHaveMonochromePixelsAndDecodeWhenVisionIsAvailable(_ address: String) throws {
        let url = try #require(URL(string: address))
        let image = try #require(PhoneQRImage.snapshot(for: url, maxModules: 136))
        let pixels = try #require(image.dataProvider?.data as Data?)
        #expect(image.width == 35 && image.height == 35)
        #expect(pixels.count == image.bytesPerRow * image.height)
        #expect(Set(pixels) == [0, 255])
        #expect(pixels.prefix(image.width).allSatisfy { $0 == 255 })
        #expect(pixels.suffix(image.width).allSatisfy { $0 == 255 })
        #expect(PhoneQRImage.snapshot(for: url, maxModules: 34) == nil)
        if MTLCreateSystemDefaultDevice() != nil {
            #expect(try payloads(in: image).contains(address))
        }
    }

    @Test func snapshotCannotBeUsedForAnotherURL() throws {
        let url = try #require(URL(string: "https://pairing.example/bellhop/#another-pairing"))
        #expect(PhoneQRImage.snapshot(for: url, maxModules: 136) == nil)
    }

    @MainActor
    @Test func installCodeUsesOnlyThePublicCompanionAddress() throws {
        let url = PhonePairing.companionURL
        let image = try #require(PhoneQRImage.companionInstall(for: url, maxModules: 136))
        #expect(image.width == 35 && image.height == 35)
        #expect(PhoneQRImage.companionInstall(for: url, maxModules: 34) == nil)
        let pairing = try #require(URL(string: url.absoluteString + "#example-pairing"))
        #expect(PhoneQRImage.companionInstall(for: pairing, maxModules: 136) == nil)
        #expect(PhoneQRImage.snapshot(for: pairing, maxModules: 136) == nil)
        if MTLCreateSystemDefaultDevice() != nil {
            #expect(try payloads(in: image).contains(url.absoluteString))
        }
    }

    @Test func nativeImageDecodesTheSuppliedURLWhenTheRendererIsAvailable() throws {
        let address = "https://live-qr-test.example/remote/#sample-native-qr"
        let url = try #require(URL(string: address))
        #expect(PhoneQRImage.make(for: url, maxModules: 1) == nil)

        let rendered = PhoneQRImage.make(for: url, maxModules: 136)
        if rendered == nil, MTLCreateSystemDefaultDevice() == nil { return }
        let image = try #require(rendered)
        #expect(try payloads(in: image).contains(address))
    }

    private func payloads(in image: CGImage) throws -> [String] {
        let scale = 8
        let edge = 4 * scale
        let side = image.width * scale + 2 * edge
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: edge, y: edge, width: image.width * scale, height: image.height * scale))
        let padded = try #require(context.makeImage())
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: padded).perform([request])
        return request.results?.compactMap(\.payloadStringValue) ?? []
    }
}
