extension Content {
    /// Selects the body text and its media type.
    ///
    /// - Parameters:
    ///   - part: The part to search.
    ///   - preferred: The media type that an alternative part prefers; the other text type is the fallback.
    static func select(_ part: Part, preferring preferred: String = "text/plain") -> (body: String, mediaType: String)? {
        let fallback = preferred == "text/plain" ? "text/html" : "text/plain"
        let select = { (part: Part) in Self.select(part, preferring: preferred) }
        guard !part.isAttachment, part.failure == nil else { return nil }
        if let text = part.text, ["text/plain", "text/html"].contains(part.mediaType) {
            return (text, part.mediaType)
        }
        if part.mediaType == "multipart/related" {
            let root: Part?
            if let start = part.parameters["start"] {
                root = part.children.first { $0.header("content-id") == start }
            } else {
                root = part.children.first
            }
            return root.flatMap(select)
        }
        if part.mediaType == "multipart/alternative" {
            let candidates = part.children.compactMap(select)
            return candidates.last { $0.mediaType == preferred } ?? candidates.last { $0.mediaType == fallback }
        }
        if part.mediaType == "multipart/signed" {
            return part.children.first.flatMap(select)
        }
        for child in part.children {
            if let body = select(child) { return body }
        }
        return nil
    }

    /// Returns the attachments of a part and the parts that it contains.
    static func attachments(_ part: Part) -> [Attachment] {
        attachmentParts(part).map(\.attachment)
    }

    /// Returns the attachments of a message with the parts that they describe, in the order of ``attachments(_:)``.
    /// - Parameters:
    ///   - part: The root entity of a message.
    ///   - section: The section number of `part`, which is empty for a multipart root.
    static func attachmentParts(_ part: Part, section: String? = nil) -> [(attachment: Attachment, part: Part)] {
        let section = section ?? (part.mediaType.hasPrefix("multipart/") ? "" : "1")
        var attachments: [(attachment: Attachment, part: Part)] = []
        if part.filename != nil || part.isStoredSeparately {
            attachments.append(
                (
                    Attachment(
                        mediaType: part.mediaType,
                        filename: part.filename,
                        isStoredSeparately: part.isStoredSeparately,
                        section: section
                    ),
                    part
                )
            )
        }
        // An attached message is one attachment, not a container of exposed files.
        if !part.isAttachment {
            for (index, child) in part.children.enumerated() {
                let childSection: String
                if part.mediaType == "message/rfc822" {
                    // The embedded message continues the numbering below its container.
                    childSection = child.mediaType.hasPrefix("multipart/") ? section : section + ".1"
                } else {
                    childSection = section.isEmpty ? "\(index + 1)" : "\(section).\(index + 1)"
                }
                attachments += attachmentParts(child, section: childSection)
            }
        }
        return attachments
    }

    /// Returns the failure that best explains a missing body.
    ///
    /// Encrypted and partial content take precedence over other failures.
    /// Failures inside attachments do not explain a missing body.
    static func failure(in part: Part) -> Failure? {
        var failures: [Failure] = []
        func collect(_ part: Part) {
            guard !part.isAttachment else { return }
            if let failure = part.failure { failures.append(failure) }
            part.children.forEach(collect)
        }
        collect(part)
        return failures.first { $0 == .encrypted } ?? failures.first { $0 == .partial } ?? failures.first
    }
}
