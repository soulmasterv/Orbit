import Foundation

enum ClasseraReportChannel: String, Codable, CaseIterable, Identifiable {
    case whatsapp, sms, none
    var id: String { rawValue }
    var title: String { switch self { case .whatsapp: "WhatsApp"; case .sms: "SMS"; case .none: "Off" } }
}
struct ClasseraChannelState: Decodable {
    let selected: ClasseraReportChannel
    let revision: String
    let whatsapp_enabled: Bool
    let sms_enabled: Bool
    let sms_ready: Bool
    let sms_blocks: [String]
    var valid: Bool { revision.count == 64 && whatsapp_enabled == (selected == .whatsapp) && sms_enabled == (selected == .sms) }
    var smsStatus: String? {
        let reasons = sms_blocks.compactMap { code -> String? in
            switch code {
            case "production_disabled": "SMS production approval pending"
            case "sms_authorization_missing": "SMS authorization missing"
            case "number_unverified": "Number unverified"
            case "subscription_ineligible": "Subscription not eligible"
            default: "Delivery requirement unavailable"
            }
        }
        return reasons.isEmpty ? nil : reasons.joined(separator: " · ")
    }
}
struct ClasseraChannelChange: Encodable, Identifiable {
    let request_id: String
    let class_name: String
    let channel: ClasseraReportChannel
    let expected_revision: String
    let expected_identity_revision: String
    var sms_confirmed: Bool { channel == .sms }
    enum CodingKeys: String, CodingKey { case request_id, class_name, channel, expected_revision, expected_identity_revision, sms_confirmed }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(request_id, forKey: .request_id); try values.encode(class_name, forKey: .class_name)
        try values.encode(channel, forKey: .channel); try values.encode(expected_revision, forKey: .expected_revision)
        try values.encode(expected_identity_revision, forKey: .expected_identity_revision); try values.encode(sms_confirmed, forKey: .sms_confirmed)
    }
    var id: String { request_id }
    init(student: ClasseraSMSStudent, subscription: ClasseraSMSStudent.Subscription, channel: ClasseraReportChannel) {
        request_id = UUID().uuidString.lowercased(); class_name = subscription.class_name; self.channel = channel
        expected_revision = subscription.channels?.revision ?? ""; expected_identity_revision = student.identity_revision
    }
    var valid: Bool { UUID(uuidString: request_id) != nil && ["12F","12E"].contains(class_name) && expected_revision.count == 64 && expected_identity_revision.count == 64 }
}
