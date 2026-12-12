import Foundation

/// How a docked prompt shares the screen with the message box.
///
/// A blocked pane refuses a plain message, so while a prompt takes free text the message box is
/// its reply line: one place to type, dictate and attach.
extension PromptCard {
    /// True when the composer's Send answers this prompt.
    public var takesComposerReply: Bool {
        allowCustomText && !options.isEmpty
    }

    /// The option a typed reply rides on. A question's reply goes to the picker's free-text row
    /// whichever option is named. A permission prompt's follows its refusal ("No, and tell Claude
    /// what to do"): the last danger option, else the first.
    public var customReplyOption: PromptOption? {
        options.last { $0.style == .danger } ?? options.first
    }

    /// What the empty message box says while its Send would answer this prompt.
    public var composerReplyHint: String {
        switch kind {
        case .question:
            return "Type your own answer…"
        case .permission:
            return "Say no and tell the agent what to do…"
        case .auth:
            return "Reply to the prompt…"
        }
    }

    /// Escape cancels a question picker outright. Permission and auth prompts carry their own
    /// refusal option, and Escape there would also interrupt the agent.
    public var canDismiss: Bool {
        kind == .question
    }
}
