import Foundation

struct ClasseraSMSDirectory: Decodable {
    struct ClassItem: Decodable, Identifiable { let id: String; let class_name: String }
    let version: Int; let production_approved: Bool; let students: [ClasseraSMSStudent]; let classes: [ClassItem]
    let exclusive_channels: Bool?
}

struct ClasseraSMSHistoryResponse: ClasseraVersioned {
    let version: Int
    let delivery_history: [[String: ClasseraSMSField]]
}

struct ClasseraSMSForceReceipt: Decodable {
    let version: Int
    let request_id: String
    let class_name: String
    let report_date: String
    let recipient_count: Int
    let queued: [Queued]
    struct Queued: Decodable, Identifiable {
        let phone: String
        let request_id: String
        let status: String
        var id: String { request_id }
    }
}
struct ClasseraSMSStudent: Decodable, Identifiable {
    struct Subscription: Decodable, Identifiable {
        struct Preference: Decodable {
            let opted_in: Bool; let revision: String; let verified_at: Double?; let evidence: String?
        }
        let class_name: String; let name: String?; let status: String; let can_opt_in: Bool; let sms: Preference
        let channels: ClasseraChannelState?
        let ai_enabled: ClasseraSMSField?
        var aiLabel: String {
            switch ai_enabled {
            case .number(let n)?: return n == 1 ? "AI" : n == 0 ? "No AI" : "Unavailable"
            case .flag(let b)?: return b ? "AI" : "No AI"
            case .null?: return "Not set"
            default: return "Unavailable"
            }
        }
        var statusLabel: String {
            switch status {
            case "active": return "Active"
            case "paused": return "Paused"
            case "opted_out": return "Opted out"
            case "waiting_for_class": return "Waiting"
            case "disabled": return "Inactive"
            default: return "Unavailable"
            }
        }
        var directoryLabel: String {
            "\(class_name) · \(channels == nil ? "Channel unavailable" : aiLabel)\(status == "active" ? "" : " · " + statusLabel)"
        }
        var aiStateLabel: String { aiLabel == "AI" ? "On" : aiLabel == "No AI" ? "Off" : aiLabel }
        var id: String { class_name }
    }
    let phone: String; let name: String; let activity_status: String; let identity_revision: String
    var isSuspended: Bool { ["suspended", "blocked"].contains(activity_status) }
    var activityLabel: String { isSuspended ? "Suspended" : activity_status.capitalized }
    let subscriptions: [Subscription]
    let consent_history: [[String: ClasseraSMSField]]?
    let delivery_history: [[String: ClasseraSMSField]]?
    let events: [[String: ClasseraSMSField]]?
    var id: String { phone }
}
indirect enum ClasseraSMSField: Decodable {
    case text(String), number(Double), flag(Bool), null, array([ClasseraSMSField]), object([String: ClasseraSMSField])
    init(from decoder: Decoder) throws {
        let v = try decoder.singleValueContainer()
        if v.decodeNil() { self = .null }
        else if let b = try? v.decode(Bool.self) { self = .flag(b) }
        else if let n = try? v.decode(Double.self) { self = .number(n) }
        else if let s = try? v.decode(String.self) { self = .text(s) }
        else if let a = try? v.decode([ClasseraSMSField].self) { self = .array(a) }
        else { self = .object(try v.decode([String: ClasseraSMSField].self)) }
    }
    var text: String? {
        switch self { case .text(let s): return s; case .number(let n): return String(format: "%.0f", n); case .flag(let b): return b ? "Yes" : "No"; default: return nil }
    }
    var timestamp: Double? { if case .number(let n) = self { return n }; return nil }
}
struct ClasseraSMSChange: Encodable {
    let class_name: String; let opted_in: Bool; let verification: String; let evidence: String
    let expected_revision: String; let expected_identity_revision: String
    init(student: ClasseraSMSStudent, subscription: ClasseraSMSStudent.Subscription, confirmed: Bool, evidence: String) {
        class_name = subscription.class_name; opted_in = confirmed
        verification = confirmed && subscription.sms.verified_at == nil ? "verify" : "keep"
        self.evidence = evidence.trimmingCharacters(in: .whitespacesAndNewlines)
        expected_revision = subscription.sms.revision; expected_identity_revision = student.identity_revision
    }
    var valid: Bool {
        ["12F", "12E"].contains(class_name) && ["verify", "keep"].contains(verification) &&
        (8...500).contains(evidence.count) && !expected_revision.isEmpty && !expected_identity_revision.isEmpty
    }
}

enum ClasseraSMSFormat {
    static func time(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "Not recorded" }
        return InternetTrackerFormat.time(value < 1e12 ? value * 1000 : value)
    }
}
