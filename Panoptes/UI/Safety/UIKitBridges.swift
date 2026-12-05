import ContactsUI
import MessageUI
import SwiftUI

/// The system Messages composer, prefilled. Check `MessageComposer.canSend` first.
struct MessageComposer: UIViewControllerRepresentable {
    let recipients: [String]
    let body: String
    var onFinish: () -> Void = {}

    static var canSend: Bool { MFMessageComposeViewController.canSendText() }

    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let controller = MFMessageComposeViewController()
        controller.recipients = recipients
        controller.body = body
        controller.messageComposeDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: MFMessageComposeViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        let onFinish: () -> Void
        init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }

        func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
            controller.dismiss(animated: true)
            onFinish()
        }
    }
}

/// Presents the system contact picker for a phone number. It is presented from UIKit
/// directly: wrapped in a SwiftUI sheet, CNContactPickerViewController dismisses itself.
@MainActor
enum ContactPicker {
    private static var delegate: PickerDelegate?

    static func pickPhoneNumber(_ onPick: @escaping (PhoneContact) -> Void) {
        let picker = CNContactPickerViewController()
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        picker.predicateForEnablingContact = NSPredicate(format: "phoneNumbers.@count > 0")
        picker.predicateForSelectionOfContact = NSPredicate(format: "phoneNumbers.@count == 1")
        let delegate = PickerDelegate(onPick: onPick)
        Self.delegate = delegate
        picker.delegate = delegate
        topViewController()?.present(picker, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    final class PickerDelegate: NSObject, CNContactPickerDelegate {
        let onPick: (PhoneContact) -> Void
        init(onPick: @escaping (PhoneContact) -> Void) { self.onPick = onPick }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            guard let number = contact.phoneNumbers.first?.value.stringValue else { return }
            onPick(PhoneContact(name: Self.name(contact), number: number))
        }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contactProperty: CNContactProperty) {
            guard let number = (contactProperty.value as? CNPhoneNumber)?.stringValue else { return }
            onPick(PhoneContact(name: Self.name(contactProperty.contact), number: number))
        }

        private static func name(_ contact: CNContact) -> String {
            CNContactFormatter.string(from: contact, style: .fullName) ?? "Contact"
        }
    }
}
