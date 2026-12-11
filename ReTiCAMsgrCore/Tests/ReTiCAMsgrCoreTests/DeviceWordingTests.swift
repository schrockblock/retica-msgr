import Testing
import Foundation
import ReTiCAInterfaces
@testable import ReTiCAMsgrCore

// The same text is read on an iPhone and on a Mac. A Mac user has no phone in their hand and
// nothing to tap, long-press or swipe; an iPhone user's text is what it always was. Each test
// names the mutation of the code under test that it must catch.
//
// Scenario matrix (text x platform):
//   explanations (14 topics)      phone: unchanged wording   Mac: no phone, no touch gesture
//   "Not sent" explanation        phone: Long-press          Mac: Right-click
//   failed-send notification      phone: Tap to retry.       Mac: Click to retry.
//   RNode / MeshCore "changes"    phone: tap Connect …       Mac: click Connect …
//   RNode pairing notice          phone: tap Connect RNode   Mac: click Connect RNode
//   Bluetooth permission message  phone: Settings            Mac: System Settings
//   explanations with no device word (sending, storedForPickup): the same on both

/// Words that only make sense on a touch screen or a phone.
private let touchWords = ["phone", "tap", "long-press", "swipe"]

/// Mutation: any explanation keeps "phone" (or a touch gesture) for the Mac.
@Test func noMacExplanationSpeaksOfAPhoneOrATouchGesture() {
    for topic in ExplainerTopic.allCases {
        let body = ReticulumExplainer.explainer(for: topic, wording: .mac).body.lowercased()
        for word in touchWords {
            #expect(!body.contains(word), "\(topic) says \"\(word)\" on the Mac")
        }
    }
}

/// Mutation: change the iPhone wording of any explanation that names the device.
@Test func theIPhoneExplanationsKeepTheirWording() {
    let expected: [ExplainerTopic: String] = [
        .direct: "Your phone hands messages to theirs, through whatever relays are nearby",
        .encrypted: "Every message is encrypted on your phone before it leaves, and only their phone can unlock it.",
        .resilient: "If they can't be reached, your phone keeps trying.",
        .anyConnection: "No phone signal is needed if another path exists.",
        .preparing: "Your phone is doing a small calculation the recipient asks for",
        .waitingForConnection: "Your phone isn't connected to any network path right now.",
        .lookingForThem: "Your phone is asking the network which way leads to them.",
        .connecting: "Your phone is setting up a private, encrypted connection directly to theirs.",
        .tryingAgain: "Your phone tries a few more times, then leaves a copy at your pickup point.",
        .leavingForPickup: "They seem to be offline, so your phone is leaving an encrypted copy at your pickup point",
        .notSent: "Your phone couldn't reach them or a pickup point. Long-press the message and choose Retry to try again.",
        .groupDelivery: "A group message goes separately to each member, straight from your phone.",
    ]
    for (topic, text) in expected {
        let body = ReticulumExplainer.explainer(for: topic, wording: .phone).body
        #expect(body.contains(text), "\(topic): \(body)")
    }
}

/// Mutation: the Mac explanations name the wrong device, or keep the phone's gesture.
@Test func theMacExplanationsNameTheMac() {
    let expected: [ExplainerTopic: String] = [
        .direct: "Your Mac hands messages to theirs, through whatever relays are nearby",
        .encrypted: "Every message is encrypted on your Mac before it leaves, and only their device can unlock it.",
        .resilient: "If they can't be reached, your Mac keeps trying.",
        .anyConnection: "No internet connection is needed if another path exists.",
        .preparing: "Your Mac is doing a small calculation the recipient asks for",
        .waitingForConnection: "Your Mac isn't connected to any network path right now.",
        .lookingForThem: "Your Mac is asking the network which way leads to them.",
        .connecting: "Your Mac is setting up a private, encrypted connection directly to theirs.",
        .tryingAgain: "Your Mac tries a few more times, then leaves a copy at your pickup point.",
        .leavingForPickup: "They seem to be offline, so your Mac is leaving an encrypted copy at your pickup point",
        .notSent: "Your Mac couldn't reach them or a pickup point. Right-click the message and choose Retry to try again.",
        .groupDelivery: "A group message goes separately to each member, straight from your Mac.",
    ]
    for (topic, text) in expected {
        let body = ReticulumExplainer.explainer(for: topic, wording: .mac).body
        #expect(body.contains(text), "\(topic): \(body)")
    }
}

