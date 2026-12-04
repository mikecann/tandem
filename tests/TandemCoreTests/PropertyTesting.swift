import Foundation
import XCTest
@testable import TandemCore

// A small seeded property-testing harness for stateful tests, with
// shrinking. No dependencies: a run is a list of steps drawn from a seed,
// executed from scratch, and a failing list is cut down to the fewest,
// simplest steps that still fail the same way, so a counterexample reads
// like a bug report rather than 150 random edits.
//
// Steps carry plain numbers (`Draws`) that the test turns into real edits
// against the project as it stands at that step ("the third clip on its
// track", "40% of the way through it"). That way a step still means
// something after the steps before it are shrunk away, and shrinking a
// number towards 0 makes the edit simpler.

/// SplitMix64 behind an interface that's handy for drawing test input.
struct PropertyRandom {
    private var generator: SplitMix64

    init(seed: UInt64) { generator = SplitMix64(seed: seed) }

    mutating func next() -> UInt64 { generator.next() }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }

    mutating func draws(_ count: Int) -> [UInt32] {
        (0..<count).map { _ in UInt32(truncatingIfNeeded: next()) }
    }
}

/// A step's numbers, read one at a time. Reading past the end gives 0, the
/// simplest choice, so a step shrunk to fewer numbers still runs.
struct Draws {
    private let values: [UInt32]
    private var index = 0

    init(_ values: [UInt32]) { self.values = values }

    mutating func next() -> UInt32 {
        defer { index += 1 }
        return index < values.count ? values[index] : 0
    }

    mutating func below(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt32(n)) }

    mutating func pick<T>(_ items: [T]) -> T? { items.isEmpty ? nil : items[below(items.count)] }

    mutating func chance(_ percent: UInt32) -> Bool { next() % 100 < percent }

    /// A fraction 0...1, in ten-thousandths.
    mutating func fraction() -> Double { Double(next() % 10_001) / 10_000 }
}

/// Why a run failed: which invariant (`kind`) and what was seen.
struct PropertyFailure: Error, CustomStringConvertible {
    var step: Int
    var kind: String
    var message: String

    var description: String { "step \(step + 1): [\(kind)] \(message)" }

    /// Which failure this is, for telling one bug from another: the
    /// invariant and the words of the message, numbers and IDs aside. A
    /// shrink keeps only changes that fail the same way, so it can't
    /// wander off to a different bug under the same invariant.
    var group: String {
        // The whole message: a journal stop's real error comes after a
        // long "Recovery stopped at edit" preamble.
        // "command 2 of 2" goes too: the same error, shrunk to one command.
        kind + ":" + message.replacingOccurrences(of: #"command \d+ of \d+"#, with: "", options: .regularExpression)
            .split(whereSeparator: { $0 == " " || $0 == ":" })
            // Words, with any punctuation round them; IDs and numbers go.
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0 == "'" } }.joined(separator: " ")
    }
}

struct StatefulProperty<Setup, Step> {
    /// Builds a run's fixed starting point from its seed. Not shrunk.
    var setup: (inout PropertyRandom) -> Setup
    var step: (inout PropertyRandom) -> Step
    /// Simpler versions of a step, simplest first.
    var shrink: (Step) -> [Step]
    /// Runs every step from a fresh start, checking the invariants after
    /// each, and returns the first failure.
    var run: (Setup, [Step]) -> PropertyFailure?

    struct Counterexample {
        var seed: UInt64
        var setup: Setup
        var steps: [Step]
        var failure: PropertyFailure
        var originalLength: Int
    }

    /// Runs `seeds` with `length` steps each (a range: each seed draws its
    /// own length), and shrinks the first failure. With `keepGoing` (a
    /// deep fuzz), carries on and returns one shrunk example of each kind
    /// of failure.
    func check(seeds: [UInt64], length: ClosedRange<Int>, shrinkBudget: Int = 2_000, keepGoing: Bool = false) -> [Counterexample] {
        var found: [Counterexample] = []
        var kinds = Set<String>()
        for seed in seeds {
            var random = PropertyRandom(seed: seed)
            let start = setup(&random)
            let count = random.int(length)
            let steps = (0..<count).map { _ in step(&random) }
            guard let failure = run(start, steps) else { continue }
            let kind = failure.group
            if kinds.contains(kind) { continue }
            kinds.insert(kind)
            let (shrunk, last) = minimise(start, steps, failure, budget: shrinkBudget)
            found.append(Counterexample(seed: seed, setup: start, steps: shrunk, failure: last, originalLength: count))
            if !keepGoing { break }
        }
        return found
    }

