import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Bottom Composer Dock (`16pt` input font minimum — prevents mobile zoom).
/// - Saves draft per FULL `block:<uuidv7>` via `DraftStore` (NEVER auto-sent on reconnect!).
/// - Hold-to-dictate mic inserts transcribed text **unsent** at draft end/caret for review.
/// - Calm inline banners for `input_busy`, `mode_2004_off`, and `agent_blocked`.
/// - Paperclip uploads files to the Mac and appends their paths to the draft, unsent.
struct ComposerDockView: View {
    @Environment(\.rexTheme) private var theme
    let store: AppStore
    let block: BlockSummary

    @State private var draftText: String = ""
    @State private var dictationBaseDraft: String = ""
    @State private var isHoldingMic = false
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var photoSelection: [PhotosPickerItem] = []

    private var isSending: Bool {
        store.isSendingByBlockID[block.blockId] == true
    }

    private var banner: ComposerBanner? {
        store.composerBannerByBlockID[block.blockId]
    }

    /// "Ctrl", "Alt" or "Ctrl+Alt" while the key bar holds a modifier for the next key typed.
    private var heldModifiers: String? {
        KeyBarModel.heldLabel(ctrl: store.keyBarCtrl, alt: store.keyBarAlt)
    }

    private var placeholder: String {
        if let heldModifiers {
            return "\(heldModifiers) held · type a key…"
        }

        // While the prompt takes free text, Send answers it.
        if let prompt = block.prompt, prompt.takesComposerReply {
            return prompt.composerReplyHint
        }

        if block.state == .blocked {
            return "Answer prompt above, or draft follow-up…"
        }

        return "Message \(block.agent.displayName)…"
    }

    private var attachments: [ComposerAttachment] {
        store.attachments.attachments(for: block.blockId)
    }

    private var canAttach: Bool {
        store.canAttachFiles(to: block)
    }

    var body: some View {
        VStack(spacing: 6) {
            if let banner {
                inlineErrorBanner(banner)
            }

            if store.dictation.isDictating {
                HStack(spacing: 6) {
                    Circle()
                        .fill(theme.accent)
                        .frame(width: 7, height: 7)
                    Text("Listening… release mic to keep draft unsent")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.accent)
                    Spacer()
                }
                .padding(.horizontal, 14)
            }

            if !attachments.isEmpty {
                ComposerAttachmentChips(
                    attachments: attachments,
                    onRetry: { store.attachments.retry($0) },
                    onRemove: { store.attachments.remove($0) }
                )
                .padding(.top, 6)
            }

            HStack(alignment: .bottom, spacing: 8) {
                if canAttach {
                    attachMenu
                }

                TextField(
                    placeholder,
                    text: $draftText,
                    axis: .vertical
                )
                .font(.system(size: 16))
                .foregroundStyle(theme.textStrong)
                .lineLimit(1...5)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    theme.bgInput,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            heldModifiers == nil ? theme.border : theme.accent,
                            lineWidth: RexMetrics.hairline
                        )
                )
                .accessibilityIdentifier("composer-draft")
                .onChange(of: draftText) { oldValue, newValue in
                    // With Ctrl or Alt held, the next character typed is a chord for the
                    // terminal, not text for the draft.
                    if heldModifiers != nil,
                        let typed = KeyBarModel.singleInsertion(from: oldValue, to: newValue),
                        store.typeWithModifiers(typed, blockId: block.blockId)
                    {
                        draftText = oldValue
                        return
                    }

                    store.draftStore.setDraft(newValue, for: block.blockId)
                }

