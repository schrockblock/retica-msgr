import Foundation

/// What the composer's picker handed over: the bytes plus the kind and, for a file, its name.
/// The view reads the picker item (security-scoped for `fileImporter`) and sends this.
public struct PickedItem: Equatable, Sendable {
    public var kind: String       // AttachmentKind.*
    public var name: String       // "" for a photo (the name is generated)
    public var data: Data
    /// The conversation open when the pick started. The picker's reads outlive the chat view, so
    /// a slow read from one conversation must not land in another's composer.
    public var peerHex: String

    public init(kind: String, name: String, data: Data, peerHex: String) {
        self.kind = kind
        self.name = name
        self.data = data
        self.peerHex = peerHex
    }
}

/// The attachment waiting in the composer bar (spec 2026-09-28 §3): already encoded for the wire.
public struct PendingAttachment: Equatable, Sendable {
    public var kind: String
    public var name: String
    public var format: String
    public var data: Data
    public var width: Int?
    public var height: Int?
    /// Images: the picker's bytes, kept so the size menu can re-encode. nil for files.
    public var originalSource: Data?
    /// Images: the size `data` was encoded at (spec 2026-11-22). nil for files.
    public var imageSize: ImageEncoder.Preset?

    public init(kind: String, name: String, format: String, data: Data, width: Int?, height: Int?,
                originalSource: Data?, imageSize: ImageEncoder.Preset?) {
        self.kind = kind
        self.name = name
        self.format = format
        self.data = data
        self.width = width
        self.height = height
        self.originalSource = originalSource
        self.imageSize = imageSize
    }

    public var isImage: Bool { kind == AttachmentKind.image }
    public var size: Int { data.count }
}

/// The delivery limit ReTiCAMsgr sets on its own node (`LXMFNode.State.deliveryTransferLimitKB`).
///
/// Owner-requested divergence from reference's 1 MB delivery limit, so ReTiCAMsgr peers can
/// exchange original-quality images; reference peers (Sideband, MeshChat) still refuse over 1 MB.
/// The library also sends this value as the `/get` pull cap, so a propagation node may serve this
/// client up to 64 MB of waiting messages in one response (split into ~1 MB segments).
///
/// Memory caveat: peak memory for a 64 MB message has NOT been measured on an iPhone (the size
/// scenarios ran on a Mac). Read from the library code (ReTiCA LinkSession.swift at 06f842d), each
/// side holds about 3-4 copies at its peak, roughly 200-260 MB for an honest 64 MB attachment:
/// - the sender: the composer's `data` (and `originalSource` for an image), the packed message,
///   and the segments it is split into (`.sendResource`, LinkSession.swift:1194-1213);
/// - the receiver: every segment held (`incomingSegments`, :1441-1466) and their concatenation,
///   both alive while it is built (:1467-1470), then LXMF's unpacked message and the attachment;
/// - a `/get` response from a node is decoded and re-encoded (:1479-1482), then decoded again by
///   the LXMF layer.
/// The library's advertisement bound (`Resource.maxAdvertisedTransferSize`, Resource.swift:39,
/// checked at ResourceAdvertisement.swift:60) is on each segment's transfer size `t`, not on a
/// split's total; a split's segments are held to the `d` they advertise (`splitIsSound`,
/// LinkSession.swift:81), which a direct delivery's limit bounds (a `/get` response's `d` is
/// unbounded, as reference's client sets no response limit). The notification extension
/// proves pushed packets without decrypting; that it never receives a Resource is not verified.
public enum AppDeliveryLimit {
    public static let kilobytes: UInt64 = 65_536
    public static var bytes: Int { Int(kilobytes) * 1000 }
}

