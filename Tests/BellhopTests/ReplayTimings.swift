import Darwin
import Foundation

/// Reports only fixed fixture labels and work counts. Callers bound repetitions and sample counts.
struct ReplayTimings {
    static var enabled: Bool { getenv("BELLHOP_REPLAY").map { String(cString: $0) } == "1" }

    private var samples: [String: [UInt64]] = [:]
    private var counts: [String: Int] = [:]

    mutating func record(_ label: StaticString, nanoseconds: UInt64) {
        samples[label.description, default: []].append(nanoseconds)
    }

    mutating func count(_ label: StaticString, total: Int) {
        counts[label.description, default: 0] += total
    }

    mutating func merge(_ other: Self) {
        for (label, series) in other.samples { samples[label, default: []].append(contentsOf: series) }
        for (label, total) in other.counts { counts[label, default: 0] += total }
    }

    func report() {
        for label in samples.keys.sorted() {
            let series = samples[label, default: []]
            let sorted = series.sorted()
            guard let maximum = sorted.last else { continue }
            let count = sorted.count
            let median = (Double(sorted[(count - 1) / 2]) + Double(sorted[count / 2])) / 2
            let p95 = sorted[(95 * count + 99) / 100 - 1]
            print("replay \(label) samples=\(count) median_ms=\(milliseconds(median))"
                  + " p95_ms=\(milliseconds(Double(p95))) max_ms=\(milliseconds(Double(maximum)))")
            for (index, sample) in series.enumerated() where sample >= 250_000_000 {
                print("replay \(label) sample=\(index + 1) long_ms=\(milliseconds(Double(sample)))")
            }
        }
        for (label, count) in counts.sorted(by: { $0.key < $1.key }) {
            print("replay \(label) count=\(count)")
        }
    }

    private func milliseconds(_ ns: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), ns / 1_000_000)
    }
}
