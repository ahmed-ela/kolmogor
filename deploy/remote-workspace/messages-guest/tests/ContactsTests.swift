import Contacts
import Foundation

// An in-memory store exercises the native adapter without reading or modifying a person's contacts.
private final class FixtureStore: CNContactStore {
    var contacts: [CNMutableContact] = []
    var enumerations = 0
    var lookups = 0
    var permissionRequests = 0
    var sawNameFilter = false

    override func requestAccess(for entityType: CNEntityType, completionHandler: @escaping (Bool, Error?) -> Void) {
        permissionRequests += 1
        completionHandler(false, nil)
    }

    override func enumerateContacts(with request: CNContactFetchRequest,
                                    usingBlock block: (CNContact, UnsafeMutablePointer<ObjCBool>) -> Void) throws {
        enumerations += 1
        sawNameFilter = request.predicate != nil
        let keys = request.keysToFetch.compactMap { $0 as? String }
        precondition(!keys.contains(CNContactPhoneNumbersKey) && !keys.contains(CNContactEmailAddressesKey))
        precondition(!keys.contains(CNContactNoteKey))
        var stop = ObjCBool(false)
        for contact in contacts {
            block(contact, &stop)
            if stop.boolValue { break }
        }
    }

    override func unifiedContact(withIdentifier identifier: String, keysToFetch keys: [CNKeyDescriptor]) throws -> CNContact {
        lookups += 1
        let fields = keys.compactMap { $0 as? String }
        precondition(fields.contains(CNContactPhoneNumbersKey) && fields.contains(CNContactEmailAddressesKey))
        precondition(!fields.contains(CNContactNoteKey))
        guard let found = contacts.first(where: { $0.identifier == identifier }) else {
            throw NSError(domain: CNErrorDomain, code: CNError.Code.recordDoesNotExist.rawValue)
        }
        return found
    }
}

@main
private struct ContactsTests {
    static func main() throws {
        let store = FixtureStore()
        var access = CNAuthorizationStatus.notDetermined
        let reader = AppleContacts(store: store, authorization: { access })
        let job = UUID()
        let list = ContactsAction(tool: "contacts_list")
        precondition(reader.read(list, job: job).status == "contacts_permission")
        precondition(reader.read(list, job: job).status == "contacts_permission")
        access = .denied
        precondition(reader.read(list, job: job).status == "contacts_permission")
        precondition(store.permissionRequests == 1 && store.enumerations == 0 && store.lookups == 0)

        access = .authorized
        precondition(reader.read(list, job: job).page?.items == [])
        for index in 0..<13 {
            let person = CNMutableContact()
            person.givenName = "Fixture \(index)"
            store.contacts.append(person)
        }
        let contact = store.contacts[12]
        contact.phoneNumbers = (0..<12).map { i in
            CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "+120255501\(String(format: "%02d", i))"))
        }
        contact.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: "sample@example.invalid")]
        let first = reader.read(ContactsAction(tool: "contacts_list", query: "Fixture"), job: job)
        precondition(store.sawNameFilter && first.status == "contacts_page" && first.page?.nextOffset == 12)
        precondition(first.page?.items.allSatisfy { Set($0.keys) == ["id", "name"] } == true)
        let last = reader.read(ContactsAction(tool: "contacts_list", offset: 12), job: job)
        precondition(last.page?.items == [["id": contact.identifier, "name": "Fixture 12"]] && last.page?.nextOffset == nil)
        var details = ContactsAction(tool: "contacts_get", id: contact.identifier, name: "Fixture 12")
        let numbers = reader.read(details, job: job)
        precondition(numbers.page?.items.count == 12 && numbers.page?.nextOffset == 12)
        details.offset = 12
        let email = reader.read(details, job: job)
        precondition(email.page?.items.count == 1 && email.page?.items.first?["value"] == "sample@example.invalid")
        precondition(email.page?.nextOffset == nil)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(email)) as? [String: Any]
        precondition(object?["id"] as? String == job.uuidString.lowercased())
        details.name = "Another person"
        precondition(reader.read(details, job: job).status == "contacts_stale")
        details.id = "missing"
        precondition(reader.read(details, job: job).status == "contacts_stale")
        precondition(reader.read(ContactsAction(tool: "imessage_send"), job: job).status == "contacts_failed")
        print("Passed native Contacts permission, minimization, pagination and identity checks.")
    }
}