/// The size notes the composer shows (spec: informational, never blocking). They use reference's
/// default limits, which other apps and nodes keep (LXMF 1.3.0 LXMRouter.py:68-73):
/// - a receiving app refuses a direct delivery over 1,000 KB (`DELIVERY_LIMIT`);
/// - a propagation node stores an upload up to its per-sync limit, 10,240 KB (`SYNC_LIMIT`), and
///   refuses a larger one;
/// - a node passes a stored message on to its peer nodes only up to their per-transfer limit,
///   256 KB (`PROPAGATION_LIMIT`; LXMPeer.py:375-378 marks a larger one handled without sending it),
///   so a message over 256 KB stays on the node it was given to, and a recipient who collects from
///   another node never gets it.
/// A node announces its own per-transfer and per-sync limits (LXMRouter.py:392-399, fields 3 and 4),
/// but the composer does not know which node the recipient collects from, nor a recipient's
/// delivery limit, which is not announced, so these defaults are the notes' assumptions.
/// ReTiCAMsgr recipients accept up to `AppDeliveryLimit`. The thresholds are compared against the
/// raw attachment bytes, which slightly under-reports the packed message size (fields, headers and
/// the signature add about 125 B, plus the caption).
public enum AttachmentSizeNote {
    /// Reference `PROPAGATION_LIMIT` × 1000, a node's default per-transfer limit toward its peers.
    public static let peerLimitBytes = 256_000
    public static let deliveryLimitBytes = 1_000_000
    public static let nodeLimitBytes = 10_240_000
    public static let overPeer = "Over 256 KB: a node stores it but does not pass it on to other nodes"
    /// "ReTiCAMsgr accepts up to 64 MB" holds because the app sets
    /// `LXMFNode.State.deliveryTransferLimitKB` to `AppDeliveryLimit.kilobytes` (library default 1000).
    public static let overDelivery = "Over 1 MB: other apps (Sideband, MeshChat) refuse it, and a node stores it but does not pass it on to other nodes; ReTiCAMsgr accepts up to 64 MB"
    public static let overNode = "Too large for the node to hold, and other apps (Sideband, MeshChat) refuse it; ReTiCAMsgr accepts up to 64 MB"
    public static let overApp = "Over 64 MB: too large for the node to hold, and ReTiCAMsgr recipients refuse it too"

    public static func note(for size: Int) -> String? {
        if size > AppDeliveryLimit.bytes { return overApp }
        if size > nodeLimitBytes { return overNode }
        if size > deliveryLimitBytes { return overDelivery }
        if size > peerLimitBytes { return overPeer }
        return nil
    }

    /// `900 B`, `34 KB`, `1.2 MB` (decimal units, like the limits).
    public static func formattedSize(_ bytes: Int) -> String {
        if bytes < 1000 { return "\(bytes) B" }
        if bytes < 1_000_000 { return "\(bytes / 1000) KB" }
        let mb = Double(bytes) / 1_000_000
        return String(format: "%.1f MB", mb)
    }
}

/// Turns a picked item into a pending attachment. Pure and synchronous; `AppFeature` runs it in
/// an effect so a large photo never encodes on the main thread.
public enum AttachmentPreparation {
    public static let undecodableImage = "Couldn't read that image"
    public static let encodingFailed = "Couldn't encode that image"
    public static let storeFailed = "Couldn't save the attachment — nothing was sent"

    public struct PreparationError: Error, Equatable, Sendable {
        public var message: String
        public init(message: String) { self.message = message }
    }

    /// `size` is the image size to encode at; a file ignores it and passes through unchanged.
    public static func prepare(_ item: PickedItem, size: ImageEncoder.Preset, now: Date) -> Result<PendingAttachment, PreparationError> {
        if item.kind == AttachmentKind.image {
            do {
                let encoded = try ImageEncoder.encodeJPEG(item.data, preset: size)
                let name = item.name.isEmpty ? imageName(at: now) : item.name
                return .success(PendingAttachment(
                    kind: AttachmentKind.image, name: name, format: AttachmentWire.sentImageFormat,
                    data: encoded.data, width: encoded.width, height: encoded.height,
                    originalSource: item.data, imageSize: size))
            } catch ImageEncoder.Failure.encodingFailed {
                // ImageIO read the image but could not write the JPEG: not the user's file's fault.
                return .failure(PreparationError(message: encodingFailed))
            } catch {
                return .failure(PreparationError(message: undecodableImage))
            }
        }
        let name = AttachmentWire.sanitizedFileName(item.name)
        return .success(PendingAttachment(
            kind: AttachmentKind.file, name: name, format: AttachmentWire.fileExtension(name),
            data: item.data, width: nil, height: nil, originalSource: nil, imageSize: nil))
    }

    /// `IMG_yyyyMMdd_HHmmss.jpg` in UTC, so the name is the same wherever the phone is.
    public static func imageName(at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "'IMG_'yyyyMMdd'_'HHmmss'.jpg'"
        return formatter.string(from: date)
    }
}
