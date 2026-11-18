import Foundation
import ReTiCAKeychain

/// Where and how the app keeps a destination's own ratchet ring in the Keychain, and the READ-ONLY
/// half of it. It lives here, not beside `OwnRatchetStore` in ReTiCAMsgrCore, so the Notification
/// Service Extension can read the ring (to attribute packets encrypted to our ratchets, see
/// `BlockedSenderFilter`) without linking TCA. Only the app writes the ring (`OwnRatchetStore`);
/// nothing here writes.
///
/// **Format: the keys concatenated, 32 bytes each, newest first.** Every entry has the same fixed
/// length, so no framing is needed (the format of `MeshCoreKeyStore`'s retired-key item). A
/// trailing partial key is ignored, and ReTiCA drops any entry that is not a usable key, so a
/// damaged item cannot trap the read. At ReTiCA's cap of 512 keys the item is 16 KiB.
public enum OwnRatchetRing {
    public static let keyLength = 32
    /// How many keys the app's ring holds: ReTiCA's `Transport.ratchetCount`. A copy, because this
    /// target links no TCA and `ReTiCATransport` does; a test in ReTiCAMsgrCoreTests holds the two
    /// equal (`extensionRingCapacityIsTheLibrarys`).
    public static let ringCapacity = 512

    /// One item per destination, in `accessGroup` (the app passes the identity's group, which both
    /// the app's and the extension's entitlements list). The service names the destination, so it
    /// can't collide with the identity's item or the MeshCore keys.
    public static func location(destinationHash: Data, accessGroup: String?) -> IdentityKeychain.Location {
        let hex = destinationHash.map { String(format: "%02x", $0) }.joined()
        return IdentityKeychain.Location(service: "co.lithobyte.reticamsgr.ratchets.\(hex)",
                                         accessGroup: accessGroup)
    }

    /// The saved ring: `[]` when there is no item, nil when the read fails or matches an item it
    /// refuses to pick. Nil is never "no ring".
    public static func read(_ location: IdentityKeychain.Location, ops: KeychainOps) -> [Data]? {
        switch ops.read(location) {
        case let .found(data, _):
            let bytes = [UInt8](data)
            return stride(from: 0, to: bytes.count - bytes.count % keyLength, by: keyLength).map {
                Data(bytes[$0 ..< $0 + keyLength])
            }
        case .notFound:
            return []
        case .failed, .rejected:
            return nil
        }
    }

    /// The extension's reader: the keys the app will still hold when it drains the push inbox, for
    /// a delivery hash, or nil when there is no ring or it can't be read (both mean "attribute with
    /// the identity key only").
    ///
    /// Whatever the extension opens it proves to the sender, who then shows "delivered". A full
    /// ring loses its oldest key at the app's next rotation, and a cold launch rotates (the last
    /// rotation time is not saved, so one is due at once) with the first announce, BEFORE it drains
    /// the inbox. A message only that key opens would be proved, then undecryptable, then dropped.
    /// So at the cap the oldest key is withheld; below it no key is about to go, and the ring is
    /// handed over whole. A longer item than the cap (never written by the app) is cut the same way
    /// the app cuts it on load, then the key its rotation drops is withheld too.
    ///
    /// One key, because one rotation can come between this read and the drain on the paths that
    /// drain: a suspended app runs nothing; a cold launch rotates once (announce) then drains; a
    /// resume or a push wake drains at once, beside a re-dial whose announce may rotate once.
    /// Rotations are at least 30 minutes apart (`Transport.ratchetInterval`), so a burst of
    /// interface-ups adds none.
    public static func reader(accessGroup: String?, ops: KeychainOps = .live)
        -> @Sendable (_ deliveryHash: Data) -> [Data]? {
        { hash in
            guard let ring = read(location(destinationHash: hash, accessGroup: accessGroup), ops: ops),
                  !ring.isEmpty
            else { return nil }
            // Withholds ONE key: enough for a cold launch, a resume or a push wake. NOT enough for
            // an app kept alive in the background by a radio with its hub sockets closed: it can
            // rotate more than once (re-announces, radio-down announces, path responses, each at
            // least 30 minutes apart) before it next drains the inbox, and each rotation drops
            // another old key. No fixed number withheld here bounds that.
            return ring.count < ringCapacity ? ring : Array(ring.prefix(ringCapacity - 1))
        }
    }
}
