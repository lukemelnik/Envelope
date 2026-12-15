import Foundation
import Testing

@testable import Envelope

extension MailTests {
    @Suite(.timeLimit(.minutes(1)))
    struct AttachmentTests {
        let store: MailStore
        let messages: URL
        let identifier: Message.Identifier

        /// The original bytes of the base64 attachment, which are not valid UTF-8.
        static let binary = Data([0x00, 0xFF, 0x10, 0x80, 0x7F, 0x0D, 0x0A, 0xC3, 0x28])

        init() throws {
            store = try MailStore()
            messages = store.mailbox.appendingPathComponent("Data/1/Messages")
            try FileManager.default.createDirectory(at: messages, withIntermediateDirectories: true)
            identifier = try #require(Message.Identifier("V10:1:1"))
        }

        /// Writes the message file of message 1 and returns a store that reads it.
        func write(_ mime: String, partial: Bool = false) throws -> Store {
            try store.emlx(mime).write(to: messages.appendingPathComponent(partial ? "1.partial.emlx" : "1.emlx"))
            return Store(root: store.root)
        }

        static let mixed = """
            Message-ID: <one@example.com>
            Subject: Files
            MIME-Version: 1.0
            Content-Type: multipart/mixed; boundary="outer"

            --outer
            Content-Type: text/plain

            See attached.
            --outer
            Content-Type: application/octet-stream; name="data.bin"
            Content-Disposition: attachment; filename="data.bin"
            Content-Transfer-Encoding: base64

            \(binary.base64EncodedString())
            --outer
            Content-Type: multipart/mixed; boundary="inner"

            --inner
            Content-Type: text/plain; charset=utf-8
            Content-Disposition: attachment; filename="note.txt"
            Content-Transfer-Encoding: quoted-printable

            caf=C3=A9 =3D 1
            --inner--
            --outer--
            """

        static let separate = """
            Message-ID: <one@example.com>
            Subject: Report
            MIME-Version: 1.0
            Content-Type: multipart/mixed; boundary="outer"

            --outer
            Content-Type: text/plain

            The report is attached.
            --outer
            Content-Type: application/pdf; name=report.pdf
            Content-Disposition: attachment; filename=report.pdf
            Content-Transfer-Encoding: base64
            X-Apple-Content-Length: 12

            --outer--
            """

        /// Creates the folder of the separately stored part with section 2 and returns it.
        func separateFolder() throws -> URL {
            let folder = messages.deletingLastPathComponent().appendingPathComponent("Attachments/1/2")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }

        @Test("An inline base64 attachment returns the original bytes")
        func inlineBase64() async throws {
            let mailStore = try write(Self.mixed)
            let content = try await mailStore.content(for: identifier)
            #expect(content.attachments.map(\.section) == ["2", "3.1"])
            let attachment = try await mailStore.attachment(for: identifier, at: 0, maximumSize: 1_000)
            #expect(attachment.data == Self.binary)
            #expect(attachment.filename == "data.bin")
            #expect(attachment.mediaType == "application/octet-stream")
        }

        @Test("A nested quoted-printable attachment has a nested section and decodes")
        func nestedQuotedPrintable() async throws {
            let mailStore = try write(Self.mixed)
            let attachment = try await mailStore.attachment(for: identifier, at: 1, maximumSize: 1_000)
            #expect(attachment.data == Data("café = 1".utf8))
            #expect(attachment.filename == "note.txt")
        }

        @Test("A file that holds another message throws")
        func mismatchedMessage() async throws {
            let mailStore = try write(Self.mixed.replacingOccurrences(of: "<one@example.com>", with: "<two@example.com>"))
            await #expect(throws: EmlxError.messageMismatch) {
                try await mailStore.attachment(for: identifier, at: 0, maximumSize: 1_000)
            }
        }

