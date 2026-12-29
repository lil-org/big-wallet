// ∅ 2026 lil org

(function (root, factory) {
    if (typeof module === "object" && module.exports) {
        module.exports = factory(require("./bridge_wire.js"));
    } else {
        root.BigWalletPopupWire = factory(root.BigWalletBridgeWire);
    }
})(typeof globalThis !== "undefined" ? globalThis : this, function (wire) {
    "use strict";

    function hasUniqueValues(items, valueFor) {
        return new Set(items.map(valueFor)).size === items.length;
    }

    function accountIdentityKey(account) {
        return String(account.accountIndex);
    }

    function decodeQueue(value, expectedRequestID) {
        const queue = wire.decodeNativeReply("getPendingRequests", value, expectedRequestID);
        if (!queue || queue.status === "unavailable" || queue.pendingCount > wire.WORKFLOW_POLICY.maximumRequests) { return null; }
        if (queue.currentReviewPending) {
            return queue.pendingCount > 0 && !queue.currentRequest ? queue : null;
        }
        return (queue.pendingCount > 0) === Boolean(queue.currentRequest) ? queue : null;
    }

    function validSelection(review) {
        return review.accountPage < review.accountPageCount &&
            review.networkPage < review.networkPageCount &&
            hasUniqueValues(review.selectedAccounts, account => account.coin) &&
            hasUniqueValues(review.selectedAccounts, accountIdentityKey) &&
            hasUniqueValues(review.accounts, accountIdentityKey) &&
            review.accounts.every(account => {
                const selected = review.selectedAccounts.find(item => item.accountIndex === account.accountIndex);
                return !selected || account.coin === selected.coin && account.address === selected.address;
            }) &&
            (review.canSelectNetwork || !review.accounts.some(account => account.coin === "ethereum")) &&
            (!review.canSelectNetwork || review.networks !== undefined) &&
            (!review.networks || hasUniqueValues(review.networks, network => network.chainId) &&
                review.networks.filter(network => network.isSelected).length <= 1);
    }

    function validMessage(review) {
        if (review.messagePage >= review.messagePageCount) { return false; }
        if (review.clusters === undefined) { return review.requiresClusterSelection === undefined; }
        return typeof review.requiresClusterSelection === "boolean" && review.clusters.length > 0 &&
            hasUniqueValues(review.clusters, cluster => cluster.value) &&
            review.clusters.filter(cluster => cluster.isSelected).length === (review.requiresClusterSelection ? 0 : 1);
    }

    function validReview(review, actions) {
        if (actions.includes("retry") || review.kind !== "sendTransaction" &&
            actions.some(action => action !== "approve" && action !== "reject")) { return false; }
        switch (review.kind) {
        case "accountSelection": return validSelection(review);
        case "signMessage": return validMessage(review);
        case "sendTransaction": return true;
        case "addChain": return true;
        default: return false;
        }
    }

    function decodeApprovalState(value, expectedRequestID) {
        const decoded = wire.decodeMessage("PopupApprovalState", value);
        return decoded && validDecodedApprovalState(decoded, expectedRequestID) ? decoded : null;
    }

    function validDecodedApprovalState(decoded, expectedRequestID) {
        if (decoded.id !== expectedRequestID ||
            !hasUniqueValues(decoded.actions, action => action)) { return false; }
        if (decoded.state === "review") {
            return validReview(decoded.review, decoded.actions);
        }
        return (decoded.state === "error"
            ? decoded.actions.length > 0 && decoded.actions.every(action => action === "retry" || action === "reject")
            : decoded.actions.length === 0);
    }

    function decodeCommandResult(subject, value, expectedRequestID) {
        const decoded = wire.decodeNativeReply(subject, value, expectedRequestID);
        if (decoded?.approval === undefined) { return null; }
        if (decoded.approval === null) { return decoded; }
        return validDecodedApprovalState(decoded.approval, expectedRequestID) ? decoded : null;
    }

    return Object.freeze({
        accountIdentityKey,
        decodeApprovalState,
        decodeCommandResult,
        decodeQueue,
    });
});
