import Foundation
import ObjectiveC
import os

private let log = Logger(subsystem: "com.dictascade.app", category: "Keyboard")

/// The app the keyboard is typing in, so Dictascade can go back to it after
/// opening the microphone.
///
/// iOS 26.4 removed every direct way to ask (`_hostBundleID` is "<null>"), but
/// the keyboard arbiter still tells its clients which app owns the keyboard:
/// `-[_UIKeyboardArbiterClientInputDestination queue_keyboardChanged:onComplete:]`
/// gets a change whose `sourceBundleIdentifier` is the host. The messages only
/// arrive when `+[_UIKeyboardArbiterClient enabled]` is true, which it isn't in
/// a keyboard extension, so that is forced. Private API (same approach as
/// github.com/editorss/KeyboardHostBundleID): re-check on every iOS update;
/// without it the keyboard records by itself as before.
enum HostApp {
    private static let lock = NSLock()
    private static var captured: String?
    private static var installed = false

    static var bundleID: String? {
        lock.lock(); defer { lock.unlock() }
        return captured
    }

    static func install() {
        guard !installed else { return }
        installed = true
        let changedName = "queue_" + "keyboardChanged:onComplete:"
        guard let client: AnyClass = NSClassFromString("_UIKeyboard" + "ArbiterClient"),
              let destination: AnyClass = NSClassFromString("_UIKeyboard" + "ArbiterClientInputDestination"),
              let enabled = class_getClassMethod(client, NSSelectorFromString("enabled")),
              let changed = class_getInstanceMethod(destination, NSSelectorFromString(changedName))
        else {
            log.error("Host app detection unavailable on this iOS")
            return
        }
        let alwaysEnabled: @convention(block) (AnyObject) -> Bool = { _ in true }
        method_setImplementation(enabled, imp_implementationWithBlock(alwaysEnabled))

        typealias Original = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> Void
        let original = unsafeBitCast(method_getImplementation(changed), to: Original.self)
        let selector = NSSelectorFromString(changedName)
        let source = NSSelectorFromString("source" + "BundleIdentifier")
        let hook: @convention(block) (AnyObject, AnyObject?, AnyObject?) -> Void = { receiver, change, completion in
            if let change = change as? NSObject, change.responds(to: source) {
                let id = change.perform(source)?.takeUnretainedValue() as? String
                record(id)
            }
            original(receiver, selector, change, completion)
        }
        method_setImplementation(changed, imp_implementationWithBlock(hook))
    }

    /// Asks the arbiter for the current state (answered through the hook).
    static func refresh() {
        guard let client = NSClassFromString("_UIKeyboard" + "ArbiterClient") as? NSObject.Type else { return }
        let shared = NSSelectorFromString("automaticShared" + "ArbiterClient")
        guard client.responds(to: shared),
              let instance = client.perform(shared)?.takeUnretainedValue() as? NSObject else { return }
        let check = NSSelectorFromString("check" + "Connection")
        if instance.responds(to: check) { instance.perform(check) }
    }

    private static func record(_ id: String?) {
        // Dictascade itself while it is in front (then there is nowhere to go back to).
        guard let id, id.contains("."), id != "<null>" else { return }
        lock.lock(); defer { lock.unlock() }
        if captured != id { log.notice("Host app: \(id, privacy: .public)") }
        captured = id
    }
}
