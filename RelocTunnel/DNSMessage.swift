import Foundation

/// Minimal DNS wire-format helper.
///
/// Only two jobs: read the QNAME out of a query, and synthesise a well-formed NXDOMAIN reply that
/// mirrors the query's header and question section. Queries never use name compression, so the
/// reader does not follow pointers, and the writer never emits them.
enum DNSMessage {

    static let headerLength = 12

    /// QNAME of the first question, lower-cased, without the trailing dot.
    static func questionName(_ message: Data) -> String? {
        let bytes = [UInt8](message)
        guard bytes.count > headerLength else { return nil }
        let questionCount = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        guard questionCount >= 1 else { return nil }

        var offset = headerLength
        var labels: [String] = []
        var steps = 0

        while offset < bytes.count {
            steps += 1
            guard steps <= 128 else { return nil }
            let length = Int(bytes[offset])
            if length == 0 {
                offset += 1
                break
            }
            // 0b11xxxxxx is a compression pointer; illegal inside a question section.
            guard length & 0xC0 == 0 else { return nil }
            guard offset + 1 + length <= bytes.count else { return nil }
            let slice = bytes[(offset + 1)..<(offset + 1 + length)]
            labels.append(String(decoding: slice, as: UTF8.self))
            offset += 1 + length
        }

        guard !labels.isEmpty else { return nil }
        return labels.joined(separator: ".").lowercased()
    }

    /// Byte offset just past the first question's QTYPE/QCLASS, or nil when the packet is malformed.
    static func endOfQuestion(_ bytes: [UInt8]) -> Int? {
        guard bytes.count > headerLength else { return nil }
        var offset = headerLength
        var steps = 0
        while offset < bytes.count {
            steps += 1
            guard steps <= 128 else { return nil }
            let length = Int(bytes[offset])
            if length == 0 {
                offset += 1
                break
            }
            guard length & 0xC0 == 0 else { return nil }
            offset += 1 + length
        }
        guard offset + 4 <= bytes.count else { return nil }
        return offset + 4
    }

    /// Reply that carries the query's ID + question and answers with an empty `rcode` result.
    static func errorReply(for query: Data, rcode: UInt8) -> Data? {
        let bytes = [UInt8](query)
        guard let questionEnd = endOfQuestion(bytes) else { return nil }

        var reply = Array(bytes[0..<questionEnd])
        // Flags: QR=1, keep opcode + RD, clear AA/TC, RA=1, Z untouched, RCODE=3 (NXDOMAIN).
        reply[2] = (reply[2] & 0xF9) | 0x80
        reply[3] = 0x80 | (reply[3] & 0x70) | (rcode & 0x0F)
        // ANCOUNT / NSCOUNT / ARCOUNT all zero.
        reply[6] = 0; reply[7] = 0
        reply[8] = 0; reply[9] = 0
        reply[10] = 0; reply[11] = 0
        return Data(reply)
    }

    /// NXDOMAIN: "this name does not exist". What locationd must see for the blocked hosts.
    static func nxdomainReply(for query: Data) -> Data? {
        errorReply(for: query, rcode: 3)
    }

    /// SERVFAIL: "I could not answer". Used when every upstream relay attempt failed.
    static func servfailReply(for query: Data) -> Data? {
        errorReply(for: query, rcode: 2)
    }

    /// True when `name` is one of `hosts` or a subdomain of one of them.
    static func matchesBlocked(_ name: String, hosts: [String]) -> Bool {
        let normalized = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !normalized.isEmpty else { return false }
        for host in hosts {
            let candidate = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if candidate.isEmpty { continue }
            if normalized == candidate || normalized.hasSuffix("." + candidate) { return true }
        }
        return false
    }
}