    /// Cuts the steps after the failure, then removes chunks of steps
    /// (halves down to single steps) and simplifies each remaining step,
    /// keeping any change that still fails the same way, until nothing
    /// more helps or the budget of runs is spent.
    func minimise(_ start: Setup, _ steps: [Step], _ failure: PropertyFailure, budget: Int) -> ([Step], PropertyFailure) {
        var best = Array(steps.prefix(failure.step + 1))
        var bestFailure = failure
        var runs = 0
        func attempt(_ candidate: [Step]) -> Bool {
            guard runs < budget else { return false }
            runs += 1
            guard let found = run(start, candidate), found.group == bestFailure.group else { return false }
            best = Array(candidate.prefix(found.step + 1))
            bestFailure = found
            return true
        }
        var improved = true
        while improved && runs < budget {
            improved = false
            var chunk = max(1, best.count / 2)
            while chunk >= 1 {
                var at = 0
                while at < best.count {
                    var candidate = best
                    candidate.removeSubrange(at..<min(at + chunk, best.count))
                    if attempt(candidate) { improved = true } else { at += chunk }
                }
                if chunk == 1 { break }
                chunk /= 2
            }
            var index = 0
            while index < best.count {
                for simpler in shrink(best[index]) {
                    var candidate = best
                    candidate[index] = simpler
                    if attempt(candidate) { improved = true; break }
                }
                index += 1
            }
        }
        return (best, bestFailure)
    }
}

/// Seeds for a property run: `count` of them from `base`. Set
/// `TANDEM_PROPERTY_SEEDS` to run more (a deep fuzz, which also reports
/// every kind of failure rather than the first), and
/// `TANDEM_PROPERTY_SEED` to replay one.
var propertyDeepFuzz: Bool { ProcessInfo.processInfo.environment["TANDEM_PROPERTY_SEEDS"] != nil }

func propertySeeds(base: UInt64, count: Int) -> [UInt64] {
    let env = ProcessInfo.processInfo.environment
    if let one = env["TANDEM_PROPERTY_SEED"].flatMap(UInt64.init) { return [one] }
    let total = max(0, env["TANDEM_PROPERTY_SEEDS"].flatMap(Int.init) ?? count)
    let start = env["TANDEM_PROPERTY_SEED_BASE"].flatMap(UInt64.init) ?? base
    return (0..<UInt64(total)).map { start &+ $0 }
}

/// Simpler versions of a step's numbers: fewer of them, then each one
/// towards 0.
func shrinkDraws(_ values: [UInt32]) -> [[UInt32]] {
    var out: [[UInt32]] = []
    if !values.isEmpty, values.contains(where: { $0 != 0 }) { out.append(Array(repeating: 0, count: values.count)) }
    for (i, v) in values.enumerated() where v != 0 {
        for smaller in [0, v / 2, v - 1] where smaller < v {
            var copy = values
            copy[i] = smaller
            out.append(copy)
        }
    }
    return out
}

/// The first place two values differ, as a path such as
/// `videoTracks[1].clips[3].start`, by walking them with `Mirror`. For
/// failure messages, where "the projects differ" alone says nothing.
/// With `timeTolerance`, `Time`s that close count as the same.
func firstDifference(_ a: Any, _ b: Any, path: String = "", timeTolerance: Int64 = 0) -> String? {
    if timeTolerance > 0, let ta = a as? Time, let tb = b as? Time {
        return abs(ta.flicks - tb.flicks) <= timeTolerance ? nil : "\(path): \(ta.flicks) vs \(tb.flicks) flicks"
    }
    let ma = Mirror(reflecting: a)
    let mb = Mirror(reflecting: b)
    // An enum (Optional too) is its case name, then its payload.
    if ma.displayStyle == .enum, mb.displayStyle == .enum, let pa = ma.children.first, let pb = mb.children.first, pa.label == pb.label {
        return firstDifference(pa.value, pb.value, path: "\(path).\(pa.label ?? "?")", timeTolerance: timeTolerance)
    }
    if ma.children.isEmpty || mb.children.isEmpty || ma.displayStyle == .enum {
        let sa = String(reflecting: a), sb = String(reflecting: b)
        return sa == sb ? nil : "\(path.isEmpty ? "value" : path): \(sa.prefix(300)) vs \(sb.prefix(300))"
    }
    if ma.displayStyle == .collection || ma.displayStyle == .dictionary || ma.displayStyle == .set {
        let ca = Array(ma.children), cb = Array(mb.children)
        if ma.displayStyle != .collection {
            // Unordered: compare as sorted descriptions.
            let sa = ca.map { String(reflecting: $0.value) }.sorted(), sb = cb.map { String(reflecting: $0.value) }.sorted()
            return sa == sb ? nil : "\(path): \(sa.count) vs \(sb.count) entries, \(Set(sa).symmetricDifference(Set(sb)).sorted().prefix(2).joined(separator: " | ").prefix(400))"
        }
        for i in 0..<min(ca.count, cb.count) {
            if let d = firstDifference(ca[i].value, cb[i].value, path: "\(path)[\(i)]", timeTolerance: timeTolerance) { return d }
        }
        return ca.count == cb.count ? nil : "\(path): \(ca.count) vs \(cb.count) items"
    }
    let ca = Array(ma.children), cb = Array(mb.children)
    for (x, y) in zip(ca, cb) {
        let label = x.label ?? "?"
        if let d = firstDifference(x.value, y.value, path: path.isEmpty ? label : "\(path).\(label)", timeTolerance: timeTolerance) { return d }
    }
    return ca.count == cb.count ? nil : "\(path): different shapes"
}
