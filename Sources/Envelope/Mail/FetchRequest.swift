import Foundation

extension Message {
    /// A metadata search of the local Mail index.
    ///
    /// Filters combine with AND.
    /// Results are ordered by received date and row identifier, newest first.
    public struct FetchRequest: Sendable, Hashable {
        /// The number of results that a request returns when it does not set a limit.
        public static let defaultLimit = 30
        /// The largest limit that a request can set.
        public static let maximumLimit = 100

        /// A substring of the sender's address or name to match without regard to case.
        ///
        /// Names match only if the index records them.
        public var sender: String?
        /// More substrings of the sender's address or name.
        ///
        /// A message matches when its sender matches ``sender`` or any of these.
        public var otherSenders: [String] = []
        /// Substrings of the sender's address or name that a message must not match.
        public var excludedSenders: [String] = []
        /// A substring of any recipient address to match without regard to case.
        ///
        /// A message matches when any of its To, Cc, or Bcc addresses contains the substring.
        public var recipient: String?
        /// A substring of the subject to match without regard to case.
        public var subject: String?
        /// More substrings of the subject.
        ///
        /// A message matches when its subject matches ``subject`` or any of these.
        public var otherSubjects: [String] = []
        /// Substrings of the subject that a message must not match.
        public var excludedSubjects: [String] = []
        /// The identifier of a mailbox that holds the message or applies it as a label.
        public var mailboxID: Mailbox.ID?
        /// The mailboxes whose messages the search can return, or `nil` for all mailboxes.
        ///
        /// A message matches when its home mailbox is in the set.
        /// Unlike ``mailboxID``, the set does not match label membership.
        /// The filter is meant to keep a search within whole accounts,
        /// so the set usually holds every mailbox of each chosen account.
        /// A message whose home mailbox is outside the set does not match,
        /// even if a mailbox in the set applies it as a label.
        /// An empty set matches no messages.
        /// Identifiers that are not in the index match nothing and are not an error.
        /// An identifier from another store throws ``MailError/storeChanged``.
        public var homeMailboxIDs: Set<Mailbox.ID>?
        /// The earliest received date to include.
        public var startDate: Date?
        /// The received date at which the range ends.
        ///
        /// The range excludes messages that Mail received at this date.
        public var endDate: Date?
        /// The read state to match, or `nil` to match both states.
        public var isRead: Bool?
        /// The maximum number of results, from 1 through ``maximumLimit``.
        public var limit: Int
        /// The position after which results start, or `nil` for the first page.
        ///
        /// Use ``Store/SearchResult/nextCursor`` from the previous page.
        public var cursor: Cursor?
        /// The row identifier of one message to match.
        var rowID: Int64?

        /// Creates a search request.
        /// - Parameters:
        ///   - sender: A substring of the sender address to match without regard to case.
        ///   - recipient: A substring of any recipient address to match without regard to case.
        ///   - subject: A substring of the subject to match without regard to case.
        ///   - mailboxID: The identifier of a mailbox that holds the message or applies it as a label.
        ///   - homeMailboxIDs: The mailboxes whose messages the search can return, or `nil` for all mailboxes.
        ///   - startDate: The earliest received date to include.
        ///   - endDate: The received date at which the range ends.
        ///   - isRead: The read state to match, or `nil` to match both states.
        ///   - limit: The maximum number of results, from 1 through ``maximumLimit``.
        ///   - cursor: The position after which results start, or `nil` for the first page.
        public init(
            sender: String? = nil,
            recipient: String? = nil,
            subject: String? = nil,
            mailboxID: Mailbox.ID? = nil,
            homeMailboxIDs: Set<Mailbox.ID>? = nil,
            startDate: Date? = nil,
            endDate: Date? = nil,
            isRead: Bool? = nil,
            limit: Int = FetchRequest.defaultLimit,
            cursor: Cursor? = nil
        ) {
            self.sender = sender
            self.recipient = recipient
            self.subject = subject
            self.mailboxID = mailboxID
            self.homeMailboxIDs = homeMailboxIDs
            self.startDate = startDate
            self.endDate = endDate
            self.isRead = isRead
            self.limit = limit
            self.cursor = cursor
        }

        /// Creates a request for the message with a row identifier.
        init(rowID: Int64) {
            self.init()
            self.rowID = rowID
        }

