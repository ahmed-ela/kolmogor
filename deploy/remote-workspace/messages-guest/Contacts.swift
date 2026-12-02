import Contacts
import Foundation

struct ContactsAction: Decodable {
    let tool: String
    var query: String?
    var id: String?
    var name: String?
    var offset: Int?
}

struct ContactsPage: Encodable {
    var items: [[String: String]] = []
    var nextOffset: Int?
}

struct GuestReceipt: Encodable {
    let id: UUID
    let status: String
    var page: ContactsPage?

    enum CodingKeys: CodingKey { case id, status, page }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id.uuidString.lowercased(), forKey: .id)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(page, forKey: .page)
    }
}

private struct PageBuilder {
    let offset: Int
    var seen = 0
    var page = ContactsPage()

    // Fetch one more matching item to distinguish a full last page from a continuation.
    mutating func append(_ row: [String: String]) -> Bool {
        defer { seen += 1 }
        if seen < offset { return true }
        var next = page.items
        next.append(row)
        if next.count > 12 || ((try? JSONEncoder().encode(next).count) ?? Int.max) > 6500 {
            page.nextOffset = offset + page.items.count
            return false
        }
        page.items = next
        return true
    }
}

private func displayText(_ value: String, bytes: Int, fallback: String) -> String {
    let cleaned = value.components(separatedBy: CharacterSet.controlCharacters.union(
        CharacterSet(charactersIn: "\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2066}\u{2067}\u{2068}\u{2069}"))).joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    var result = ""
    for c in cleaned {
        guard result.utf8.count + String(c).utf8.count <= bytes else { break }
        result.append(c)
    }
    return result.isEmpty ? fallback : result
}

// This boundary only fetches unified contacts. It has no save or delete operation.
final class AppleContacts {
    private let store: CNContactStore
    private let authorization: () -> CNAuthorizationStatus
    private var requestedPermission = false
    private let nameKeys: [CNKeyDescriptor] = [CNContactIdentifierKey as CNKeyDescriptor,
        CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactOrganizationNameKey as CNKeyDescriptor]

    init(store: CNContactStore = CNContactStore(),
         authorization: @escaping () -> CNAuthorizationStatus = { CNContactStore.authorizationStatus(for: .contacts) }) {
        self.store = store
        self.authorization = authorization
    }

    static func name(_ contact: CNContact) -> String {
        let name = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
        return displayText(name.isEmpty ? contact.organizationName : name, bytes: 256, fallback: "Unnamed contact")
    }

    static func routes(_ contact: CNContact, offset: Int) -> ContactsPage {
        var result = PageBuilder(offset: offset)
        func append(_ kind: String, _ value: String, _ label: String?) -> Bool {
            guard !value.isEmpty, value.utf8.count <= 512 else { return true }
            let clean = displayText(value, bytes: 512, fallback: "")
            guard clean == value, !clean.isEmpty else { return true }
            let labelText = label.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? ""
            return result.append(["kind":kind,"value":value,"label":displayText(labelText, bytes:128, fallback:kind)])
        }
        for number in contact.phoneNumbers {
            if !append("phone", number.value.stringValue, number.label) { return result.page }
        }
        for email in contact.emailAddresses {
            if !append("email", email.value as String, email.label) { break }
        }
        return result.page
    }

    func read(_ action: ContactsAction, job: UUID) -> GuestReceipt {
        func status(_ text: String) -> GuestReceipt { GuestReceipt(id: job, status: text) }
        let offset = action.offset ?? 0
        guard offset >= 0 && offset <= Int(Int32.max),
              action.tool == "contacts_list" || action.tool == "contacts_get" else { return status("contacts_failed") }
        let access = authorization()
        if access == .notDetermined {
            if !requestedPermission {
                requestedPermission = true
                // A person may be away from the VM. Return promptly while macOS presents consent.
                store.requestAccess(for: .contacts) { _, _ in }
            }
            return status("contacts_permission")
        }
        guard access == .authorized else { return status("contacts_permission") }
        do {
            let page: ContactsPage
            if action.tool == "contacts_list" {
                let request = CNContactFetchRequest(keysToFetch: nameKeys)
                request.sortOrder = .userDefault
                if let query = action.query, !query.isEmpty {
                    request.predicate = CNContact.predicateForContacts(matchingName: query)
                }
                var result = PageBuilder(offset: offset)
                try store.enumerateContacts(with: request) { contact, stop in
                    if !result.append(["id":contact.identifier,"name":Self.name(contact)]) { stop.pointee = true }
                }
                page = result.page
            } else {
                guard let id = action.id, let name = action.name else { return status("contacts_failed") }
                let keys = nameKeys + [CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor]
                let contact = try store.unifiedContact(withIdentifier: id, keysToFetch: keys)
                guard Self.name(contact) == name else { return status("contacts_stale") }
                page = Self.routes(contact, offset: offset)
            }
            return GuestReceipt(id: job, status: "contacts_page", page: page)
        } catch let error as NSError {
            if error.domain == CNErrorDomain {
                if error.code == CNError.Code.authorizationDenied.rawValue { return status("contacts_permission") }
                if error.code == CNError.Code.recordDoesNotExist.rawValue { return status("contacts_stale") }
            }
            return status("contacts_failed")
        }
    }
}
