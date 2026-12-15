import Foundation

extension Store {
    /// Reads the readable content of a message and checks that the file holds the message.
    ///
    /// The store looks up the current record, closes its connection,
    /// and then reads and parses the message file.
    /// When the mailbox has no complete `.emlx` file for the message,
    /// the store reads its `.partial.emlx` file,
    /// and ``Content/attachments`` reports the parts that Mail stores separately.
    /// When the index records an RFC 5322 Message-ID,
    /// the parser compares it with the Message-ID in the file.
    /// - Parameter identifier: The identifier of a message from an earlier search.
    /// - Returns: The decoded headers, body, and attachments of the message.
    /// - Throws: A ``MailError`` if the message or its file cannot be found or read,
    ///   an ``EmlxError`` if the file does not contain a readable body or holds another message,
    ///   or `CancellationError`.
    public func content(for identifier: Message.Identifier) throws -> Content {
        try readMessage(identifier) { file in
            try Content(emlx: file.data, expectedMessageID: file.message.messageID)
        }
    }
}

/// The decoded bytes of one attachment of a message.
public struct AttachmentData: Sendable, Hashable {
    /// The filename from the message, if the part has one.
    public let filename: String?
    /// The lowercased media type, such as `image/png`.
    public let mediaType: String
    /// The decoded content of the attachment.
    public let data: Data
}

extension Store {
    /// Reads the decoded bytes of one attachment of a message.
    ///
    /// The index addresses ``Content/attachments`` of the same message.
    /// A part that the `.emlx` file holds is decoded from its transfer encoding.
    /// A part that Mail stores separately is read from
    /// `Attachments/<message row>/<section>/` beside the `Messages` folder of the message file,
    /// where `<section>` is ``Content/Attachment/section``.
    /// The file must be a regular file inside the store, and the store does not read more than `maximumSize` bytes.
    /// - Parameters:
    ///   - identifier: The identifier of a message from an earlier search.
    ///   - index: The position of the attachment in ``Content/attachments``.
    ///   - maximumSize: The largest decoded size in bytes that the store returns.
    /// - Returns: The filename, media type, and bytes of the attachment.
    /// - Throws: ``MailError/attachmentNotFound`` if `index` is out of range,
    ///   ``MailError/attachmentNotDownloaded`` if Mail has not stored the separate file on this Mac,
    ///   ``MailError/attachmentTooLarge(size:limit:)`` if the attachment is larger than `maximumSize`,
    ///   ``MailError/notContained(_:)`` or ``MailError/messageFileNotRegular`` if the separate file is not a regular file in the store,
    ///   another ``MailError`` if the message or its file cannot be found or read,
    ///   an ``EmlxError`` if the message cannot be parsed or the part uses an unsupported transfer encoding,
    ///   or `CancellationError`.
    public func attachment(for identifier: Message.Identifier, at index: Int, maximumSize: Int) throws -> AttachmentData {
        let (record, version) = try withDatabase { database in
            (try database.record(for: identifier), database.versionURL)
        }
        // The connection is closed here, before file I/O and parsing.
        return try files.readFile(record, version: version) { data, url in
            let payload = try Container(data: data).payload
            let message: Part
            do {
                message = try Parser.parse(payload, checkCancellation: { try Task.checkCancellation() })
            } catch let failure as Failure {
                throw Content.error(for: failure)
            }
            // As in content(for:), the file must hold the message that the index names.
            if let expected = record.messageID, expected.contains("@") {
                guard message.header("message-id").map(Content.unbracketed) == Content.unbracketed(expected) else {
                    throw EmlxError.messageMismatch
                }
            }
            let entries = Content.attachmentParts(message)
            guard entries.indices.contains(index) else { throw MailError.attachmentNotFound }
            let (attachment, part) = entries[index]

            let bytes: Data
            if part.isStoredSeparately {
                bytes = try Self.separateFile(
                    of: attachment,
                    row: record.id.rowID,
                    messageFile: url,
                    version: version,
                    maximumSize: maximumSize
                )
            } else {
                let budget = Budget(Limits()) { try Task.checkCancellation() }
                let encoding = try budget.parameters(part.header("content-transfer-encoding") ?? "7bit").0.lowercased()
                let decoded: [UInt8]
                do {
                    decoded = try budget.transfer(Array(payload)[part.bodyRange], encoding: encoding)
                } catch let failure as Failure {
                    throw Content.error(for: failure)
                }
                guard decoded.count <= maximumSize else {
                    throw MailError.attachmentTooLarge(size: decoded.count, limit: maximumSize)
                }
                bytes = Data(decoded)
            }
            try Task.checkCancellation()
            return AttachmentData(filename: attachment.filename, mediaType: attachment.mediaType, data: bytes)
        }
    }

    /// Reads the file in which Mail stores an attachment.
    private static func separateFile(
        of attachment: Content.Attachment,
        row: Int64,
        messageFile: URL,
        version: URL,
        maximumSize: Int
    ) throws -> Data {
        let directory = messageFile.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Attachments")
            .appendingPathComponent("\(row)")
            .appendingPathComponent(attachment.section)
        // A missing folder cannot be checked for containment, and holds nothing to read.
        guard FileManager.default.fileExists(atPath: directory.path) else { throw MailError.attachmentNotDownloaded }
        guard directory.isContained(in: version) else { throw MailError.notContained(directory) }
        let entries =
            (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
        guard !entries.isEmpty else { throw MailError.attachmentNotDownloaded }
        // The name on disk can differ from the MIME filename, so a single file is the attachment.
        let file: URL
        if entries.count == 1, let only = entries.first {
            file = only
        } else if let named = entries.first(where: { $0.lastPathComponent == attachment.filename }) {
            file = named
        } else {
            throw MailError.attachmentNotDownloaded
        }
        guard file.isContained(in: version) else { throw MailError.notContained(file) }

        try Task.checkCancellation()
        guard let handle = try? FileHandle(forReadingFrom: file.resolvingSymlinksInPath()) else {
            throw MailError.attachmentNotDownloaded
        }
        defer { try? handle.close() }
        // Check the opened file, not the path, which can change after the check above.
        var status = stat()
        guard fstat(handle.fileDescriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw MailError.messageFileNotRegular
        }
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(handle.fileDescriptor, F_GETPATH, &path) == 0,
            URL(fileURLWithPath: String(cString: path)).isContained(in: version)
        else {
            throw MailError.notContained(file)
        }
        guard status.st_size <= maximumSize else {
            throw MailError.attachmentTooLarge(size: Int(status.st_size), limit: maximumSize)
        }
        // A read can return fewer bytes than requested before the end of the file.
        var data = Data()
        while data.count <= maximumSize, let chunk = try handle.read(upToCount: maximumSize + 1 - data.count),
            !chunk.isEmpty
        {
            data.append(chunk)
        }
        guard data.count <= maximumSize else {
            throw MailError.attachmentTooLarge(size: data.count, limit: maximumSize)
        }
        return data
    }
}
