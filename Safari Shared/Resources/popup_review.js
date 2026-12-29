(function (root, factory) {
    if (typeof module === "object" && module.exports) {
        module.exports = factory(require("./bridge_wire.js"), require("./popup_wire.js"));
    } else {
        root.BigWalletPopupReview = factory(root.BigWalletBridgeWire, root.BigWalletPopupWire);
    }
})(globalThis, function (wire, popupWire) {
    "use strict";

    const TRANSACTION_REFRESH_INTERVAL = 600;
    const TRANSACTION_REFRESH_MAX_INTERVAL = 10000;
    const APPROVAL_POLL_INTERVAL = 400;
    const REVIEW_QUEUE_INTERVAL = 15000;

    function initial({now, revision}) {
        return {
            approval: null,
            interaction: {kind: "viewing"},
            operation: {kind: "idle"},
            presentation: {
                accounts: null, accountReviewToken: null, cluster: null,
                chainId: null, selectedNetwork: null, selectedNetworkPage: null,
                hasDisplayedNetwork: false, networkCatalogRevision: null,
            },
            checkedQueueRevision: revision,
            nextQueueCheck: now + REVIEW_QUEUE_INTERVAL,
            refreshDelay: TRANSACTION_REFRESH_INTERVAL,
        };
    }

    function samePopupValue(left, right) {
        if (left === right) { return true; }
        if (!left || !right || typeof left !== "object" || typeof right !== "object" ||
            Array.isArray(left) !== Array.isArray(right)) { return false; }
        const keys = Object.keys(left);
        return keys.length === Object.keys(right).length && keys.every(key =>
            Object.hasOwn(right, key) && samePopupValue(left[key], right[key]));
    }

    function hasApprovalAction(approval, action) {
        return approval?.actions?.includes(action) === true;
    }

    function shouldPollApprovalState(approval) {
        return approval?.state === "authenticating" || approval?.state === "working";
    }

    function canRejectApprovalState(approval) {
        return hasApprovalAction(approval, "reject");
    }

    function canSubmitDecision(subject, approval) {
        return subject === "rejectRequest" ? canRejectApprovalState(approval)
            : hasApprovalAction(approval, "approve") && wire.isRequestToken(approval.review?.reviewToken);
    }

    function schedule(model, {now, revision}, refreshDeadline) {
        const {approval, interaction} = model;
        const polling = shouldPollApprovalState(approval);
        if (interaction.kind !== "viewing" || !polling && approval?.state !== "review") {
            return {...model, operation: {kind: "idle"}};
        }
        const transaction = approval.review?.kind === "sendTransaction";
        if (transaction) { refreshDeadline ??= now + model.refreshDelay; }
        const queueDue = model.checkedQueueRevision !== revision || now >= model.nextQueueCheck;
        const queueCheck = !polling && (!transaction || queueDue);
        let delay;
        if (polling) { delay = APPROVAL_POLL_INTERVAL; }
        else if (queueCheck) { delay = queueDue ? 0 : REVIEW_QUEUE_INTERVAL; }
        else { delay = Math.max(0, refreshDeadline - now); }
        return {...model, operation: {kind: "scheduled", delay, polling, queueCheck, refreshDeadline}};
    }

    function readMessage(review) {
        if (review?.kind === "signMessage" && review.messagePageCount > 1) {
            return {subject: "getApprovalState", payload: {accountPage: 0, messagePage: review.messagePage},
                reviewToken: review.reviewToken};
        }
        if (review?.accountPage > 0 || review?.networkPage > 0) {
            return {subject: "getApprovalState", payload: {accountPage: review.accountPage, networkPage: review.networkPage}};
        }
        return {subject: "getApprovalState"};
    }

    function read(model, refresh) {
        return {...model, operation: {kind: "reading", refresh, message: readMessage(model.approval?.review)}};
    }

    function transactionEditorValues(editor) {
        return {
            nonce: editor.nonce ?? "",
            ...(editor.usesEIP1559 ? {
                maxPriorityFeePerGasGwei: editor.maxPriorityFeePerGasGwei ?? "",
                maxFeePerGasGwei: editor.maxFeePerGasGwei ?? "",
            } : {gasPriceGwei: editor.gasPriceGwei ?? ""}),
        };
    }

    function editing(review, draftNonce) {
        const values = transactionEditorValues(review.editor);
        if (draftNonce !== undefined) { values.nonce = draftNonce; }
        return {kind: "editing", draft: {
            reviewToken: review.reviewToken, usesEIP1559: review.editor.usesEIP1559, values,
            editedFields: new Set(draftNonce === undefined ? [] : ["nonce"]), error: null,
        }};
    }

    function afterEdits(draft, suggested, reply) {
        const {approval, status, editsError} = reply;
        const {review} = approval;
        if (review?.kind === "sendTransaction" && hasApprovalAction(approval, "editTransaction") &&
            review.editor.usesEIP1559 === draft.usesEIP1559 && (status === "ignored" || editsError)) {
            const values = transactionEditorValues(review.editor);
            for (const name of draft.editedFields) { values[name] = draft.values[name]; }
            return {kind: "editing", draft: {
                ...draft, values, reviewToken: review.reviewToken,
                error: status === "ignored" ? "reviewChanged" : "invalidValues",
            }};
        }
        if (suggested && draft.editedFields.has("nonce") && status === "ok" && !editsError) {
            return {kind: "viewing", draftNonce: draft.values.nonce};
        }
        return {kind: "viewing"};
    }

    function accountIdentity({accountIndex, coin, address}) {
        return {accountIndex, coin, address};
    }

    function sameAccount(left, right) {
        return popupWire.accountIdentityKey(left) === popupWire.accountIdentityKey(right);
    }

    function selectNetwork(presentation, network, page) {
        return {...presentation, chainId: network.chainId, selectedNetwork: network, selectedNetworkPage: page};
    }

    function reconcileSelection(previous, review) {
        if (review?.kind === "signMessage") {
            const clusters = review.clusters ?? [];
            const selected = clusters.find(item => item.value === previous.cluster) ?? clusters.find(item => item.isSelected);
            return {...previous, cluster: selected?.value ?? null};
        }
        if (review?.kind !== "accountSelection") { return previous; }
        const reviewChanged = previous.accountReviewToken !== review.reviewToken;
        const networksChanged = previous.networkCatalogRevision !== review.networkCatalogRevision;
        const networks = review.canSelectNetwork ? review.networks ?? [] : [];
        const selected = previous.hasDisplayedNetwork
            ? networks.find(network => network.chainId === previous.chainId)
            : networks.find(network => network.isSelected);
        const next = {...previous, accountReviewToken: review.reviewToken,
            networkCatalogRevision: review.networkCatalogRevision,
            hasDisplayedNetwork: previous.hasDisplayedNetwork || networks.length > 0};
        if (reviewChanged) {
            next.accounts = previous.accountReviewToken === null ? review.selectedAccounts.map(accountIdentity) : null;
        }
        if (selected) { return selectNetwork(next, selected, review.networkPage); }
        if (reviewChanged || networksChanged || !review.canSelectNetwork ||
            review.networkPage === previous.selectedNetworkPage || review.networkPageCount <= previous.selectedNetworkPage) {
            next.chainId = null;
            next.selectedNetwork = null;
            next.selectedNetworkPage = null;
        }
        return next;
    }

    function adopt(model, approval, context, interaction, refresh = false) {
        const {review} = approval;
        if (interaction.kind === "editing" && !hasApprovalAction(approval, "editTransaction") ||
            interaction.kind === "dragging" && !review) {
            interaction = {kind: "viewing"};
        }
        if (interaction.kind === "viewing" && interaction.draftNonce !== undefined) {
            if (review?.kind !== "sendTransaction") {
                interaction = {kind: "viewing"};
            } else if (hasApprovalAction(approval, "editTransaction")) {
                interaction = editing(review, interaction.draftNonce);
            }
        }
        const unchanged = refresh && samePopupValue(approval, model.approval);
        const refreshDelay = unchanged && review?.canBackOffRefresh === true
            ? Math.min(model.refreshDelay * 2, TRANSACTION_REFRESH_MAX_INTERVAL)
            : TRANSACTION_REFRESH_INTERVAL;
        return schedule({
            ...model, interaction, refreshDelay,
            approval: unchanged ? model.approval : approval,
            presentation: unchanged ? model.presentation : reconcileSelection(model.presentation, review),
        }, context);
    }

    function receiveReply(model, reply, context) {
        if (reply?.nativeAdmissionRejected) {
            return {...model, operation: {kind: "idle"}, interaction: {kind: "admissionRejected", rejection: reply}};
        }
        if (!reply?.approval) {
            return {...model, operation: {kind: "idle"},
                interaction: {kind: "failed", storageUnavailable: reply?.status === "unavailable"}};
        }
        if (reply.approval.state === "missing") { return {...model, operation: {kind: "reconciling"}}; }
        const {operation} = model;
        let interaction = operation.kind === "reading" ? model.interaction : {kind: "viewing"};
        if (operation.name === "edits") {
            interaction = afterEdits(model.interaction.draft, operation.message.payload.mode === "suggested", reply);
        }
        return adopt(model, reply.approval, context, interaction, operation.refresh);
    }

    function allows(model, action) {
        return model.interaction.kind !== "failed" && hasApprovalAction(model.approval, action);
    }

    function canResetNonce(model) {
        return model.operation.kind !== "command" && model.interaction.kind === "viewing" &&
            allows(model, "editTransaction") && model.approval.review.editor?.canResetNonce === true;
    }

    function canSetSpeed(model) {
        return model.operation.kind !== "command" && allows(model, "setTransactionSpeed") &&
            ["viewing", "dragging"].includes(model.interaction.kind) && model.interaction.draftNonce === undefined;
    }

    function approvalPayload(review, presentation) {
        if (review?.kind === "accountSelection") {
            const accounts = presentation.accounts ?? [];
            if (!accounts.length && !review.allowsEmptySelection) { return null; }
            const selectedAccounts = accounts.map(account => account.accountIndex);
            if (!accounts.some(account => account.coin === "ethereum")) { return {selectedAccounts}; }
            const {chainId} = presentation;
            return wire.isCanonicalEthereumChainId(chainId) ? {selectedAccounts, chainId} : null;
        }
        if (review?.kind === "signMessage") {
            if (presentation.cluster) { return {cluster: presentation.cluster}; }
            if (review.requiresClusterSelection) { return null; }
        }
        return {};
    }

    function primaryAction({interaction, approval}) {
        if (interaction.kind === "admissionRejected") { return "observe"; }
        if (interaction.kind === "failed" || hasApprovalAction(approval, "retry")) { return "retryApproval"; }
        const review = approval?.review;
        if (review?.kind === "accountSelection" && review.accounts.length === 0 && !review.allowsEmptySelection) {
            return "refresh";
        }
        if (hasApprovalAction(approval, "approve")) { return "approve"; }
        if (hasApprovalAction(approval, "retryTransaction")) { return "retryTransaction"; }
        if (review?.kind === "sendTransaction" && hasApprovalAction(approval, "editTransaction")) { return "edit"; }
        return "approve";
    }

    function decision(model) {
        const kind = primaryAction(model);
        const {approval, operation, interaction, presentation} = model;
        const review = approval?.review;
        const payload = kind === "approve" ? approvalPayload(review, presentation) : null;
        const primaryEnabled = operation.kind !== "command" &&
            ["viewing", "failed", "admissionRejected"].includes(interaction.kind) &&
            (kind !== "approve" || canSubmitDecision("approveRequest", approval) && payload !== null);
        const rejectEnabled = allows(model, "reject") && operation.name !== "approveRequest";
        const {accounts, chainId, cluster} = presentation;
        return {kind, reviewToken: review?.reviewToken, primaryEnabled, rejectEnabled, accounts, chainId, cluster, payload};
    }

    function command(model, name, message) {
        return {...model, operation: {kind: "command", name, message}};
    }

    function changePage(model, field, offset) {
        const review = model.approval?.review;
        const message = field === "messagePage";
        if (review?.kind !== (message ? "signMessage" : "accountSelection") ||
            field === "networkPage" && !review.canSelectNetwork) { return model; }
        const page = review[field] + offset;
        if (page < 0 || page >= review[field + "Count"]) { return model; }
        if (message) {
            return command(model, field, {subject: "getApprovalState",
                payload: {accountPage: 0, messagePage: page}, reviewToken: review.reviewToken});
        }
        return command(model, field, {subject: "getApprovalState",
            payload: {accountPage: review.accountPage, networkPage: review.networkPage, [field]: page}});
    }

    function setSpeed(model, payload, reviewToken) {
        if (!canSetSpeed(model) || !wire.isRequestToken(reviewToken)) { return model; }
        const review = model.approval.review;
        return command(model, "speed", review.reviewToken === reviewToken
            ? {subject: "setTransactionSpeed", payload, reviewToken} : readMessage(review));
    }

    function transition(model, event, context) {
        const {operation, interaction, approval} = model;
        if (interaction.kind === "retired") { return model; }
        if (event.type === "release") {
            return {approval: null, interaction: {kind: "retired"}, operation: {kind: "idle"}, presentation: {}};
        }
        if (operation.kind === "reconciling") { return model; }
        const review = approval?.review;
        switch (event.type) {
        case "approvalTimeout":
            if (event.operation !== operation || operation.message?.subject !== "approveRequest") { return model; }
            return command(model, "approveRequest", readMessage(review));
        case "reply":
            if (event.operation !== operation || !["reading", "command"].includes(operation.kind)) { return model; }
            return receiveReply(model, event.reply, context);
        case "queueReply":
            if (event.operation !== operation || operation.kind !== "checkingQueue") { return model; }
            if (event.queue?.currentReviewPending === false) { return {...model, operation: {kind: "reconciling"}}; }
            return schedule({...model, checkedQueueRevision: operation.revision,
                pendingCount: event.queue?.currentReviewPending && operation.revision === context.revision
                    ? event.queue.pendingCount : model.pendingCount,
                nextQueueCheck: context.now + REVIEW_QUEUE_INTERVAL}, context, operation.refreshDeadline);
        case "queueChanged":
            if (operation.kind !== "scheduled" || operation.polling || operation.delay === 0) { return model; }
            return schedule(model, context, operation.refreshDeadline);
        case "timer":
            if (event.operation !== operation || operation.kind !== "scheduled") { return model; }
            if (operation.queueCheck && (operation.refreshDeadline === undefined || context.now < operation.refreshDeadline)) {
                return {...model, operation: {kind: "checkingQueue", revision: context.revision,
                    refreshDeadline: operation.refreshDeadline}};
            }
            return read(model, !operation.polling);
        case "reject":
            if (!canSubmitDecision("rejectRequest", approval) ||
                ["approveRequest", "rejectRequest"].includes(operation.name)) { return model; }
            return command({...model, interaction: {kind: "viewing"}}, "rejectRequest", {subject: "rejectRequest"});
        }
        if (operation.kind === "command") { return model; }
        if (event.type === "adopt") { return adopt(model, event.approval, context, interaction); }
        switch (interaction.kind) {
        case "editing": return transitionEditor(model, event, context);
        case "dragging": return transitionSlider(model, event, context);
        case "viewing": return transitionReview(model, event);
        case "admissionRejected":
            return event.type === "observe" ? command(model, "observe", readMessage(review)) : model;
        case "failed":
            return event.type === "retry" ? command(model, "retry", {subject: "retryApproval"}) : model;
        default: return model;
        }
    }

    function transitionEditor(model, event, context) {
        const {draft} = model.interaction;
        switch (event.type) {
        case "editField": {
            if (!Object.hasOwn(draft.values, event.name)) { return model; }
            const values = {...draft.values, [event.name]: event.value};
            const editedFields = new Set(draft.editedFields).add(event.name);
            return {...model, interaction: {kind: "editing", draft: {...draft, values, editedFields}}};
        }
        case "closeEditor":
            return schedule({...model, interaction: {kind: "viewing"}}, context);
        case "applyEdits":
        case "applySuggested": {
            if (!allows(model, "editTransaction")) { return model; }
            const payload = event.type === "applySuggested" ? {mode: "suggested"} : {mode: "custom", ...draft.values};
            if (!draft.editedFields.has("nonce")) { delete payload.nonce; }
            return command(model, "edits", {subject: "applyTransactionEdits", payload, reviewToken: draft.reviewToken});
        }
        default: return model;
        }
    }

    function transitionSlider(model, event, context) {
        const {gesture} = model.interaction;
        if (event.type === "drag") {
            return {...model, interaction: {kind: "dragging", gesture: {...gesture, value: event.value}}};
        }
        if (event.type !== "endDrag") { return model; }
        const next = {...model, interaction: {kind: "viewing"}};
        if (event.interaction === "ended" && gesture.reviewToken === model.approval.review.reviewToken &&
            event.value === event.displayedValue) {
            return schedule(next, context);
        }
        return setSpeed(next, {interaction: event.interaction, value: event.value}, gesture.reviewToken);
    }

    function transitionReview(model, event) {
        const {approval, operation, presentation} = model;
        const review = approval?.review;
        const reviewToken = review?.reviewToken;
        switch (event.type) {
        case "retry":
            return allows(model, "retry") ? command(model, "retry", {subject: "retryApproval"}) : model;
        case "read":
            return operation.kind === "reading" ? model : read(model, event.refresh);
        case "approve": {
            const action = decision(model);
            if (action.kind !== "approve" || !action.primaryEnabled) { return model; }
            return command(model, "approveRequest", {
                subject: "approveRequest", payload: action.payload, reviewToken: action.reviewToken,
            });
        }
        case "retryTransaction":
            return allows(model, "retryTransaction") && wire.isRequestToken(reviewToken)
                ? command(model, "retryTransaction", {subject: "retryTransaction", reviewToken}) : model;
        case "resetNonce":
            return canResetNonce(model)
                ? command(model, "resetNonce", {subject: "applyTransactionEdits", payload: {mode: "resetNonce"}, reviewToken}) : model;
        case "openEditor":
            if (!allows(model, "editTransaction")) { return model; }
            return {...model, interaction: editing(review), operation: {kind: "idle"}};
        case "beginDrag":
            if (!canSetSpeed(model) || !wire.isRequestToken(reviewToken)) { return model; }
            return {...model, interaction: {kind: "dragging", gesture: {reviewToken, value: event.value}},
                operation: {kind: "idle"}};
        case "speed":
            return setSpeed(model, event.payload, event.reviewToken);
        case "page":
            return changePage(model, event.field, event.offset);
        case "account": {
            if (review?.kind !== "accountSelection") { return model; }
            const selected = presentation.accounts ?? [];
            const account = event.account;
            const accounts = selected.some(item => sameAccount(item, account))
                ? selected.filter(item => !sameAccount(item, account))
                : [...selected.filter(item => item.coin !== account.coin), accountIdentity(account)];
            return {...model, presentation: {...presentation, accounts}};
        }
        case "network": {
            const network = review?.networks?.find(item => item.chainId === event.chainId);
            return network ? {...model, presentation: selectNetwork(presentation, network, review.networkPage)} : model;
        }
        case "cluster":
            return review?.clusters?.some(item => item.value === event.value)
                ? {...model, presentation: {...presentation, cluster: event.value}} : model;
        default: return model;
        }
    }

    return Object.freeze({
        initial, transition, decision, allows, canResetNonce, canSetSpeed,
        samePopupValue, sameAccount, transactionEditorValues, hasApprovalAction, shouldPollApprovalState,
        canRejectApprovalState, canSubmitDecision,
    });
});