        /// Checks the limit and the date range.
        /// - Throws: A ``ValidationError`` that describes the first invalid value.
        func validate() throws {
            guard (1 ... Self.maximumLimit).contains(limit) else {
                throw ValidationError.limitOutOfRange
            }
            if let startDate, let endDate, startDate >= endDate {
                throw ValidationError.invalidDateRange
            }
        }

        /// Returns a condition that finds a term in a column without regard to case.
        ///
        /// An ASCII term uses SQLite's `lower()`, which is faster than the registered function.
        /// `instr`, unlike `LIKE`, has no wildcard characters to escape.
        static func contains(_ column: String, _ term: String) -> String {
            if term.allSatisfy(\.isASCII) {
                return "instr(lower(\(column)), lower(?)) > 0"
            }
            return "\(containsFunction)(\(column), ?)"
        }

        /// What a statement returns.
        enum Output: Equatable {
            /// One page of messages.
            case page
            /// The number of matches, without pagination.
            case count
            /// The number of matches for each sender, largest first.
            case senders(limit: Int)
        }

        /// Returns the SQL for the request and its bound values, in placeholder order.
        /// - Parameters:
        ///   - matchesLabels: Whether the mailbox filter also matches label membership.
        ///   - hasNames: Whether the index records sender names.
        ///   - output: What the statement returns.
        func statement(matchesLabels: Bool, hasNames: Bool = false, output: Output = .page) -> (
            sql: String, bindings: [Database.Binding]
        ) {
            /// Returns a subquery for the addresses that match any of the terms.
            func matchingAddresses(_ terms: [String]) -> (sql: String, bindings: [Database.Binding]) {
                let columns = hasNames ? ["address", "comment"] : ["address"]
                let matches = terms.flatMap { term in columns.map { (Self.contains($0, term), Database.Binding.text(term)) } }
                return (
                    "SELECT ROWID FROM addresses WHERE \(matches.map(\.0).joined(separator: " OR "))", matches.map(\.1)
                )
            }

            let senders = (sender.map { [$0] } ?? []) + otherSenders
            let subjects = (subject.map { [$0] } ?? []) + otherSubjects
            var conditions: [String] = []
            var bindings: [Database.Binding] = []

            // Address filters match the addresses table once, then compare row IDs for each message,
            // instead of reading and lowercasing an address for every message in the scan.
            if !senders.isEmpty {
                // The unary `+` keeps the newest-first scan if Mail indexes the sender column,
                // so a term that matches many addresses still stops after one page.
                let addresses = matchingAddresses(senders)
                conditions.append("+m.sender IN (\(addresses.sql))")
                bindings += addresses.bindings
            }
            if !excludedSenders.isEmpty {
                let addresses = matchingAddresses(excludedSenders)
                conditions.append("(m.sender IS NULL OR m.sender NOT IN (\(addresses.sql)))")
                bindings += addresses.bindings
            }
            if let recipient {
                conditions.append(
                    """
                    EXISTS (SELECT 1 FROM recipients r WHERE r.message = m.ROWID AND r.address IN \
                    (SELECT ROWID FROM addresses WHERE \(Self.contains("address", recipient))))
                    """
                )
                bindings.append(.text(recipient))
            }
            if !subjects.isEmpty {
                conditions.append("(\(subjects.map { Self.contains("s.subject", $0) }.joined(separator: " OR ")))")
                bindings += subjects.map { .text($0) }
            }
            for subject in excludedSubjects {
                // A message without a subject has nothing to exclude.
                conditions.append("NOT COALESCE(\(Self.contains("s.subject", subject)), 0)")
                bindings.append(.text(subject))
            }
            if let mailboxID {
                if matchesLabels {
                    conditions.append(
                        """
                        (m.mailbox = ? OR EXISTS \
                        (SELECT 1 FROM labels l WHERE l.message_id = m.ROWID AND l.mailbox_id = ?))
                        """
                    )
                    bindings += [.integer(mailboxID.rowID), .integer(mailboxID.rowID)]
                } else {
                    conditions.append("m.mailbox = ?")
                    bindings.append(.integer(mailboxID.rowID))
                }
            }
            if let homeMailboxIDs {
                if homeMailboxIDs.isEmpty {
                    conditions.append("0")
                } else {
                    let rowIDs = homeMailboxIDs.map(\.rowID).sorted()
                    let placeholders = Array(repeating: "?", count: rowIDs.count).joined(separator: ", ")
                    conditions.append("m.mailbox IN (\(placeholders))")
                    bindings += rowIDs.map { .integer($0) }
                }
            }
            if let startDate {
                conditions.append("m.date_received >= ?")
                bindings.append(.double(startDate.timeIntervalSince1970))
            }
            if let endDate {
                conditions.append("m.date_received < ?")
                bindings.append(.double(endDate.timeIntervalSince1970))
            }
            if let isRead {
                conditions.append("m.read = ?")
                bindings.append(.integer(isRead ? 1 : 0))
            }
            if let rowID {
                conditions.append("m.ROWID = ?")
                bindings.append(.integer(rowID))
            }
            if let cursor, output == .page {
                // Results are newest first, so the next page starts below the cursor.
                conditions.append("(m.date_received < ? OR (m.date_received = ? AND m.ROWID < ?))")
                bindings += [.double(cursor.receivedTimestamp), .double(cursor.receivedTimestamp), .integer(cursor.rowID)]
            }
            if output == .page {
                // One extra row shows whether another page follows.
                bindings.append(.integer(Int64(limit) + 1))
            }

            let whereClause =
                conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
            let name = hasNames ? "a.comment" : "NULL"
            let columns: String
            let tail: String
            switch output {
            case .page:
                columns =
                    "m.ROWID, m.mailbox, b.url, s.subject, a.address, m.date_received, m.read, m.message_id, \(name)"
                tail = "ORDER BY m.date_received DESC, m.ROWID DESC LIMIT ?"
            case .count:
                columns = "COUNT(*)"
                tail = ""
            case .senders:
                columns = "m.sender AS sender, COUNT(*) AS total"
                tail = "GROUP BY m.sender"
            }
            // Both pages and counts exclude messages whose home mailbox is missing.
            var joins = ["JOIN mailboxes b ON b.ROWID = m.mailbox"]
            if output == .page || !subjects.isEmpty || !excludedSubjects.isEmpty {
                joins.append("LEFT JOIN subjects s ON s.ROWID = m.subject")
            }
            if output == .page {
                joins.append("LEFT JOIN addresses a ON a.ROWID = m.sender")
            }
            let sql = """
                SELECT \(columns)
                FROM messages m
                \(joins.joined(separator: "\n"))
                \(whereClause)
                \(tail)
                """
            guard case .senders(let limit) = output else { return (sql, bindings) }
            // The index has one address row for each name that an address used.
            // Counting by row first leaves few addresses to read and fold.
            let merged = """
                SELECT lower(a.address) AS address, MAX(\(name)), SUM(g.total) AS total
                FROM (\(sql)) g
                LEFT JOIN addresses a ON a.ROWID = g.sender
                GROUP BY lower(a.address)
                ORDER BY total DESC, address
                LIMIT \(limit)
                """
            return (merged, bindings)
        }
    }
}

