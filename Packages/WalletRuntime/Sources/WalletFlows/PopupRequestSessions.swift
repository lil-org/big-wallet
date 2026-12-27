import Foundation
import WalletDomain
import WalletAuthority

@MainActor
public final class PopupRequestSessions {
    private let authority: PopupApprovalAuthority
    private let presenter: PopupApprovalStatePresenter
    private let messages: AuthorityMessages

    public init(authority: PopupApprovalAuthority, presentation: PopupApprovalStatePresenter.Environment, messages: AuthorityMessages) {
        self.authority = authority
        presenter = PopupApprovalStatePresenter(environment: presentation, messages: messages)
        self.messages = messages
    }

    public func privateBrowsingResponse(for request: InternalSafariRequest) -> PopupResponse {
        guard case .popup(.getPendingRequests) = request.command else {
            return .command(.init(status: .ignored, approvalState: nil))
        }
        return .queue(presenter.pendingResponse())
    }

    public func dispatch(request: InternalSafariRequest, profileIdentifier: UUID?) async -> PopupResponse {
        await dispatch(request: request, profileIdentifier: profileIdentifier, observe: { _ in })
    }

    func dispatch(request: InternalSafariRequest, profileIdentifier: UUID?, observe: @MainActor (PopupAuthorityResponse) -> Void) async -> PopupResponse {
        let response = await authority.dispatch(request: request, profileIdentifier: profileIdentifier)
        observe(response)
        let accountPage: Int
        let networkPage: Int
        let messagePage: Int
        let messageReviewToken: UUID?
        if case .popup(.getApprovalState(let identity, let accounts, let networks, let message)) = request.command {
            accountPage = accounts
            networkPage = networks
            messagePage = message
            messageReviewToken = identity.reviewToken
        } else {
            accountPage = 0
            networkPage = 0
            messagePage = 0
            messageReviewToken = nil
        }
        return render(response, accountPage: accountPage, networkPage: networkPage,
            messagePage: messagePage, messageReviewToken: messageReviewToken)
    }

    private func render(_ response: PopupAuthorityResponse, accountPage: Int, networkPage: Int,
                        messagePage: Int, messageReviewToken: UUID?) -> PopupResponse {
        switch response {
        case .queue(let current, let count, let currentReviewPending, let completed):
            return .queue(presenter.pendingResponse(currentRequest: current.map(presenter.queueItem),
                pendingCount: count, currentReviewPending: currentReviewPending,
                completedResponses: completed.map(presenter.queueItem)))
        case .queueUnavailable: return .queueUnavailable
        case .command(let status, let state):
            let presentation = state.map {
                presenter.state(id: $0.id, presentation: $0.content,
                    transactionMutationAllowed: $0.transactionMutationAllowed, accountPage: accountPage,
                    networkPage: networkPage, messagePage: messagePage, messageReviewToken: messageReviewToken)
            }
            return .command(.init(status: status, approvalState: presentation))
        }
    }
}
