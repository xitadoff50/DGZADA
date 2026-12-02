import Foundation
actor DownloadProbe {
    var active = 0
    var peak = 0
    func enter() { active += 1; peak = max(peak, active) }
    func leave() { active -= 1 }
}
let probe = DownloadProbe()
let output = try await boundedDownloads(Array(0..<12)) { value in
    await probe.enter()
    do { try await Task.sleep(nanoseconds: 20_000_000) }
    catch { await probe.leave(); throw error }
    await probe.leave()
    return value * 2
}
precondition(output.sorted() == Array(0..<12).map { $0 * 2 })
let peak = await probe.peak
precondition(peak > 1 && peak <= 4, "Bounded concurrency")
let empty: [Int] = try await boundedDownloads([Int]()) { $0 }
precondition(empty.isEmpty)
enum TestFailure: Error { case expected }
do {
    let _: [Int] = try await boundedDownloads(Array(0..<10)) { value in
        if value == 0 { throw TestFailure.expected }
        try await Task.sleep(nanoseconds: 100_000_000)
        return value
    }
    preconditionFailure("A failed patch must fail the batch")
} catch TestFailure.expected { }
print("Parallel download checks passed")