extension Message.FetchRequest {
    /// A position in search results, after which the next page starts.
    ///
    /// A cursor names the last message of a page by its received date and row identifier,
    /// so messages that arrive between requests do not shift later pages, as an offset would.
    /// The string form round-trips through ``init(_:)``; treat it as opaque.
    public struct Cursor: Sendable, Hashable, LosslessStringConvertible {
        /// The name of the store directory, such as `V10`.
        let store: String
        /// The value of the index's `date_received` column for the message.
        let receivedTimestamp: Double
        /// The row identifier of the message.
        let rowID: Int64

        /// Creates a cursor that starts the next page after a message.
        /// - Parameter message: The last message of a page.
        public init(after message: Message) {
            store = message.id.store
            receivedTimestamp = message.receivedTimestamp
            rowID = message.id.rowID
        }

        /// Creates a cursor from its string form.
        ///
        /// The initializer returns `nil` if the string is not the form that ``description`` returns.
        /// - Parameter description: The string form of a cursor.
        public init?(_ description: String) {
            let parts = description.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, !parts[0].isEmpty,
                let receivedTimestamp = Double(parts[1]), receivedTimestamp.isFinite,
                let rowID = Int64(parts[2]), rowID > 0
            else { return nil }
            store = String(parts[0])
            self.receivedTimestamp = receivedTimestamp
            self.rowID = rowID
        }

        /// The string form of the cursor, such as `V10:1704067200.0:345`.
        public var description: String {
            "\(store):\(receivedTimestamp):\(rowID)"
        }
    }
}