                // Hold-to-dictate button (lands unsent in composer)
                Image(systemName: isHoldingMic ? "mic.fill" : "mic")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isHoldingMic ? theme.primaryText : theme.text)
                    .frame(width: 40, height: 40)
                    .background(
                        isHoldingMic ? theme.accent : theme.bgElevated,
                        in: Circle()
                    )
                    .overlay(Circle().stroke(theme.border, lineWidth: 1))
                    .contentShape(Circle())
                    .onLongPressGesture(minimumDuration: 0.12, maximumDistance: 40) {
                    } onPressingChanged: { pressing in
                        if pressing {
                            isHoldingMic = true
                            dictationBaseDraft = draftText
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            store.dictation.startDictation(
                                isDemoMode: store.transportMode == .demo
                            ) { spoken, _ in
                                let sep =
                                    dictationBaseDraft.isEmpty
                                        || dictationBaseDraft.hasSuffix(" ")
                                        || dictationBaseDraft.hasSuffix("\n")
                                    ? "" : " "
                                draftText = dictationBaseDraft + sep + spoken
                            }
                        } else if isHoldingMic {
                            isHoldingMic = false
                            store.dictation.stopDictation()
                        }
                    }
                    .accessibilityLabel("Hold to dictate into draft")

                // Guarded Send button
                Button {
                    submit()
                } label: {
                    Group {
                        if isSending {
                            ProgressView()
                                .controlSize(.small)
                                .tint(theme.primaryText)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(
                                    canSend ? theme.primaryText : theme.textDim
                                )
                        }
                    }
                    .frame(width: 40, height: 40)
                    .background(
                        canSend ? theme.primary : theme.bgElevated,
                        in: Circle()
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSend || isSending)
                .accessibilityLabel("Send message")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(theme.bgPanel)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.border)
                .frame(height: RexMetrics.hairline)
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            store.composerDockHeight = height
        }
        .onDisappear {
            store.composerDockHeight = 0
        }
        .onAppear {
            draftText = store.draftStore.draft(for: block.blockId)
        }
        .onChange(of: block.blockId) { _, nextID in
            draftText = store.draftStore.draft(for: nextID)
        }
        .onChange(of: store.attachments.draftRevision(for: block.blockId)) {
            oldRevision, revision in
            // An upload finished or a chip was removed: pick up the edited draft.
            if isHoldingMic {
                rebaseDictation(from: oldRevision, to: revision)
            }
            draftText = store.draftStore.draft(for: block.blockId)
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $photoSelection,
            maxSelectionCount: 10,
            selectionBehavior: .ordered,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .compatible
        )
        .onChange(of: photoSelection) { _, items in
            guard !items.isEmpty else {
                return
            }
            photoSelection = []
            stagePhotos(items)
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            stageImportedFiles(result)
        }
    }

    private var attachMenu: some View {
        Menu {
            Button {
                showPhotoPicker = true
            } label: {
                Label("Photo Library", systemImage: "photo.on.rectangle")
            }

            Button {
                showFileImporter = true
            } label: {
                Label("Files", systemImage: "folder")
            }
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.text)
                .frame(width: RexMetrics.touchTargetMin, height: RexMetrics.touchTargetMin)
                .contentShape(Rectangle())
        }
        // Keep the 44pt hit area but sit as close to the field as the 40pt buttons do.
        .padding(.trailing, -6)
        .padding(.bottom, -2)
        .accessibilityLabel("Attach file")
    }

    /// Dictation rewrites the draft from `dictationBaseDraft` on every partial result, so an
    /// attachment edit that lands mid-hold must go into that base or the next word erases it.
    private func rebaseDictation(from oldRevision: Int, to revision: Int) {
        let edits = store.attachments.draftEdits(
            for: block.blockId,
            from: oldRevision,
            to: revision
        )
        for edit in edits {
            dictationBaseDraft = edit.applied(to: dictationBaseDraft)
        }
    }

    /// Stages picks one by one so chips appear as each copy lands, not after the slowest video.
    private func stagePhotos(_ items: [PhotosPickerItem]) {
        let blockId = block.blockId
        let pickedAt = Date()

        Task {
            var unreadable = 0
            for (index, item) in items.enumerated() {
                // One second apart so generated fallback names stay distinct.
                let nameDate = pickedAt.addingTimeInterval(Double(index))
                do {
                    let staged = try await AttachmentStaging.stagePhoto(item, pickedAt: nameDate)
                    store.attachments.enqueue([staged], blockId: blockId)
                } catch {
                    unreadable += 1
                }
            }
            Self.reportUnreadable(unreadable, noun: "photo", store: store)
        }
    }

    private func stageImportedFiles(_ result: Result<[URL], Error>) {
        let urls: [URL]
        switch result {
        case .success(let picked):
            urls = picked
        case .failure(let error):
            store.showError(error.localizedDescription)
            return
        }

        let blockId = block.blockId
        let store = store
        let attachments = store.attachments

        // File copies can be large; keep them off the main thread.
        Task.detached(priority: .userInitiated) {
            var unreadable = 0
            for url in urls {
                do {
                    let staged = try AttachmentStaging.stageImportedFile(at: url)
                    await attachments.enqueue([staged], blockId: blockId)
                } catch {
                    unreadable += 1
                }
            }
            await Self.reportUnreadable(unreadable, noun: "file", store: store)
        }
    }

    @MainActor
    private static func reportUnreadable(_ count: Int, noun: String, store: AppStore) {
        guard count > 0 else {
            return
        }
        let plural = count == 1 ? noun : "\(noun)s"
        store.showError("Could not read \(count) \(plural).")
    }

    private var canSend: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit(
        forceWhileTyping: Bool = false,
        allowUnsafeNewlines: Bool = false,
        flattenNewlines: Bool = false
    ) {
        let toSend = draftText
        Task {
            let ok = await store.sendMessage(
                blockId: block.blockId,
                text: toSend,
                forceWhileTyping: forceWhileTyping,
                allowUnsafeNewlines: allowUnsafeNewlines,
                flattenNewlines: flattenNewlines
            )
            if ok {
                draftText = ""
                store.attachments.clearFinished(blockId: block.blockId)
            }
        }
    }

    private func inlineErrorBanner(_ banner: ComposerBanner) -> some View {
        let tintColor: Color =
            switch banner.code {
            case "input_busy", "mode_2004_off": theme.statusWorking
            case "agent_blocked": theme.statusBlocked
            default: theme.statusError
            }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(tintColor)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(banner.message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textStrong)

                    if let preview = banner.draftPreview, !preview.isEmpty {
                        Text("Mac draft: \"\(preview)\"")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                    }
                }

                Spacer()

                Button {
                    store.dismissComposerBanner(for: block.blockId)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textDim)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 12) {
                if banner.code == "input_busy" {
                    Button("Send anyway") {
                        submit(forceWhileTyping: true)
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tintColor)
                } else if banner.code == "mode_2004_off" {
                    Button("Flatten newlines") {
                        submit(flattenNewlines: true)
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.accent)

                    Button("Send raw anyway") {
                        submit(allowUnsafeNewlines: true)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(tintColor)
                }
            }
        }
        .padding(10)
        .background(tintColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(tintColor.opacity(0.45), lineWidth: 1)
        )
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }
}
