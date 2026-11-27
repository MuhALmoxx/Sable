import Foundation
import SubtitleKit

// OWNER: translation agent (batch translation, docs/FILES-AND-BATCH.md Part 2).

extension CostEstimate {
    /// Nothing to send.
    public static let zero = CostEstimate(cueCount: 0, characterCount: 0, requestCount: 0,
                                          estimatedInputTokens: 0, estimatedOutputTokens: 0)

    /// Estimates of separate jobs add up: a batch shows one combined estimate, and `costRange` of
    /// the sum is the sum of the ranges.
    public static func + (lhs: CostEstimate, rhs: CostEstimate) -> CostEstimate {
        CostEstimate(cueCount: lhs.cueCount + rhs.cueCount,
                     characterCount: lhs.characterCount + rhs.characterCount,
                     requestCount: lhs.requestCount + rhs.requestCount,
                     estimatedInputTokens: lhs.estimatedInputTokens + rhs.estimatedInputTokens,
                     estimatedOutputTokens: lhs.estimatedOutputTokens + rhs.estimatedOutputTokens)
    }
}

extension TranslationEngine {
    /// Estimate for translating the whole track from the first line, ignoring any checkpoint:
    /// what "translate again" costs, since it discards the checkpoint when the job starts.
    public nonisolated func freshEstimate(for spec: TranslationJobSpec) -> CostEstimate {
        let plan = TranslationPlan(document: spec.source, chunkSize: spec.chunkSize, contextSize: spec.contextSize)
        return Self.estimate(plan: plan, completed: [:])
    }
}
