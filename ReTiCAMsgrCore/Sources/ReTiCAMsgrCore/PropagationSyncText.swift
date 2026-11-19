import Foundation
import ReTiCANode

/// What Settings says about the last propagation sync. Failures have text; every in-progress state
/// says nothing. Otherwise it reads the app's latched times (`AppFeature.State.lastSyncCompletedAt`,
/// `lastMailSync`), which outlive the library's state: ReTiCA reports `idle` again once a later link
/// to the node closes, and with a sync every few minutes most report "0 new messages", so the
/// line says when the last sync was and when mail last came.
public enum PropagationSyncText {
    public static func describe(_ state: LXMFRouter.PropagationTransferState, lastResult: Int?,
                                lastSyncAt: Date? = nil, lastMail: AppFeature.State.MailSync? = nil,
                                time: (Date) -> String = { $0.formatted(date: .omitted, time: .shortened) })
        -> String?
    {
        switch state {
        case .noAccess:
            return "This propagation node only serves approved users. Ask its operator to add your address."
        case .noIdentityReceived:
            return "The propagation node did not receive your identity. Try syncing again."
        case .noPath:
            return "Couldn't find a route to the propagation node."
        case .linkFailed:
            return "Couldn't connect to the propagation node."
        case .transferFailed:
            return "The download from the propagation node was interrupted."
        case .complete, .idle:
            if let at = lastSyncAt {
                let last = "Last sync at \(time(at))"
                guard let mail = lastMail else { return last + ": no new messages." }
                if mail.at == at { return last + ": \(messages(mail.count, new: true))." }
                return last + ". Last new mail at \(time(mail.at)): \(messages(mail.count, new: false))."
            }
            guard state == .complete else { return nil }
            return "Last sync: \(messages(lastResult ?? 0, new: true))."
        case .pathRequested, .linkEstablishing, .linkEstablished, .requestSent,
             .receiving, .responseReceived, .failed:
            return nil
        }
    }

    private static func messages(_ n: Int, new: Bool) -> String {
        let noun = n == 1 ? "message" : "messages"
        return new ? "\(n) new \(noun)" : "\(n) \(noun)"
    }
}