        @Test("An unsupported transfer encoding throws")
        func unsupportedEncoding() async throws {
            let mailStore = try write(Self.mixed.replacingOccurrences(of: "base64\n", with: "uuencode\n"))
            await #expect(throws: EmlxError.self) {
                try await mailStore.attachment(for: identifier, at: 0, maximumSize: 1_000)
            }
        }

        @Test("An index outside the attachment list throws")
        func outOfRange() async throws {
            let mailStore = try write(Self.mixed)
            for index in [2, -1] {
                await #expect(throws: MailError.attachmentNotFound) {
                    try await mailStore.attachment(for: identifier, at: index, maximumSize: 1_000)
                }
            }
        }

        @Test("A decoded attachment over the limit throws with its size")
        func inlineTooLarge() async throws {
            let mailStore = try write(Self.mixed)
            await #expect(throws: MailError.attachmentTooLarge(size: Self.binary.count, limit: 4)) {
                try await mailStore.attachment(for: identifier, at: 0, maximumSize: 4)
            }
        }

        @Test("A separately stored attachment is read from the Attachments folder")
        func separateFile() async throws {
            let mailStore = try write(Self.separate, partial: true)
            let content = try await mailStore.content(for: identifier)
            #expect(content.attachments.map(\.section) == ["2"])
            // The name on disk differs from the MIME name, and it is the only file.
            try Data("%PDF-example".utf8).write(to: separateFolder().appendingPathComponent("other.pdf"))
            let attachment = try await mailStore.attachment(for: identifier, at: 0, maximumSize: 100)
            #expect(attachment.data == Data("%PDF-example".utf8))
            #expect(attachment.filename == "report.pdf")
        }

        @Test("With several files, the file named like the part is read")
        func separateFilePrefersName() async throws {
            let mailStore = try write(Self.separate, partial: true)
            let folder = try separateFolder()
            try Data("wrong".utf8).write(to: folder.appendingPathComponent("a.pdf"))
            try Data("right".utf8).write(to: folder.appendingPathComponent("report.pdf"))
            #expect(try await mailStore.attachment(for: identifier, at: 0, maximumSize: 100).data == Data("right".utf8))
            try FileManager.default.removeItem(at: folder.appendingPathComponent("report.pdf"))
            try Data("other".utf8).write(to: folder.appendingPathComponent("b.pdf"))
            await #expect(throws: MailError.attachmentNotDownloaded) {
                try await mailStore.attachment(for: identifier, at: 0, maximumSize: 100)
            }
        }

        @Test("A missing separate file throws that it is not downloaded")
        func separateMissing() async throws {
            let mailStore = try write(Self.separate, partial: true)
            await #expect(throws: MailError.attachmentNotDownloaded) {
                try await mailStore.attachment(for: identifier, at: 0, maximumSize: 100)
            }
            _ = try separateFolder()
            await #expect(throws: MailError.attachmentNotDownloaded) {
                try await mailStore.attachment(for: identifier, at: 0, maximumSize: 100)
            }
        }

        @Test("A separate file over the limit throws with its size")
        func separateTooLarge() async throws {
            let mailStore = try write(Self.separate, partial: true)
            try Data(repeating: 1, count: 50).write(to: separateFolder().appendingPathComponent("report.pdf"))
            await #expect(throws: MailError.attachmentTooLarge(size: 50, limit: 10)) {
                try await mailStore.attachment(for: identifier, at: 0, maximumSize: 10)
            }
        }

        @Test("A symbolic link to a file outside the store is refused")
        func symbolicLinkOutside() async throws {
            let mailStore = try write(Self.separate, partial: true)
            let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data("secret".utf8).write(to: outside)
            defer { try? FileManager.default.removeItem(at: outside) }
            try FileManager.default.createSymbolicLink(
                at: separateFolder().appendingPathComponent("report.pdf"),
                withDestinationURL: outside
            )
            await #expect(throws: MailError.self) {
                try await mailStore.attachment(for: identifier, at: 0, maximumSize: 100)
            }
        }

        @Test("A symbolic link to a folder outside the store is refused")
        func symbolicLinkFolderOutside() async throws {
            let mailStore = try write(Self.separate, partial: true)
            let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data("secret".utf8).write(to: outside.appendingPathComponent("report.pdf"))
            defer { try? FileManager.default.removeItem(at: outside) }
            let attachments = messages.deletingLastPathComponent().appendingPathComponent("Attachments/1")
            try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: attachments.appendingPathComponent("2"),
                withDestinationURL: outside
            )
            await #expect(throws: MailError.self) {
                try await mailStore.attachment(for: identifier, at: 0, maximumSize: 100)
            }
        }
    }
}
