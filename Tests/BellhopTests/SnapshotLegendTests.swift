import AppKit
import CoreImage
import SwiftUI
import Testing
@testable import Bellhop

@Suite @MainActor struct SnapshotLegendTests {
    @Test func writesLegendWhenCoreImageFails() throws {
        let out = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: out) }
        var normalPanel: CGImage?
        Snapshot.writeLegend(out, primary: { image in
            normalPanel = image
            return nil
        })

        let normal = try #require(normalPanel)
        let data = try Data(contentsOf: out.appendingPathComponent("9-state-legend.png"))
        let png = try #require(NSBitmapImageRep(data: data))
        #expect(png.pixelsWide == normal.width)
        #expect(png.pixelsHigh > 2 * normal.height)

        let dot = try #require(greenSample(in: NSBitmapImageRep(cgImage: normal)))
        let simulatedY = png.pixelsHigh - normal.height + dot.y
        let simulated = try #require(png.colorAt(x: dot.x, y: simulatedY)?.usingColorSpace(.sRGB))
        #expect(simulated.redComponent > dot.color.redComponent + 0.25)
    }

    @Test func keepsPrimaryImageWhenAvailable() throws {
        let out = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: out) }
        Snapshot.writeLegend(out, primary: { image in
            Snapshot.render(Color(red: 1, green: 0, blue: 1)
                .frame(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2))
        }, fallback: { _ in
            Issue.record("The fallback ran after a successful primary render")
            return nil
        })
        let data = try Data(contentsOf: out.appendingPathComponent("9-state-legend.png"))
        let png = try #require(NSBitmapImageRep(data: data))
        let center = png.pixelsWide / 2
        let upper = try #require(png.colorAt(x: center, y: png.pixelsHigh / 4)?.usingColorSpace(.sRGB))
        let lower = try #require(png.colorAt(x: center, y: png.pixelsHigh * 3 / 4)?.usingColorSpace(.sRGB))
        #expect(upper.blueComponent < 0.9)
        #expect(lower.redComponent > lower.greenComponent + 0.5)
        #expect(lower.blueComponent > lower.greenComponent + 0.5)
    }

    @Test(arguments: [false, true]) func leavesOutputUnchangedWhenBothRenderersFail(hasExistingFile: Bool) throws {
        let out = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: out) }
        let png = out.appendingPathComponent("9-state-legend.png")
        let previous = hasExistingFile ? Data([1, 2, 3]) : nil
        try previous?.write(to: png)
        var triedFallback = false
        Snapshot.writeLegend(out, primary: { _ in nil }, fallback: { _ in
            triedFallback = true
            return nil
        })
        #expect(triedFallback)
        #expect(FileManager.default.fileExists(atPath: png.path) == hasExistingFile)
        if hasExistingFile {
            #expect(try Data(contentsOf: png) == previous)
        }
    }

    @Test func transformsSRGBControlsInLinearLight() throws {
        // The outputs apply the published matrix after sRGB decoding, then encode back to sRGB.
        let controls: [(input: [Int], expected: [Int])] = [
            ([128, 51, 26], [91, 81, 24]),
            ([255, 0, 0], [163, 144, 0]),
            ([0, 255, 0], [239, 214, 58]),
            ([0, 0, 255], [0, 61, 251]),
        ]
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let rect = CGRect(x: 0, y: 0, width: 5, height: 3)
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let bitmap = try #require(CGContext(data: nil, width: 5, height: 3, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: colorSpace, bitmapInfo: format))
        let probe = CIImage(color: .white).cropped(to: rect)
        let coreImageAvailable = CIContext().createCGImage(probe, from: rect) != nil
        if !coreImageAvailable {
            print("Skipping the Core Image colour controls because an unfiltered render returned nil.")
        }
        bitmap.setBlendMode(.copy)
        for (input, expected) in controls {
            bitmap.setFillColor(red: CGFloat(input[0]) / 255, green: CGFloat(input[1]) / 255,
                                blue: CGFloat(input[2]) / 255, alpha: 1)
            bitmap.fill(rect)
            let image = try #require(bitmap.makeImage())
            let canvas = try #require(Snapshot.canvasDeuteranopia(image))
            var simulations = [("SwiftUI", canvas)]
            if coreImageAvailable {
                let native = try #require(Snapshot.coreImageDeuteranopia(image))
                simulations.append(("Core Image", native))
            }
            for (renderer, simulated) in simulations {
                #expect(simulated.width == image.width)
                #expect(simulated.height == image.height)

                bitmap.draw(simulated, in: rect)
                let bytes = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self)
                for channel in expected.indices {
                    #expect(abs(Int(bytes[channel]) - expected[channel]) <= 2, "\(renderer) sRGB \(input), channel \(channel)")
                }
                #expect(bytes[3] == 255)
            }
        }
    }

    private func greenSample(in image: NSBitmapImageRep) -> (x: Int, y: Int, color: NSColor)? {
        for y in stride(from: 0, to: image.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: image.pixelsWide, by: 4) {
                if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   color.greenComponent > 0.7, color.redComponent < 0.4, color.blueComponent < 0.65 {
                    return (x, y, color)
                }
            }
        }
        return nil
    }

    private func makeOutputDirectory() throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("bellhop-legend-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return out
    }
}