/// Mutation: an explanation with no device word in it differs between the platforms, or the
/// title or link does for any topic.
@Test func onlyTheDeviceWordsDifferBetweenThePlatforms() {
    for topic in ExplainerTopic.allCases {
        let phone = ReticulumExplainer.explainer(for: topic, wording: .phone)
        let mac = ReticulumExplainer.explainer(for: topic, wording: .mac)
        #expect(phone.title == mac.title, "\(topic)")
        #expect(phone.learnMoreURL == mac.learnMoreURL, "\(topic)")
    }
    for topic in [ExplainerTopic.sending, .storedForPickup] {
        #expect(ReticulumExplainer.explainer(for: topic, wording: .phone)
                == ReticulumExplainer.explainer(for: topic, wording: .mac), "\(topic)")
    }
}

/// Mutation: the explanation shown ignores the platform it runs on.
@Test func theExplanationShownIsThisPlatforms() {
    for topic in ExplainerTopic.allCases {
        #expect(ReticulumExplainer.explainer(for: topic)
                == ReticulumExplainer.explainer(for: topic, wording: .current), "\(topic)")
    }
    #if os(macOS)
    #expect(DeviceWording.current == .mac)
    #else
    #expect(DeviceWording.current == .phone)
    #endif
}

/// Mutation: the Mac notification says "Tap to retry.", or the iPhone's stops saying it.
@Test func theFailedSendNotificationSaysHowToOpenIt() {
    #expect(SendFailedNotification.body(.phone) == "Tap to retry.")
    #expect(SendFailedNotification.body(.mac) == "Click to retry.")
    #expect(SendFailedNotification.body == SendFailedNotification.body(.current))
}

/// Mutation: a radio section's text says "tap" on the Mac, or stops saying it on the iPhone.
@Test func theRadioSectionsSayClickOnTheMac() {
    #expect(RNodeCopy.changesApply(.phone) == "Changes take effect when you tap Connect RNode, Apply changes or "
            + "Connect, or when this app reconnects by itself.")
    #expect(RNodeCopy.changesApply(.mac) == "Changes take effect when you click Connect RNode, Apply changes or "
            + "Connect, or when this app reconnects by itself.")
    #expect(RNodeCopy.pairingNotice(.phone).contains("until it shows a PIN, then tap Connect RNode and enter"))
    #expect(RNodeCopy.pairingNotice(.mac).contains("until it shows a PIN, then click Connect RNode and enter"))
    #expect(MeshCoreCopy.changesApply(.phone) == "Turning this on or changing the radio or key takes effect when "
            + "you tap Connect MeshCore radio, Apply changes or Connect, or when this app reconnects by itself.")
    #expect(MeshCoreCopy.changesApply(.mac) == "Turning this on or changing the radio or key takes effect when "
            + "you click Connect MeshCore radio, Apply changes or Connect, or when this app reconnects by itself.")
    // What the sections show is this platform's.
    #expect(RNodeCopy.changesApply == RNodeCopy.changesApply(.current))
    #expect(RNodeCopy.pairingNotice == RNodeCopy.pairingNotice(.current))
    #expect(MeshCoreCopy.changesApply == MeshCoreCopy.changesApply(.current))
    for text in RNodeCopy.all + MeshCoreCopy.all where DeviceWording.current == .mac {
        #expect(!text.contains(" tap "), "\(text)")
    }
}

/// Mutation: the Mac is sent to "Settings", which on a Mac is the app's own.
@Test func theBluetoothPermissionMessageNamesTheSystemsSettings() {
    #expect(BLEAdapterUnavailable.unauthorized.userMessage(.phone)
            == "Bluetooth permission is off for this app. Allow it in Settings.")
    #expect(BLEAdapterUnavailable.unauthorized.userMessage(.mac)
            == "Bluetooth permission is off for this app. Allow it in System Settings.")
    #expect(BLEAdapterUnavailable.unauthorized.userMessage
            == BLEAdapterUnavailable.unauthorized.userMessage(.current))
    // The other causes name no settings app.
    for cause in [BLEAdapterUnavailable.poweredOff, .unsupported, .other(nil), .other("x")] {
        #expect(cause.userMessage(.phone) == cause.userMessage(.mac))
    }
}
