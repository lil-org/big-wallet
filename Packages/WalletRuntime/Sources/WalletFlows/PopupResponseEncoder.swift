import Foundation
import WalletDomain
import WalletAuthority

enum PopupResponseEncoder: Sendable {
    static let maximumResponseBytes = WireProtocol.maximumPopupResponseBytes

    static func encode(_ response: PopupResponse, for request: InternalSafariRequest, messages: AuthorityMessages) throws -> WireProtocol.ValidatedObject {
        let encoder = JSONEncoder()
        let contract = request.replyContract
        func bounded(_ candidate: PopupResponse) -> WireProtocol.ValidatedObject? {
            guard let data = try? encoder.encode(candidate), data.count <= maximumResponseBytes else { return nil }
            return WireProtocol.object(contract, from: data)
        }
        let fallback: PopupResponse
        switch (contract, response) {
        case (.popupQueueReply, .queue), (.popupQueueReply, .queueUnavailable):
            if let object = bounded(response) { return object }
            fallback = .queueUnavailable
        case (.popupCommandResult, .command(let command)):
            if let state = command.approvalState, state.id != request.id { throw NativeMessageDispatcher.Error.invalidMessage }
            if let object = bounded(response) { return object }
            let withoutImages = response.removingDecorativeImages
            if let object = bounded(withoutImages) { return object }
            if let raw = withoutImages.usingRawTransactionData(label: messages[.data]),
               let object = bounded(raw) { return object }
            let state = PopupApprovalState(
                id: request.id,
                content: .error(
                    message: messages[.somethingWentWrong],
                    actions: command.approvalState?.canReject == true ? [.reject] : [.retry]
                )
            )
            fallback = .command(command.replacingApprovalState(state))
        default:
            throw NativeMessageDispatcher.Error.invalidMessage
        }
        guard let object = bounded(fallback) else { throw NativeMessageDispatcher.Error.invalidMessage }
        return object
    }
}
