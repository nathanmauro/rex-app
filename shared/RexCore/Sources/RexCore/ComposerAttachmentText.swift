import Foundation

/// Pure draft edits for uploaded-file paths. The composer never sends on its own: these only
/// change the text Nathan will review and send.
public enum ComposerDraftEditor {
    /// Characters a shell or agent prompt would split on; escaped the way a terminal escapes a
    /// dragged-in path, so the agent still reads one path. Android escapes the same set:
    /// `shared/wire-vectors/draft-path-token.json` holds the cases both must pass.
    private static let escapedScalars: Set<Unicode.Scalar> = [
        " ", "\t", "\\", "'", "\"", "(", ")", "&", ";", "$", "`", "|", "<", ">", "*", "?", "!",
    ]

    public static func token(forPath path: String) -> String {
        // By scalar, not by Character: a space followed by a combining mark is one Character
        // that is not " ", yet a shell still splits on it.
        var token = String.UnicodeScalarView()
        for scalar in path.unicodeScalars {
            if escapedScalars.contains(scalar) {
                token.append("\\")
            }
            token.append(scalar)
        }
        return String(token)
    }

    /// Appends `token` and a trailing space, adding a separating space when the draft ends in a
    /// word.
    public static func inserting(token: String, into draft: String) -> String {
        let needsSeparator = draft.last.map { !$0.isWhitespace } ?? false
        let separator = needsSeparator ? " " : ""
        return draft + separator + token + " "
    }

    /// Removes the last whole-word occurrence of `token` and one space next to it. Leaves the
    /// draft alone when Nathan already edited the path away.
    public static func removing(token: String, from draft: String) -> String {
        guard !token.isEmpty else {
            return draft
        }

        var searchRange = draft.startIndex..<draft.endIndex
        while let match = draft.range(of: token, options: .backwards, range: searchRange) {
            if isWholeWord(match, in: draft) {
                var result = draft
                result.removeSubrange(rangeIncludingOneSpace(match, in: draft))
                return result
            }
            searchRange = draft.startIndex..<match.lowerBound
        }
        return draft
    }

    private static func isWholeWord(_ range: Range<String.Index>, in text: String) -> Bool {
        let startsClean =
            range.lowerBound == text.startIndex
            || text[text.index(before: range.lowerBound)].isWhitespace
        let endsClean =
            range.upperBound == text.endIndex
            || text[range.upperBound].isWhitespace
        return startsClean && endsClean
    }

    private static func rangeIncludingOneSpace(
        _ range: Range<String.Index>,
        in text: String
    ) -> Range<String.Index> {
        if range.upperBound < text.endIndex, text[range.upperBound] == " " {
            return range.lowerBound..<text.index(after: range.upperBound)
        }

        if range.lowerBound > text.startIndex {
            let before = text.index(before: range.lowerBound)
            if text[before] == " " {
                return before..<range.upperBound
            }
        }
        return range
    }
}

/// One draft change made by an attachment, kept as a value so a composer that rebuilds its text
/// from a saved base (dictation does, on every partial result) can replay it onto that base.
public enum ComposerDraftEdit: Equatable, Sendable {
    case insert(token: String)
    case remove(token: String)

    public func applied(to draft: String) -> String {
        switch self {
        case .insert(let token):
            return ComposerDraftEditor.inserting(token: token, into: draft)
        case .remove(let token):
            return ComposerDraftEditor.removing(token: token, from: draft)
        }
    }
}

/// File names for picked items.
public enum AttachmentNaming {
    /// `photo-yyyyMMdd-HHmmss.<ext>` for picks whose name the picker withheld.
    public static func photoFallbackName(
        date: Date,
        fileExtension: String = "jpg",
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "photo-\(formatter.string(from: date)).\(fileExtension)"
    }

    /// The photo picker hands over a temporary copy. Its name is the original (`IMG_0012.jpeg`)
    /// on some paths and a generated UUID on others; keep only the former.
    public static func pickedPhotoName(
        receivedName: String?,
        date: Date,
        timeZone: TimeZone = .current
    ) -> String {
        let received = receivedName ?? ""
        let stem = (received as NSString).deletingPathExtension
        let fileExtension = normalizedExtension((received as NSString).pathExtension)

        guard !looksGenerated(stem: stem) else {
            return photoFallbackName(date: date, fileExtension: fileExtension, timeZone: timeZone)
        }
        return received
    }

    static func looksGenerated(stem: String) -> Bool {
        if stem.trimmingCharacters(in: .whitespaces).isEmpty {
            return true
        }
        if UUID(uuidString: stem) != nil {
            return true
        }

        // Long bare hex runs are content hashes or stripped UUIDs, never a camera name.
        let hexDigits = CharacterSet(charactersIn: "0123456789abcdefABCDEF-")
        let isHexRun = stem.unicodeScalars.allSatisfy { hexDigits.contains($0) }
        return isHexRun && stem.count >= 16
    }

    private static func normalizedExtension(_ raw: String) -> String {
        let lowered = raw.lowercased()
        switch lowered {
        case "":
            return "jpg"
        case "jpeg":
            return "jpg"
        default:
            return lowered
        }
    }
}
