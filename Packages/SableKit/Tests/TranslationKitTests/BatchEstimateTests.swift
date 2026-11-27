import XCTest
import SubtitleKit
@testable import TranslationKit

final class BatchEstimateTests: XCTestCase {
    func testEstimatesAddUp() {
        let first = CostEstimate(cueCount: 120, characterCount: 4_000, requestCount: 3, estimatedInputTokens: 9_000, estimatedOutputTokens: 2_500)
        let second = CostEstimate(cueCount: 80, characterCount: 2_600, requestCount: 2, estimatedInputTokens: 6_100, estimatedOutputTokens: 1_700)
        let sum = first + second
        XCTAssertEqual(sum, CostEstimate(cueCount: 200, characterCount: 6_600, requestCount: 5,
                                         estimatedInputTokens: 15_100, estimatedOutputTokens: 4_200))
        XCTAssertEqual(first + .zero, first)
        XCTAssertEqual([first, second].reduce(.zero, +), sum)

        // One confirmation for the whole batch: the range of the sum is the sum of the ranges.
        let a = first.costRange(inputPricePerMTok: 4, outputPricePerMTok: 20)
        let b = second.costRange(inputPricePerMTok: 4, outputPricePerMTok: 20)
        let combined = sum.costRange(inputPricePerMTok: 4, outputPricePerMTok: 20)
        XCTAssertEqual(combined.lowerBound, a.lowerBound + b.lowerBound, accuracy: 1e-9)
        XCTAssertEqual(combined.upperBound, a.upperBound + b.upperBound, accuracy: 1e-9)
    }

    func testZeroCostsNothing() {
        XCTAssertEqual(CostEstimate.zero.cueCount, 0)
        XCTAssertEqual(CostEstimate.zero.requestCount, 0)
        XCTAssertEqual(CostEstimate.zero.costRange(inputPricePerMTok: 4, outputPricePerMTok: 20), 0...0)
    }

    func testFreshEstimateIgnoresTheCheckpoint() async throws {
        let directory = temporaryDirectory()
        let engine = TranslationEngine(storeDirectory: directory, sleep: { _ in })
        let spec = makeSpec(makeDocument(count: 12), chunkSize: 4)
        let whole = await engine.estimate(for: spec)
        XCTAssertEqual(whole.cueCount, 12)
        XCTAssertEqual(whole.requestCount, 3)
        XCTAssertEqual(engine.freshEstimate(for: spec), whole, "Without a checkpoint both estimates agree")

        // The second request fails for good: the first chunk stays in the checkpoint.
        let provider = FakeProvider { call, request in
            if call >= 2 { throw TranslationError.refused("stop here") }
            return FakeProvider.arabic(for: request)
        }
        do {
            _ = try await engine.run(spec, provider: provider, progress: { _ in })
            XCTFail("The job should have failed")
        } catch {
            XCTAssertEqual(error as? TranslationError, .refused("stop here"))
        }
        let remaining = await engine.estimate(for: spec)
        XCTAssertEqual(remaining.cueCount, 8, "A resume only pays for the lines that are left")
        XCTAssertEqual(remaining.requestCount, 2)
        XCTAssertEqual(engine.freshEstimate(for: spec), whole, "Translate again starts from the first line")
    }
}
