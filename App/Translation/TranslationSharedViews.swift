import SwiftUI
import TranslationKit

// OWNER: translation agent. The parts of the Translate sheet that batch translation shows too:
// the provider picker with its model choice and "make it usable" affordances, the paid / plan
// confirmation, the privacy note and the account banners. One copy of the views and of their
// wording, used by TranslationSheet (one video) and BatchTranslationSheet (many).

/// Wording shared by both sheets.
@MainActor
enum TranslationWording {
    /// "1 line" / "412 lines".
    static func lines(_ count: Int) -> String { count == 1 ? "1 line" : "\(count) lines" }

    /// "1 request" / "11 requests".
    static func requests(_ count: Int) -> String { count == 1 ? "1 request" : "\(count) requests" }

    /// "$0.04 – $0.19" for a Claude model.
    static func costRange(_ estimate: CostEstimate, model: ClaudeModelOption) -> String {
        let range = estimate.costRange(inputPricePerMTok: model.inputPricePerMTok, outputPricePerMTok: model.outputPricePerMTok)
        return "\(TranslationSheetModel.dollars(range.lowerBound)) – \(TranslationSheetModel.dollars(range.upperBound))"
    }
}

/// One "label ........ value" row of a confirmation.
struct TranslationFact: Identifiable, Equatable {
    let label: String
    let value: String
    var id: String { label }
}

// MARK: - Target language

/// "Translate to": Arabic, the one target language.
struct TranslationTargetSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            SectionLabel("Translate to")
            HStack(spacing: Spacing.xs) {
                Text("Arabic ·").font(Typo.bodyMedium).foregroundStyle(Palette.textPrimary)
                Text("\u{200F}العربية").font(Typo.arabic).foregroundStyle(Palette.textPrimary)
                Spacer(minLength: 0)
                PixelTag("RTL")
            }
            .padding(Spacing.sm)
            .frame(maxWidth: .infinity, minHeight: Spacing.touch, alignment: .leading)
            .pixelPanel()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Target language: Arabic")
        }
    }
}

// MARK: - Provider picker

/// "Translated by": every provider with its tags and state, the way to make an unavailable one
/// usable (Claude key entry; the ChatGPT reason points to Settings), and the model choice of the
/// selected provider.
struct TranslationProviderSection: View {
    let service: TranslationService
    let providerID: String
    var isBusy: Bool = false
    let onSelectProvider: (String) -> Void
    let onAddKey: () -> Void
    let onSelectClaudeModel: (String) -> Void
    let onSelectChatGPTModel: (String) -> Void

    private var selectedOption: TranslationProviderOption? { service.providerOptions.first { $0.id == providerID } }
    private var claudeModel: ClaudeModelOption? { ClaudeModels.option(for: service.settings.claudeModelID) }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            SectionLabel("Translated by")
            ForEach(service.providerOptions) { option in
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    TranslationChoiceRow(title: option.descriptor.displayName,
                                         detail: option.descriptor.summary,
                                         tags: option.displayTags,
                                         isSelected: option.id == providerID && option.isAvailable,
                                         isEnabled: !isBusy,
                                         accessibilityID: AX.Translation.provider(option.id)) {
                        onSelectProvider(option.id)
                    }
                    if option.id == ChatGPTPlan.providerID, let reason = option.unavailableReason {
                        Text(reason + (reason.hasSuffix("…") || reason.hasSuffix(".") ? "" : "."))
                            .font(Typo.reading).foregroundStyle(Palette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Spacing.xxs)
                            .accessibilityIdentifier(AX.ChatGPT.unavailableReason)
                    }
                    if option.id == ClaudeTranslationProvider.providerID, !option.isAvailable {
                        Button { onAddKey() } label: {
                            HStack(spacing: Spacing.xs) {
                                PixelIcon(.key, size: 16)
                                Text("Add API key")
                            }
                        }
                        .buttonStyle(PixelButtonStyle(kind: .ghost, compact: true))
                        .frame(minHeight: Spacing.touch)
                        .accessibilityLabel("Add Claude API key")
                        .accessibilityIdentifier(AX.Translation.addAPIKey)
                    }
                }
            }
            if providerID == ClaudeTranslationProvider.providerID, selectedOption?.isAvailable == true {
                claudeModelMenu
            }
            if providerID == ChatGPTPlan.providerID, selectedOption?.isAvailable == true {
                ChatGPTModelMenu(models: service.chatGPT.models,
                                 selectedID: service.chatGPTModelID,
                                 selectedName: service.chatGPTModelName,
                                 isEnabled: !isBusy) { onSelectChatGPTModel($0) }
                ChatGPTUsageIndicator()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AX.Translation.providerPicker)
    }

    private var claudeModelMenu: some View {
        Menu {
            ForEach(ClaudeModels.options) { option in
                Button("\(option.displayName) — \(option.priceLabel)") { onSelectClaudeModel(option.id) }
            }
        } label: {
            HStack(spacing: Spacing.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Model").font(Typo.micro).foregroundStyle(Palette.textTertiary)
                    Text(claudeModel.map { "\($0.displayName) · \($0.priceLabel)" } ?? service.settings.claudeModelID)
                        .font(Typo.callout).foregroundStyle(Palette.textPrimary)
                }
                Spacer(minLength: 0)
                PixelIcon(.chevronDown, size: 14, color: Palette.textSecondary)
            }
            .padding(.horizontal, Spacing.sm)
            .frame(maxWidth: .infinity, minHeight: Spacing.touch, alignment: .leading)
            .pixelPanel()
            .contentShape(Rectangle())
        }
        .disabled(isBusy)
        .accessibilityLabel("Claude model: \(claudeModel?.displayName ?? service.settings.claudeModelID)")
        .accessibilityIdentifier(AX.Translation.claudeModel)
    }
}

// MARK: - Privacy note

/// What leaves the device with the selected provider. `subject` is what is sent ("this track"),
/// `job` what an on-device pause stops ("the job").
struct TranslationPrivacyNote: View {
    let providerID: String
    var subject: String = "this track"
    var job: String = "the job"

    var body: some View {
        Text(verbatim: text)
            .font(Typo.reading)
            .foregroundStyle(Palette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var text: String {
        switch providerID {
        case ClaudeTranslationProvider.providerID:
            return "The subtitle text of \(subject) is sent to Anthropic with your API key and billed to your Anthropic account. Nothing is sent until you confirm."
        case ChatGPTPlan.providerID:
            return "The subtitle text of \(subject) is sent to OpenAI with your ChatGPT sign-in and counts toward your ChatGPT plan's usage limits. Sable charges nothing. Nothing is sent until you confirm."
        case AppleTranslationProvider.providerID:
            return "Runs on this iPhone; nothing leaves the device. Keep this sheet open while it works — closing it pauses \(job) and keeps finished lines."
        default:
            return "Debug mock: no network, deterministic output."
        }
    }
}

// MARK: - Confirmation

/// The confirmation a paid (Claude) or plan-backed (ChatGPT) provider needs before anything is
/// sent: lines, requests, and the estimated tokens and cost, or the plan-usage notice.
struct TranslationConfirmationPanel: View {
    let service: TranslationService
    let providerID: String
    let estimate: CostEstimate
    /// Rows shown above "Lines to translate" (a batch adds its number of videos).
    var leadingFacts: [TranslationFact] = []
    let onCancel: () -> Void
    let onConfirm: () -> Void

    private var descriptor: TranslationProviderDescriptor { service.descriptor(for: providerID) }
    private var claudeModel: ClaudeModelOption? { ClaudeModels.option(for: service.settings.claudeModelID) }

    var body: some View {
        if descriptor.usesSubscriptionAllowance {
            planPanel
        } else {
            paidPanel
        }
    }

    /// ChatGPT plan: no price, but the person confirms that the job uses their plan's limits.
    private var planPanel: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            SectionLabel("Confirm ChatGPT plan usage")
            Text("\(descriptor.displayName) · \(service.chatGPTModelName)")
                .font(Typo.callout).foregroundStyle(Palette.textPrimary)
            VStack(spacing: Spacing.xxs) {
                ForEach(leadingFacts) { fact in
                    TranslationFactRow(label: fact.label, value: fact.value)
                }
                TranslationFactRow(label: "Lines to translate", value: "\(estimate.cueCount)")
                TranslationFactRow(label: "Requests", value: "\(estimate.requestCount)")
            }
            Text("These requests count toward your ChatGPT plan's usage limits (on Plus, the 5-hour limit is shared with other apps). If you have allowed credits for apps in your ChatGPT settings, they may use credits. Sable itself charges nothing, and this is not OpenAI API usage. You can cancel at any time and keep finished lines.")
                .font(Typo.reading).foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(AX.ChatGPT.confirmation)
            HStack(spacing: Spacing.sm) {
                Button("Not now") { onCancel() }
                    .buttonStyle(PixelButtonStyle(kind: .secondary))
                    .accessibilityIdentifier(AX.Translation.cancelConfirm)
                Button { onConfirm() } label: {
                    Text("Confirm and translate").frame(maxWidth: .infinity)
                }
                .buttonStyle(PixelButtonStyle(kind: .primary))
                .accessibilityHint("Starts the translation using your ChatGPT plan.")
                .accessibilityIdentifier(AX.Translation.confirmPaid)
            }
        }
        .padding(Spacing.sm)
        .pixelPanel(fill: Palette.surface, border: Palette.borderStrong)
    }

    private var paidPanel: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            SectionLabel("Confirm paid translation")
            if providerID == ClaudeTranslationProvider.providerID, let option = claudeModel {
                Text("\(option.displayName) · \(option.priceLabel)").font(Typo.callout).foregroundStyle(Palette.textPrimary)
            } else {
                Text(descriptor.displayName).font(Typo.callout).foregroundStyle(Palette.textPrimary)
            }
            VStack(spacing: Spacing.xxs) {
                ForEach(leadingFacts) { fact in
                    TranslationFactRow(label: fact.label, value: fact.value)
                }
                TranslationFactRow(label: "Lines to translate", value: "\(estimate.cueCount)")
                TranslationFactRow(label: "Requests", value: "\(estimate.requestCount)")
                TranslationFactRow(label: "Estimated tokens",
                                   value: "≈ \(TranslationSheetModel.tokens(estimate.estimatedInputTokens)) in · \(TranslationSheetModel.tokens(estimate.estimatedOutputTokens)) out")
                if providerID == ClaudeTranslationProvider.providerID, let option = claudeModel {
                    TranslationFactRow(label: "Approximate cost", value: TranslationWording.costRange(estimate, model: option))
                }
            }
            Text("Billed by Anthropic to your account; the range allows for the model's reasoning tokens and occasional repair requests. You can cancel at any time and keep finished lines.")
                .font(Typo.reading).foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Spacing.sm) {
                Button("Not now") { onCancel() }
                    .buttonStyle(PixelButtonStyle(kind: .secondary))
                    .accessibilityIdentifier(AX.Translation.cancelConfirm)
                Button { onConfirm() } label: {
                    Text("Confirm and translate").frame(maxWidth: .infinity)
                }
                .buttonStyle(PixelButtonStyle(kind: .primary))
                .accessibilityIdentifier(AX.Translation.confirmPaid)
            }
        }
        .padding(Spacing.sm)
        .pixelPanel(fill: Palette.surface, border: Palette.borderStrong)
    }
}

// MARK: - Account banners

/// ChatGPT plan usage limit: Manage usage first (no guessed reset time), Resume later.
struct TranslationPlanLimitBanner: View {
    let message: String
    let onResume: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        TranslationBanner(glyph: .warning, message: message, tint: Palette.textSecondary, accessibilityID: AX.Translation.error) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.sm) { actions }
                VStack(alignment: .leading, spacing: Spacing.xs) { actions }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AX.ChatGPT.limitReached)
    }

    @ViewBuilder private var actions: some View {
        Button { openURL(ChatGPTPlan.manageUsageURL) } label: {
            Label { Text("Manage usage") } icon: { PixelIcon(.export, size: 16) }
        }
        .buttonStyle(PixelButtonStyle(kind: .primary, compact: true))
        .frame(minHeight: Spacing.touch)
        .accessibilityHint("Opens your ChatGPT usage settings in the browser.")
        .accessibilityIdentifier(AX.ChatGPT.manageUsage)
        Button { onResume() } label: {
            Label { Text("Resume") } icon: { PixelIcon(.play, size: 16) }
        }
        .buttonStyle(PixelButtonStyle(kind: .secondary, compact: true))
        .frame(minHeight: Spacing.touch)
        .accessibilityHint("Continues from the saved lines.")
        .accessibilityIdentifier(AX.Translation.resume)
    }
}

/// A failure with its way out: Retry (or Resume), and the Claude key entry when the key is the
/// problem.
struct TranslationFailureBanner: View {
    let message: String
    var retryTitle: String = "Retry"
    var retryGlyph: PixelGlyph = .reset
    var retryAccessibilityID: String = AX.Translation.retry
    /// Offer the Claude key entry next to the retry button.
    var offersAPIKey: Bool = false
    let onRetry: () -> Void
    var onAPIKey: () -> Void = {}

    var body: some View {
        TranslationBanner(glyph: .warning, message: message, accessibilityID: AX.Translation.error) {
            HStack(spacing: Spacing.sm) {
                Button { onRetry() } label: {
                    Label { Text(retryTitle) } icon: { PixelIcon(retryGlyph, size: 16) }
                }
                .buttonStyle(PixelButtonStyle(kind: .primary, compact: true))
                .frame(minHeight: Spacing.touch)
                .accessibilityIdentifier(retryAccessibilityID)
                if offersAPIKey {
                    Button("API key") { onAPIKey() }
                        .buttonStyle(PixelButtonStyle(kind: .secondary, compact: true))
                        .frame(minHeight: Spacing.touch)
                        .accessibilityIdentifier(AX.Translation.addAPIKey)
                }
            }
        }
    }
}
