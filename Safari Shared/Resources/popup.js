
// ∅ 2026 lil org

const QUEUE_REFRESH_RETRIES = 2;
const NATIVE_MESSAGE_TIMEOUT = 5000;
const RESPONSE_DELIVERY_TIMEOUT = NATIVE_MESSAGE_TIMEOUT * 3;
const MANUAL_SWITCH_TIMEOUT = 60 * 1000;
const NATIVE_OPERATION_RELAY_TIMEOUT = 190 * 1000;
const WORKFLOW_VERSION = BigWalletBridgeWire.WORKFLOW_VERSION;
const BUILD_VERSION = BigWalletBridgeWire.BUILD_VERSION;
const UPDATE_RECOVERY_STORAGE_KEY = "workflowUpdateRecoveryNeeded";
const TRANSACTION_EDITOR_FIELDS = {
    nonce: "edit-nonce",
    gasPriceGwei: "edit-gas-price",
    maxPriorityFeePerGasGwei: "edit-max-priority",
    maxFeePerGasGwei: "edit-max-fee",
};
var configurationIdentityForURL = BigWalletBridgeWire.configurationIdentityForURL;
var genId = BigWalletBridgeWire.genId;
var genPrivateToken = BigWalletBridgeWire.genPrivateToken;
var decodeWireMessage = BigWalletBridgeWire.decodeMessage;
var isPendingRequestAvailable = BigWalletBridgeWire.isPendingRequestAvailable;
var isRecord = BigWalletBridgeWire.isRecord;
var withTimeout = BigWalletBridgeWire.withTimeout;
const sendNativeMessage = BigWalletBridgeWire.createTrustedNativeMessageSender({
    sendRawNativeMessage: message => browser.runtime.sendNativeMessage("org.lil.wallet", message),
});

const {
    samePopupValue, sameAccount, transactionEditorValues, hasApprovalAction, shouldPollApprovalState,
} = BigWalletPopupReview;

function admissionRejectionMessage(rejection) {
    return rejection.reason === "busy"
        ? localized("busy", "Big Wallet is busy. Try again shortly.")
        : localized("failedToLoad", "Failed to load");
}

let popupQueue = null;
let popupStrings = {};
let ignoreSliderUntilRelease = false;

class PopupQueueController {
    constructor() {
        this.tab = {
            activeTab: null,
            privateBrowsing: null,
            recoveryTab: null,
            recoveryChecked: false,
        };
        this.revision = 0;
        this.snapshot = {kind: "unknown", revision: -1};
        this.presentation = {kind: "booting"};
        this.refresh = {kind: "idle"};
        this.updateRecoveryRequired = false;
        this.recoveryCheck = null;
        this.closeWhenDrained = false;
    }

    get currentRequest() {
        return this.presentation.kind === "review" || this.presentation.kind === "reconciling"
            ? this.presentation.controller : null;
    }

    isReviewing(controller) {
        return this.presentation.kind === "review" && this.presentation.controller === controller;
    }

    replacePresentation(next) {
        if (next.kind === "review" || next.kind === "closed") { this.closeWhenDrained = false; }
        const previous = this.currentRequest;
        if (previous && (next.kind !== "review" || next.controller !== previous)) {
            previous.release();
        }
        this.presentation = next;
    }

    close() {
        if (this.refresh.kind === "scheduled") { clearTimeout(this.refresh.timer); }
        this.refresh = {kind: "idle"};
        this.replacePresentation({kind: "closed"});
        window.close();
    }

    get privateBrowsing() {
        return BigWalletBridgeWire.popupNativeContext(
            {incognito: this.tab.privateBrowsing}, extensionPrivateBrowsing()
        )?.privateBrowsing ?? null;
    }

    get isFresh() { return this.snapshot.revision === this.revision; }

    get isEmpty() {
        return this.isFresh && this.snapshot.kind === "ready" && this.snapshot.pendingCount === 0;
    }

    get canRefresh() {
        if (this.presentation.kind === "review") {
            return this.currentRequest.interaction.storageUnavailable === true && !this.currentRequest.isSubmitting;
        }
        return !["booting", "closed"].includes(this.presentation.kind);
    }

    get showsUpdateRecovery() { return this.tab.recoveryTab !== null && this.isEmpty; }

    get needsUpdateRecoveryCheck() {
        return this.updateRecoveryRequired && this.tab.activeTab !== null &&
            this.privateBrowsing === false && !this.tab.recoveryChecked;
    }

    get canSwitchAccount() {
        return this.presentation.kind === "idle" && this.presentation.operation === null &&
            this.privateBrowsing === false && this.tab.activeTab !== null &&
            this.tab.recoveryTab === null && !this.needsUpdateRecoveryCheck &&
            this.isEmpty && this.refresh.kind === "idle";
    }

    async boot() {
        try {
            Object.assign(this.tab, await currentActiveTab());
            this.updateRecoveryRequired = await readUpdateRecoveryFlag() === true;
        } finally {
            this.replacePresentation({kind: "loading"});
        }
        await this.refreshQueue();
    }

    invalidate() {
        this.revision += 1;
        document.getElementById("idle-switch-account").disabled = true;
        this.currentRequest?.dispatch({type: "queueChanged"});
        this.scheduleRefresh();
    }

    scheduleRefresh(retries = QUEUE_REFRESH_RETRIES) {
        if (!this.canRefresh || this.refresh.kind !== "idle") { return; }
        const retry = this.isFresh && (this.snapshot.rejection?.reason === "busy" || this.snapshot.completionPending);
        if (this.isFresh && (!retry || retries === 0)) { return; }
        const scheduled = {kind: "scheduled", timer: null};
        scheduled.timer = setTimeout(() => {
            if (this.refresh !== scheduled) { return; }
            this.refresh = {kind: "idle"};
            if (!this.canRefresh) { return; }
            if (!this.isFresh) { void this.refreshQueue(); }
            else if (retry) { void this.refreshQueue(retries - 1); }
        }, retry ? this.snapshot.rejection?.retryAfterMilliseconds ?? 500 : 0);
        this.refresh = scheduled;
    }

    refreshQueue(retries = QUEUE_REFRESH_RETRIES) {
        if (this.refresh.kind === "running") { return this.refresh.promise; }
        if (!this.canRefresh) { return Promise.resolve(null); }
        if (this.refresh.kind === "scheduled") { clearTimeout(this.refresh.timer); }
        if (this.isFresh) { this.revision += 1; }
        document.getElementById("idle-switch-account").disabled = true;
        const flight = {kind: "running", promise: null};
        this.refresh = flight;
        flight.promise = (async () => {
            try {
                while (this.canRefresh) {
                    const revision = this.revision;
                    let currentTab;
                    const tracked = this.presentation.kind === "review" ? this.currentRequest.request : undefined;
                    const response = await fetchPendingResponse(tab => { currentTab = tab; }, tracked);
                    if (revision !== this.revision) { continue; }
                    if (!this.canRefresh) { return null; }
                    if (tracked && (this.presentation.kind !== "review" || this.currentRequest.request !== tracked)) { continue; }
                    if (currentTab && !sameTabSnapshot(this.tab, currentTab)) {
                        if (this.tab.privateBrowsing !== currentTab.privateBrowsing ||
                            !sameTab(this.tab.activeTab, currentTab.activeTab)) {
                            this.closeWhenDrained = false;
                        }
                        Object.assign(this.tab, currentTab, {recoveryTab: null, recoveryChecked: false});
                    }
                    if (!response || response.nativeAdmissionRejected) {
                        this.snapshot = {kind: "failed", revision, rejection: response};
                    } else if (response.pendingCount === 0 && response.completedResponses.length > 0) {
                        this.snapshot = {kind: "failed", revision, completionPending: true};
                    } else {
                        const {currentRequest, pendingCount, currentReviewPending} = response;
                        this.snapshot = {kind: "ready", revision, currentRequest, pendingCount, currentReviewPending};
                    }
                    if (this.snapshot.completionPending && retries > 0 && this.presentation.kind !== "review") {
                        this.showLoading();
                    } else {
                        this.presentSnapshot();
                    }
                    return this.snapshot;
                }
                return null;
            } finally {
                if (this.refresh === flight) { this.refresh = {kind: "idle"}; }
                if (this.presentation.kind === "idle") { this.renderIdleControls(); }
                this.scheduleRefresh(retries);
                this.closeIfDrained();
            }
        })();
        return flight.promise;
    }

    presentSnapshot() {
        hide("screen-loading");
        const ready = this.snapshot.kind === "ready";
        const {currentRequest, pendingCount, currentReviewPending} = this.snapshot;
        if (this.presentation.kind === "review" && this.currentRequest.interaction.storageUnavailable &&
            this.privateBrowsing === false && (!ready || currentReviewPending)) { return; }
        if (ready) { requestBadgeRefresh(); }
        if (!currentRequest) {
            this.replacePresentation({kind: "idle", token: {}, operation: null, configurationFailed: false});
            void this.renderIdle();
            return;
        }
        const controller = new PopupRequestController(this, currentRequest);
        this.replacePresentation({kind: "review", controller});
        renderQueueIndicator(pendingCount);
        hide("screen-idle");
        setText("idle-host", "");
        setText("idle-connection", "");
        void controller.start();
    }

    reconcile(controller) {
        if (this.presentation.kind === "reconciling" && this.currentRequest === controller) {
            return this.presentation.promise;
        }
        if (!this.isReviewing(controller)) { return Promise.resolve(); }
        const transition = {kind: "reconciling", controller, promise: null};
        this.closeWhenDrained = true;
        this.showLoading(transition);
        transition.promise = (async () => {
            await this.refreshQueue();
            await this.checkUpdateRecovery();
            this.closeIfDrained();
        })();
        return transition.promise;
    }

    closeIfDrained() {
        if (this.closeWhenDrained && this.isEmpty &&
            !this.showsUpdateRecovery && !this.needsUpdateRecoveryCheck && this.refresh.kind === "idle" &&
            this.presentation.kind === "idle" && this.presentation.operation === null) {
            this.close();
        }
    }

    checkUpdateRecovery() {
        if (!this.needsUpdateRecoveryCheck || !this.isEmpty ||
            this.presentation.kind !== "idle" || this.presentation.operation !== null) {
            return Promise.resolve();
        }
        const {token} = this.presentation;
        const revision = this.revision;
        if (this.recoveryCheck?.token === token && this.recoveryCheck.revision === revision) {
            return this.recoveryCheck.promise;
        }
        const check = {token, revision, tab: {...this.tab}, promise: null};
        this.recoveryCheck = check;
        const isCurrent = () => this.recoveryCheck === check && revision === this.revision && this.isEmpty &&
            this.privateBrowsing === false && this.ownsIdle(token, check.tab.activeTab, null) &&
            sameTabSnapshot(this.tab, check.tab);
        check.promise = (async () => {
            try {
                const recoveryTab = await updateRecoveryTabFor(check.tab.activeTab, isCurrent);
                if (!isCurrent()) { return; }
                Object.assign(this.tab, {recoveryTab, recoveryChecked: true});
            } finally {
                if (this.recoveryCheck === check) {
                    this.recoveryCheck = null;
                    this.closeIfDrained();
                }
            }
        })();
        return check.promise;
    }

    ownsIdle(token, tab, operation) {
        return this.presentation.kind === "idle" && this.presentation.token === token &&
            sameTab(this.tab.activeTab, tab) &&
            (typeof operation === "undefined" || this.presentation.operation === operation);
    }

    renderIdleControls() {
        const canSwitch = this.canSwitchAccount;
        setHidden("idle-switch-account", !canSwitch);
        document.getElementById("idle-switch-account").disabled = !canSwitch;
        setText("idle-check-status", this.showsUpdateRecovery
            ? localized("reloadWebsite", "Reload website") : localized("refresh", "Refresh"));
        setHidden("idle-check-status", this.snapshot.kind !== "failed" && !this.presentation.configurationFailed &&
            !this.showsUpdateRecovery && this.tab.activeTab !== null && this.privateBrowsing !== null);
        document.getElementById("idle-check-status").disabled = this.presentation.operation !== null;
        setHidden("idle-pending-spinner", !this.isEmpty || !this.needsUpdateRecoveryCheck);
    }

    async renderIdle() {
        const {token} = this.presentation;
        const tab = this.tab.activeTab;
        hide("screen-request");
        hide("working-overlay");
        show("screen-idle");
        this.renderIdleControls();
        setText("idle-connection", "");
        setText("idle-host", tab?.configurationKey || "");
        if (this.isEmpty && this.needsUpdateRecoveryCheck) {
            await this.checkUpdateRecovery();
            if (!this.ownsIdle(token, tab) || this.needsUpdateRecoveryCheck) { return; }
            this.renderIdleControls();
        }
        if (this.showsUpdateRecovery) {
            setText("idle-connection", localized("walletUpdatedReloadWebsite",
                "Big Wallet was updated. Reload this website to continue. Unsaved changes on the website may be lost."));
            return;
        }
        if (this.snapshot.kind === "failed") {
            setText("idle-connection", this.snapshot.rejection
                ? admissionRejectionMessage(this.snapshot.rejection) : localized("failedToLoad", "Failed to load"));
            return;
        }
        if (!tab) {
            setText("idle-connection", localized("noActivePage", "No active page"));
            return;
        }
        if (this.privateBrowsing) {
            setText("idle-connection", localized("privateBrowsingUnsupported", "Big Wallet requests are unavailable in Private Browsing."));
            return;
        }
        const configuration = await readLatestConfiguration(tab);
        if (!this.ownsIdle(token, tab)) { return; }
        this.presentation.configurationFailed = !configuration || configuration.kind === "configurationError";
        this.renderIdleControls();
        let connectionText = localized("failedToLoad", "Failed to load");
        if (configuration?.kind === "configurationError") {
            if (configuration.error.code === -32005 && configuration.error.data?.reason === "busy") {
                connectionText = admissionRejectionMessage(configuration.error.data);
            }
        } else if (configuration) {
            const lines = [];
            if (configuration.ethereumAddress) { lines.push(configuration.ethereumAddress); }
            if (configuration.solanaPublicKey) { lines.push(configuration.solanaPublicKey); }
            connectionText = lines.length > 0 ? lines.join("\n") : localized("notConnected", "Not connected");
        }
        setText("idle-connection", connectionText);
    }

    async switchAccountFromIdle() {
        if (!this.canSwitchAccount) { return; }
        this.closeWhenDrained = false;
        const tab = this.tab.activeTab;
        this.presentation.token = {};
        const {token} = this.presentation;
        const operation = {kind: "switch"};
        this.presentation.operation = operation;
        document.getElementById("idle-switch-account").disabled = true;
        let pending;
        try {
            pending = browser.tabs.sendMessage(tab.id, {
                configurationKey: tab.configurationKey,
                subject: BigWalletBridgeWire.MANUAL_SWITCH_INTENT_SUBJECT,
                workflowVersion: WORKFLOW_VERSION,
            });
        } catch { pending = Promise.reject(); }
        const outcome = await settleExtensionMessage(pending, MANUAL_SWITCH_TIMEOUT);
        if (!this.ownsIdle(token, tab, operation)) {
            this.invalidate();
            return;
        }
        const response = outcome.status === "response" ? outcome.response : null;
        const rejection = BigWalletBridgeWire.decodeNativeAdmissionRejection(response);
        if (rejection) {
            this.presentation.operation = null;
            setText("idle-connection", admissionRejectionMessage(rejection));
            this.renderIdleControls();
            return;
        }
        const reply = decodeWireMessage("PopupSwitchReply", response);
        if (reply?.kind !== "accepted" || reply.configurationKey !== tab.configurationKey) {
            this.presentation.operation = null;
            setText("idle-connection", reply?.message || localized("failedToLoad", "Failed to load"));
            this.renderIdleControls();
            return;
        }
        this.showLoading();
        await this.refreshQueue();
    }

    showLoading(presentation = {kind: "loading"}) {
        this.replacePresentation(presentation);
        hide("working-overlay");
        hide("screen-idle");
        show("screen-loading");
    }

    async refreshIdleStatus() {
        if (this.presentation.kind !== "idle" || this.presentation.operation !== null) { return; }
        this.closeWhenDrained = false;
        const recoveryTab = this.showsUpdateRecovery ? this.tab.recoveryTab : null;
        if (!recoveryTab) {
            this.showLoading();
            await this.refreshQueue();
            return;
        }
        if (!Number.isSafeInteger(recoveryTab.id)) { return; }
        const {token} = this.presentation;
        const tab = this.tab.activeTab;
        const operation = {kind: "recovery"};
        this.presentation.operation = operation;
        document.getElementById("idle-check-status").disabled = true;
        const revision = this.revision;
        const initial = await currentActiveTab();
        if (!this.ownsIdle(token, tab, operation)) { return; }
        const candidate = sameUpdateRecoveryTab(initial.activeTab, recoveryTab)
            ? await updateRecoveryTabFor(initial.activeTab) : null;
        if (!this.ownsIdle(token, tab, operation)) { return; }
        const current = candidate ? await currentActiveTab() : initial;
        if (!this.ownsIdle(token, tab, operation)) { return; }
        if (revision !== this.revision || !this.isEmpty || this.refresh.kind !== "idle") {
            this.showLoading();
            await this.refreshQueue();
            return;
        }
        const sameCurrentTab = sameUpdateRecoveryTab(current.activeTab, recoveryTab);
        if (!sameCurrentTab || !candidate) {
            Object.assign(this.tab, current, {recoveryTab: null, recoveryChecked: sameCurrentTab});
            this.showLoading();
            await this.refreshQueue();
            return;
        }
        let pendingReload;
        let reloadStarted = false;
        try {
            pendingReload = browser.tabs.reload(current.activeTab.id);
            reloadStarted = true;
        } catch {}
        const outcome = reloadStarted ? await settleExtensionMessage(pendingReload) : {status: "failure"};
        if (!this.ownsIdle(token, tab, operation)) { return; }
        if (outcome.status === "response") {
            this.close();
            return;
        }
        this.presentation.operation = null;
        this.renderIdleControls();
        show("idle-check-status");
        setText("idle-connection", localized("failedToLoad", "Failed to load"));
    }
}

class PopupRequestController {
    constructor(owner, request) {
        this.owner = owner;
        this.request = request;
        this.model = BigWalletPopupReview.initial(this.context());
        this.timerId = null;
        this.readPromise = null;
        this.rendered = {};
        this.presentedDecision = null;
        this.awaitingApprovalFeedback = false;
    }

    get isActive() { return this.owner.isReviewing(this); }
    get state() { return this.model.approval; }
    get interaction() { return this.model.interaction; }
    get presentation() { return this.model.presentation; }
    get isSubmitting() { return this.model.operation.kind === "command"; }
    get editorDraft() { return this.interaction.draft ?? null; }

    context() { return {now: performance.now(), revision: this.owner.revision}; }

    dispatch(event) {
        if (!this.isActive && event.type !== "release") { return; }
        const previous = this.model;
        const next = BigWalletPopupReview.transition(previous, event, this.context());
        if (previous === next) { return; }
        this.model = next;
        this.renderTransition(previous, event);
        if (next.operation !== previous.operation && this.model.operation === next.operation) {
            return this.runOperation(next.operation);
        }
    }

    runOperation(operation) {
        if (this.timerId !== null) { clearTimeout(this.timerId); }
        this.timerId = null;
        this.readPromise = null;
        switch (operation.kind) {
        case "scheduled":
            this.timerId = setTimeout(() => {
                this.dispatch({type: "timer", operation});
            }, operation.delay);
            break;
        case "checkingQueue":
            return readPendingQueue(this.request).then(queue => this.dispatch({type: "queueReply", operation, queue}));
        case "reading":
            this.readPromise = this.performCommand(operation);
            return this.readPromise;
        case "command":
            return this.performCommand(operation);
        case "reconciling":
            return this.reconcile();
        }
    }

    async performCommand(operation) {
        const {subject, payload, reviewToken} = operation.message;
        let reply;
        try {
            const response = await settleNativeMessage(Promise.resolve(nativeMessage(
                subject, this.request.id, payload, this.request.requestToken, reviewToken
            )), subject === "approveRequest");
            reply = BigWalletBridgeWire.decodeNativeAdmissionRejection(response, this.request.id)
                || BigWalletPopupWire.decodeCommandResult(subject, response, this.request.id);
        } catch (error) {
            if (subject === "approveRequest" && error?.name === "TimeoutError") {
                return this.dispatch({type: "approvalTimeout", operation});
            }
            reply = null;
        }
        const current = this.model.operation === operation;
        this.dispatch({type: "reply", operation, reply});
        if (operation.name === "speed") {
            return current && subject === "setTransactionSpeed" && reply?.status === "ok" &&
                Boolean(reply.approval) && this.isActive;
        }
    }

    renderTransition(previous, event) {
        if (previous.interaction.kind === "dragging" && this.interaction.kind !== "dragging" && event.type !== "endDrag") {
            ignoreSliderUntilRelease = true;
        }
        if (event.type === "release") {
            this.rendered = {};
            this.presentedDecision = null;
            this.awaitingApprovalFeedback = false;
            clearReview();
            return;
        }
        if (this.model.operation.kind === "reconciling" || event.type === "approvalTimeout") { return; }
        if (event.type === "queueReply") {
            if (previous.pendingCount !== this.model.pendingCount) { renderQueueIndicator(this.model.pendingCount); }
            return;
        }
        if (this.isSubmitting) {
            if (this.model.operation.name === "approveRequest") {
                setText("approval-announcement", "");
                document.getElementById("request-error").setAttribute("aria-hidden", "false");
            }
            if (event.type === "resetNonce" && document.activeElement === document.getElementById("tx-reset-nonce")) {
                document.getElementById("tx-destination").focus();
            }
            hide("working-overlay");
        } else if (event.type === "reply" || event.type === "adopt") {
            this.renderReply(previous, event.reply);
        } else if (event.type === "network") {
            this.renderNetworkSelection(this.state.review);
        } else if (this.presentation !== previous.presentation) {
            this.renderState(this.state);
        } else if (this.interaction.kind !== previous.interaction.kind) {
            if (this.editorDraft) { this.populateEditor(this.state); }
        } else {
            return;
        }
        this.updateInteractionControls();
    }

    renderReply(previous, reply) {
        if (this.interaction.kind === "failed") {
            this.renderTransportFailure();
            if (this.interaction.storageUnavailable) { this.owner.invalidate(); }
        } else if (this.interaction.kind === "admissionRejected") {
            this.renderState({
                id: this.request.id, state: "error", actions: [],
                error: admissionRejectionMessage(this.interaction.rejection),
            });
        } else {
            if (previous.operation.name === "approveRequest") { this.awaitingApprovalFeedback = reply.status === "ok"; }
            if (!previous.operation.refresh || this.state !== previous.approval) { this.renderState(this.state); }
            const review = this.state.review;
            if (review?.kind === "sendTransaction" && review.notice && review.reviewToken !== previous.approval?.review?.reviewToken) {
                document.getElementById("tx-notice").scrollIntoView({block: "nearest"});
            }
        }
    }

    reconcile() { return this.owner.reconcile(this); }

    readState({refresh = false} = {}) {
        return this.readPromise ?? this.dispatch({type: "read", refresh});
    }

    adoptState(approval) { this.dispatch({type: "adopt", approval}); }
    approve() { return this.dispatch({type: "approve"}); }
    reject() { return this.dispatch({type: "reject"}); }
    retry() { return this.dispatch({type: "retry"}); }
    retryTransaction() { return this.dispatch({type: "retryTransaction"}); }
    setSpeed(payload, reviewToken) { return this.dispatch({type: "speed", payload, reviewToken}); }

    updateInteractionControls() {
        if (!this.isActive) { return; }
        const busy = this.isSubmitting;
        document.getElementById("tx-slider").disabled = !BigWalletPopupReview.canSetSpeed(this.model);
        document.getElementById("tx-reset-nonce").disabled = !BigWalletPopupReview.canResetNonce(this.model);
        document.getElementById("editor-apply").disabled = busy || !BigWalletPopupReview.allows(this.model, "editTransaction");
        document.getElementById("editor-suggested").disabled = busy || !BigWalletPopupReview.allows(this.model, "editTransaction");
        for (const field of Object.values(TRANSACTION_EDITOR_FIELDS)) {
            document.getElementById(field).disabled = busy;
        }
        document.getElementById("network-select").disabled = busy;
        const selection = this.state?.review;
        const pagingDisabled = busy || this.interaction.kind !== "viewing" || selection?.kind !== "accountSelection";
        document.getElementById("accounts-previous").disabled = pagingDisabled || selection.accountPage === 0;
        document.getElementById("accounts-next").disabled = pagingDisabled || selection.accountPage + 1 >= selection.accountPageCount;
        document.getElementById("networks-previous").disabled = pagingDisabled || selection.networkPage === 0;
        document.getElementById("networks-next").disabled = pagingDisabled || selection.networkPage + 1 >= selection.networkPageCount;
        const messagePagingDisabled = busy || this.interaction.kind !== "viewing" || selection?.kind !== "signMessage";
        document.getElementById("message-previous").disabled = messagePagingDisabled || selection.messagePage === 0;
        document.getElementById("message-next").disabled = messagePagingDisabled || selection.messagePage + 1 >= selection.messagePageCount;
        for (const id of ["accounts-list", "clusters"]) {
            for (const row of document.getElementById(id).children) { row.disabled = busy; }
        }
        this.syncEditor();
        this.updateDecisionButtons();
    }

    start() {
        if (!this.isActive) { return; }
        show("working-overlay");
        setText("request-title", "");
        setText("request-host", this.request.configurationKey);
        hide("request-error");
        for (const section of ["accounts", "message", "transaction", "chain"]) {
            hide("section-" + section);
        }
        this.syncEditor();
        return this.readState();
    }

    release() { this.dispatch({type: "release"}); }

    renderState(state) {
        if (!this.isActive) { return; }
        show("screen-request");
        hide("screen-idle");
        const isBusy = shouldPollApprovalState(state);
        document.getElementById("screen-request").inert = isBusy;
        setHidden("working-overlay", !isBusy);
        if (!state.review) {
            if (isBusy) { return; }
            hide("tx-editor");
        }

        setText("request-title", state.review?.title || "");
        setText("request-host", this.request.configurationKey);
        const announcesError = Boolean(state.error && (this.awaitingApprovalFeedback ||
            document.getElementById("approval-announcement").textContent === state.error));
        this.awaitingApprovalFeedback = false;
        setText("approval-announcement", announcesError ? state.error : "");
        setOptionalText("request-error", "request-error", state.error);
        document.getElementById("request-error").setAttribute("aria-hidden", String(announcesError));
        const kind = state.review?.kind;
        setHidden("section-accounts", kind !== "accountSelection");
        setHidden("section-message", kind !== "signMessage");
        setHidden("section-transaction", kind !== "sendTransaction");
        setHidden("section-chain", kind !== "addChain");

        switch (kind) {
            case "accountSelection":
                this.renderAccountSelection(state);
                break;
            case "signMessage":
                this.renderSignMessage(state);
                break;
            case "sendTransaction":
                this.renderTransaction(state);
                break;
            case "addChain":
                renderAddChain(state);
                break;
        }
    }

    renderAccountSelection(state) {
        const review = state.review;
        this.renderNetworkSelection(review);

        const hint = this.presentation.accounts === null
            ? localized("reviewChanged", "Review changed. Check the values and apply again.")
            : review.emptyMessage;
        setOptionalText("accounts-empty", "accounts-empty", hint);

        const pageAccounts = review.accounts || [];
        const offPageSelections = (this.presentation.accounts ?? [])
            .filter(selected => !pageAccounts.some(account => sameAccount(selected, account)))
            .map(selected => ({...selected, name: selected.coin === "ethereum" ? "Ethereum" : "Solana"}));
        this.renderCheckedList("accounts-list", [...offPageSelections, ...pageAccounts], "account-row",
                          fillAccountRow,
                          account => this.presentation.accounts?.some(selected => sameAccount(selected, account)) ?? false,
                          account => this.dispatch({type: "account", account}),
                          BigWalletPopupWire.accountIdentityKey);
        setHidden("accounts-pages", review.accountPageCount <= 1);
        setText("accounts-page", formatted(localized("queuePosition", "%1$@ of %2$@"),
            String(review.accountPage + 1), String(review.accountPageCount)));
    }

    renderNetworkSelection(review) {
        if (review.canSelectNetwork && review.networks) {
            show("network-row");
            const select = document.getElementById("network-select");
            const selected = this.presentation.selectedNetwork;
            const networks = selected && !review.networks.some(network => network.chainId === selected.chainId)
                ? [selected, ...review.networks] : review.networks;
            if (!samePopupValue(networks, this.rendered.networks)) {
                this.rendered.networks = networks;
                select.innerHTML = "";
                const placeholder = document.createElement("option");
                placeholder.value = "";
                placeholder.textContent = localized("selectNetwork", "Select Network");
                placeholder.disabled = true;
                placeholder.hidden = true;
                select.appendChild(placeholder);
                for (const network of networks) {
                    const option = document.createElement("option");
                    option.value = network.chainId;
                    // A dapp picks the name of a chain it adds, so the chain id is what tells a
                    // dapp-added network apart from a bundled one wearing the same name.
                    option.textContent = network.isCustom === true
                        ? network.name + " (" + network.chainId + ")"
                        : network.name;
                    select.appendChild(option);
                }
            }
            select.value = this.presentation.chainId ?? "";
            setHidden("networks-pages", review.networkPageCount <= 1);
            setText("networks-page", formatted(localized("queuePosition", "%1$@ of %2$@"),
                String(review.networkPage + 1), String(review.networkPageCount)));
        } else {
            hide("network-row");
        }
    }

    changePage(field, offset) { return this.dispatch({type: "page", field, offset}); }

    renderCheckedList(containerId, items, rowClass, fillRow, isSelected, select, itemKey) {
        const container = document.getElementById(containerId);
        clearChoiceRows(container);
        for (const [index, item] of items.entries()) {
            const row = document.createElement("button");
            const selected = isSelected(item);
            row.type = "button";
            row.id = `${containerId}-${index}`;
            const key = itemKey(item);
            row.dataset.selectionKey = key;
            row.className = rowClass;
            row.setAttribute("aria-pressed", selected ? "true" : "false");
            fillRow(row, item);
            const check = document.createElement("span");
            check.className = "account-check";
            check.textContent = selected ? "✓" : "";
            check.setAttribute("aria-hidden", "true");
            row.appendChild(check);
            const rowClicked = () => {
                if (!row.isConnected || !this.isActive || this.isSubmitting || this.interaction.kind !== "viewing") { return; }
                select(item);
                const rows = [...document.getElementById(containerId).children];
                const replacement = rows.find(row => row.dataset.selectionKey === key)
                    ?? rows[Math.min(index, rows.length - 1)];
                if (replacement && typeof replacement.focus === "function") {
                    replacement.focus();
                }
            };
            row.addEventListener("click", rowClicked);
            rowListeners.set(row, rowClicked);
            container.appendChild(row);
        }
    }

    decisionTitle(kind) {
        switch (kind) {
        case "observe":
        case "retryApproval":
        case "refresh": return localized("refresh", "Refresh");
        case "retryTransaction": return localized("tryAgain", "Try again");
        case "edit": return localized("editFees", "Edit fees");
        default: {
            const review = this.state?.review;
            const disconnect = review?.kind === "accountSelection" && review.allowsEmptySelection &&
                !this.presentation.accounts?.length;
            return disconnect ? localized("disconnect", "Disconnect") : review?.primaryTitle || localized("ok", "OK");
        }
        }
    }

    updateDecisionButtons() {
        const identity = BigWalletPopupReview.decision(this.model);
        if (!samePopupValue(identity, this.presentedDecision?.identity)) {
            this.presentedDecision = {identity, press: Symbol()};
        }
        const {kind, primaryEnabled, rejectEnabled} = identity;
        const title = this.decisionTitle(kind);
        const approve = document.getElementById("button-approve");
        if (approve.textContent !== title) { approve.textContent = title; }
        approve.disabled = !primaryEnabled;
        document.getElementById("button-reject").disabled = !rejectEnabled;
    }

    renderSignMessage(state) {
        const review = state.review;
        renderAccountRow("signing-account", review.account);
        setText("message-meta", review.meta || "");
        if (this.rendered.messageReviewToken !== review.reviewToken || this.rendered.messagePage !== review.messagePage) {
            document.getElementById("message-meta").scrollTop = 0;
        }
        this.rendered.messageReviewToken = review.reviewToken;
        this.rendered.messagePage = review.messagePage;
        setHidden("message-pages", review.messagePageCount <= 1);
        setText("message-page", formatted(localized("queuePosition", "%1$@ of %2$@"),
            String(review.messagePage + 1), String(review.messagePageCount)));
        const clusters = review.clusters || [];
        setHidden("clusters", !(clusters.length > 0));
        if (clusters.length > 0) {
            this.renderCheckedList("clusters", clusters, "cluster-row",
                              (row, cluster) => {
                                  const label = document.createElement("span");
                                  label.textContent = cluster.label;
                                  row.appendChild(label);
                              },
                              cluster => cluster.value === this.presentation.cluster,
                              cluster => this.dispatch({type: "cluster", value: cluster.value}),
                              cluster => cluster.value);
        }
    }

    renderTransaction(state) {
        const review = state.review;
        renderAccountRow("tx-account", review.account);
        setText("tx-network", review.networkName || "");
        document.getElementById("tx-destination").dir = review.destination ? "ltr" : "auto";
        setText("tx-destination", review.destination || localized("contractCreation", "Contract creation"));
        setOptionalText("tx-manual-nonce", "tx-manual-nonce-row", review.manualNonce);
        setHidden("tx-reset-nonce", review.editor.canResetNonce !== true);
        setOptionalText("tx-balance", "tx-balance-row", review.balance);
        setOptionalText("tx-value", "tx-value-row", review.valueLine);
        const feeLines = document.getElementById("tx-fee-lines");
        feeLines.innerHTML = "";
        for (const line of review.feeLines || []) {
            const div = document.createElement("div");
            div.className = "fee-line";
            div.textContent = line;
            feeLines.appendChild(div);
        }
        this.renderTransactionNotice(review.notice);
        const sliderState = review.slider && review.slider.visible ? review.slider : null;
        setHidden("tx-slider-row", !sliderState);
        if (sliderState) {
            const slider = document.getElementById("tx-slider");
            const firstFeeLine = feeLines.children[0]?.textContent ||
                localized("calculating", "Calculating...");
            slider.max = sliderState.maximum || 200;
            if (this.interaction.kind === "dragging") {
                slider.value = this.interaction.gesture.value;
            } else {
                slider.value = sliderState.position ?? 100;
                this.rendered.displayedSliderValue = Number(slider.value);
            }
            slider.setAttribute("aria-valuetext", firstFeeLine);
        }

        setOptionalText("tx-data", "tx-data-row", review.dataInterpretation);

        const canApplyEdits = hasApprovalAction(state, "editTransaction");
        if (canApplyEdits || this.editorDraft) {
            show("tx-editor");
            this.populateEditor(state);
        } else {
            hide("tx-editor");
        }
    }

    renderTransactionNotice(notice) {
        setHidden("tx-notice", !notice);
        if (!notice) { return; }
        setText("tx-notice-title", notice.title);
        setOptionalText("tx-notice-message", "tx-notice-message", notice.message);
    }

    populateEditor(state) {
        const editor = state.review.editor;
        setHidden("editor-eip1559", !editor.usesEIP1559);
        setHidden("editor-legacy", editor.usesEIP1559);
        const values = this.editorDraft?.values || transactionEditorValues(editor);
        for (const [name, value] of Object.entries(values)) {
            const field = document.getElementById(TRANSACTION_EDITOR_FIELDS[name]);
            if (field.value !== value) { field.value = value; }
        }
        const hasSuggested = editor.suggestedGasPriceGwei != null || editor.suggestedMaxFeePerGasGwei != null;
        setHidden("editor-suggested", !hasSuggested);
    }

    syncEditor() {
        const draft = this.editorDraft;
        document.getElementById("tx-editor").open = draft !== null;
        const error = draft?.error;
        if (error === "invalidValues") {
            setText("edits-error", localized("invalidValues", "Invalid values"));
        } else if (error === "reviewChanged") {
            setText("edits-error", localized("reviewChanged", "Review changed. Check the values and apply again."));
        }
        setHidden("edits-error", !error);
    }

    async approveCurrent() {
        const action = this.presentedDecision?.identity;
        if (!this.isActive || !action?.primaryEnabled || action.reviewToken !== this.state?.review?.reviewToken) { return; }
        if (action.kind === "observe") {
            await this.dispatch({type: "observe"});
            return;
        }
        if (action.kind === "retryApproval") {
            await this.retry();
            return;
        }
        if (!this.state) { return; }
        if (action.kind === "retryTransaction") {
            await this.retryTransaction();
            return;
        }
        if (action.kind === "edit") {
            this.openEditor();
            if (this.editorDraft) {
                document.getElementById(this.editorDraft.usesEIP1559 ? "edit-max-priority" : "edit-gas-price").focus();
            }
            return;
        }
        if (action.kind === "refresh") {
            document.getElementById("button-approve").disabled = true;
            await this.readState();
            return;
        }
        if (action.kind === "approve") { await this.approve(); }
    }

    async rejectCurrent() {
        await this.reject();
    }

    openEditor() {
        this.dispatch({type: "openEditor"});
        if (!this.editorDraft) { this.syncEditor(); }
    }

    editorToggled() {
        if (!this.isActive) { return; }
        const wantsOpen = document.getElementById("tx-editor").open;
        if (this.isSubmitting || wantsOpen === Boolean(this.editorDraft)) {
            this.syncEditor();
        } else if (wantsOpen) {
            this.openEditor();
        } else {
            this.dispatch({type: "closeEditor"});
        }
    }

    editField(name, value) { this.dispatch({type: "editField", name, value}); }
    applyEdits() { return this.dispatch({type: "applyEdits"}); }
    applySuggested() { return this.dispatch({type: "applySuggested"}); }

    beginSliderInteraction() {
        const before = this.interaction;
        this.dispatch({type: "beginDrag", value: Number(document.getElementById("tx-slider").value)});
        if (before === this.interaction) { return false; }
        ignoreSliderUntilRelease = false;
        return true;
    }

    updateSliderValue() {
        this.dispatch({type: "drag", value: Number(document.getElementById("tx-slider").value)});
    }

    finishSliderInteraction(interaction) {
        return this.dispatch({type: "endDrag", interaction,
            value: Number(document.getElementById("tx-slider").value),
            displayedValue: this.rendered.displayedSliderValue});
    }

    renderTransportFailure() {
        this.renderState({
            id: this.request.id,
            state: "error",
            actions: ["retry"],
            error: localized("failedToLoad", "Failed to load"),
        });
    }
}

function extensionPrivateBrowsing() {
    return browser.extension?.inIncognitoContext;
}

function currentPrivateBrowsing() {
    return popupQueue?.privateBrowsing ?? (extensionPrivateBrowsing() === true ? true : null);
}

async function captureNativeContext(captureTab) {
    const tab = await readActiveTab();
    const privateContext = extensionPrivateBrowsing();
    captureTab?.(tabSnapshot(tab, privateContext));
    return BigWalletBridgeWire.popupNativeContext(tab, privateContext);
}

async function nativeMessage(
    subject,
    id,
    payload,
    requestToken,
    reviewToken,
    captureTab
) {
    if (typeof payload !== "undefined" && !isRecord(payload)) {
        return Promise.reject(new TypeError("Invalid popup payload"));
    }
    if (isRecord(payload) && Object.prototype.hasOwnProperty.call(
        payload,
        "password"
    )) {
        return Promise.reject(new TypeError("Password payloads are not supported"));
    }
    const message = {
        subject: subject,
        id: id,
        workflowVersion: WORKFLOW_VERSION,
    };
    if (typeof requestToken !== "undefined") {
        message.requestToken = requestToken;
    }
    if (typeof reviewToken !== "undefined") {
        message.reviewToken = reviewToken;
    }
    if (typeof payload !== "undefined") {
        message.payload = payload;
    }
    const command = decodeWireMessage("NativeCommand", message);
    if (!command) { return Promise.reject(new TypeError("Invalid native request")); }
    const context = await captureNativeContext(captureTab);
    return sendNativeMessage(command, context);
}

async function settleNativeMessage(pendingResponse, nativeOperation = false) {
    return withTimeout(
        pendingResponse,
        nativeOperation
            ? NATIVE_OPERATION_RELAY_TIMEOUT
            : NATIVE_MESSAGE_TIMEOUT
    );
}

async function settleExtensionMessage(
    pendingResponse,
    milliseconds = NATIVE_MESSAGE_TIMEOUT
) {
    try {
        return {
            response: await withTimeout(pendingResponse, milliseconds),
            status: "response",
        };
    } catch (error) {
        return {status: error?.name === "TimeoutError" ? "timeout" : "failure"};
    }
}

function show(id) {
    document.getElementById(id).classList.remove("hidden");
}

function hide(id) {
    document.getElementById(id).classList.add("hidden");
}

function setHidden(id, hidden) {
    if (hidden) {
        hide(id);
    } else {
        show(id);
    }
}

function setText(id, text) {
    const element = document.getElementById(id);
    if (element.textContent !== text) { element.textContent = text; }
}

function setOptionalText(textId, rowId, value) {
    setText(textId, value || "");
    setHidden(rowId, !value);
}

function localized(key, fallback) {
    return popupStrings[key] || fallback;
}

function formatted(template, ...values) {
    return values.reduce(
        (text, value, index) => text.split("%" + (index + 1) + "$@").join(value),
        template
    );
}

// The popup is HTML, so the wallet ships its localized chrome with the first native response.
// The English in popup.html stays as the fallback for when that response never arrives.
function applyStrings(dictionary) {
    if (!dictionary) { return; }
    popupStrings = dictionary;
    for (const element of document.querySelectorAll("[data-string]")) {
        if (element.id === "button-approve" && popupQueue?.currentRequest?.presentedDecision) { continue; }
        const text = popupStrings[element.dataset.string];
        if (text) {
            element.textContent = text;
        }
    }
}

// The popup is HTML in an extension bundle, so nothing mirrors it the way UIKit and AppKit
// mirror the rest of the wallet. The direction rides along with the localized chrome.
function applyLayoutDirection(direction) {
    if (direction && document.documentElement) {
        document.documentElement.dir = direction;
    }
}

function tabIdentity(tab, privateContext) {
    if (!tab || tab.id == null || typeof tab.url !== "string") { return null; }
    const identity = configurationIdentityForURL(tab.url);
    const privacy = BigWalletBridgeWire.privacyForTab(tab, privateContext);
    const incognito = privacy === "unknown" ? null : privacy === "private";
    if (!identity) { return null; }
    const snapshot = {id: tab.id, incognito, configurationKey: identity.configurationKey};
    if (popupQueue?.updateRecoveryRequired && incognito === false) { snapshot.url = tab.url; }
    return snapshot;
}

async function readActiveTab() {
    let tabs;
    let pendingTabs;
    try {
        pendingTabs = browser.tabs.query({ active: true, currentWindow: true });
    } catch {}
    if (pendingTabs) {
        const outcome = await settleExtensionMessage(pendingTabs);
        tabs = outcome.status === "response" ? outcome.response : null;
    }
    return Array.isArray(tabs) ? tabs[0] : null;
}

async function currentActiveTab() {
    const tab = await readActiveTab();
    return tabSnapshot(tab, extensionPrivateBrowsing());
}

function tabSnapshot(tab, privateContext) {
    return {
        activeTab: tabIdentity(tab, privateContext),
        privateBrowsing: typeof tab?.incognito === "boolean" ? tab.incognito : null,
    };
}

async function readUpdateRecoveryFlag() {
    let pendingFlag;
    try {
        pendingFlag = browser.storage.local.get(UPDATE_RECOVERY_STORAGE_KEY);
    } catch {
        return null;
    }
    const flag = await settleExtensionMessage(pendingFlag);
    return flag.status === "response" &&
        flag.response?.[UPDATE_RECOVERY_STORAGE_KEY] === true;
}

async function updateRecoveryTabFor(tab, isCurrent = () => true) {
    if (!tab || !Number.isSafeInteger(tab.id) || tab.incognito === true || !isCurrent()) {
        return null;
    }
    if (typeof browser.permissions?.contains === "function") {
        let origin;
        try {
            const url = new URL(tab.url || tab.configurationKey);
            origin = url.protocol === "file:" ? "file:///*" : `${url.origin}/*`;
        } catch {
            return null;
        }
        let pendingPermission;
        try {
            pendingPermission = browser.permissions.contains({origins: [origin]});
        } catch {
            return null;
        }
        const permission = await settleExtensionMessage(pendingPermission);
        if (permission.status !== "response" || permission.response !== true) {
            return null;
        }
    }
    if (!isCurrent()) { return null; }
    let pendingProbe;
    const nonce = genPrivateToken();
    try {
        pendingProbe = browser.tabs.sendMessage(tab.id, {
            nonce,
            subject: "workflowProbe",
            workflowVersion: WORKFLOW_VERSION,
        });
    } catch {
        return null;
    }
    const probe = await settleExtensionMessage(pendingProbe);
    if (probe.status === "timeout") { return tab; }
    if (probe.status !== "response") { return null; }
    const reply = decodeWireMessage("WorkflowProbeReply", probe.response);
    if (reply?.nonce === nonce) {
        return reply.buildVersion === BUILD_VERSION ? null : tab;
    }
    return typeof probe.response === "undefined" ? tab : null;
}

function sameTab(left, right) {
    return !!left && !!right &&
        left.id === right.id &&
        left.incognito === right.incognito &&
        left.configurationKey === right.configurationKey;
}

function sameUpdateRecoveryTab(left, right) {
    return sameTab(left, right) && typeof left.url === "string" && left.url === right.url;
}

function sameTabSnapshot(left, right) {
    return left.privateBrowsing === right.privateBrowsing &&
        (left.activeTab === null && right.activeTab === null ||
            sameTab(left.activeTab, right.activeTab) && left.activeTab.url === right.activeTab.url);
}

async function readLatestConfiguration(tab) {
    const target = decodeWireMessage("PopupTabTarget", {tabId: tab.id, configurationKey: tab.configurationKey});
    if (!target) { return null; }
    const nativeContext = await captureNativeContext();
    if (!nativeContext) { return null; }
    let pending;
    try {
        pending = browser.runtime.sendMessage({
            subject: "getLatestConfiguration",
            target,
            [BigWalletBridgeWire.NATIVE_CONTEXT_KEY]: nativeContext,
            workflowVersion: WORKFLOW_VERSION,
        });
    } catch {
        return null;
    }
    const outcome = await settleExtensionMessage(pending);
    return outcome.status === "response" ? decodeWireMessage("PopupConfigurationReply", outcome.response) : null;
}

function requestBadgeRefresh() {
    if (currentPrivateBrowsing()) { return; }
    try {
        Promise.resolve(browser.runtime.sendMessage({
            subject: "updatePendingRequestBadge",
            workflowVersion: WORKFLOW_VERSION,
        })).catch(() => {});
    } catch {}
}

async function readPendingQueue(tracked, captureTab) {
    const id = genId();
    const payload = tracked && {id: tracked.id, requestToken: tracked.requestToken};
    const outcome = await settleExtensionMessage(Promise.resolve().then(() =>
        nativeMessage("getPendingRequests", id, payload, undefined, undefined, captureTab)));
    if (outcome.status !== "response") { return null; }
    return BigWalletBridgeWire.decodeNativeAdmissionRejection(outcome.response, id) ||
        BigWalletPopupWire.decodeQueue(outcome.response, id);
}

async function fetchPendingResponse(captureTab, tracked) {
    const attempts = new Map();
    while (true) {
        const response = await readPendingQueue(tracked, captureTab);
        if (response?.nativeAdmissionRejected) { return response; }
        if (!response || (response.currentReviewPending && !tracked)) { return null; }
        applyStrings(response.strings);
        applyLayoutDirection(response.layoutDirection);
        if (!response.completedResponses.length) { return response; }
        const batch = [];
        let busy;
        for (const completed of response.completedResponses) {
            if (!attempts.has(completed.requestToken)) {
                batch.push(completed);
            } else {
                if (response.pendingCount) { return response; }
                busy ??= attempts.get(completed.requestToken);
            }
        }
        if (!batch.length) { return busy ?? response; }
        const reply = await applyCompletedResponses(batch);
        if (!reply) { return null; }
        if (reply.nativeAdmissionRejected) {
            if (reply.reason !== "busy") { return reply; }
        } else if (reply.results.some(result => result.status !== "applied" && result.status !== "missing")) {
            return null;
        }
        for (const {requestToken} of batch) {
            attempts.set(requestToken, reply.nativeAdmissionRejected ? reply : null);
        }
    }
}

const rowListeners = new WeakMap();

function clearChoiceRows(container) {
    for (const row of container.children) {
        const listener = rowListeners.get(row);
        if (listener) {
            row.removeEventListener("click", listener);
            rowListeners.delete(row);
        }
    }
    container.innerHTML = "";
}

function clearReview() {
    hide("screen-request");
    for (const id of ["accounts-list", "clusters"]) { clearChoiceRows(document.getElementById(id)); }
    for (const id of ["network-select", "signing-account", "tx-account", "tx-fee-lines"]) {
        document.getElementById(id).innerHTML = "";
    }
    for (const id of [
        "approval-announcement", "request-title", "request-host", "request-error", "queue-indicator",
        "accounts-empty", "accounts-page", "networks-page", "message-page", "message-meta",
        "tx-network", "tx-destination", "tx-manual-nonce", "tx-balance", "tx-value", "tx-data",
        "tx-notice-title", "tx-notice-message", "chain-name", "chain-id", "chain-symbol",
        "chain-decimals", "chain-rpc",
    ]) { setText(id, ""); }
    for (const id of Object.values(TRANSACTION_EDITOR_FIELDS)) { document.getElementById(id).value = ""; }
    document.getElementById("network-select").value = "";
    document.getElementById("tx-slider").setAttribute("aria-valuetext", "");
    document.getElementById("tx-editor").open = false;
    document.getElementById("button-approve").disabled = true;
    document.getElementById("button-reject").disabled = true;
}

function renderQueueIndicator(pendingCount) {
    setOptionalText("queue-indicator", "queue-indicator", pendingCount > 1
        ? formatted(localized("queuePosition", "%1$@ of %2$@"), "1", String(pendingCount)) : "");
}

function renderAccountRow(elementId, account) {
    fillAccountRow(document.getElementById(elementId), account);
}

function fillAccountRow(container, account) {
    container.innerHTML = "";
    if (!account) { return; }
    if (account.icon) {
        const icon = document.createElement("img");
        icon.className = "account-icon";
        icon.src = account.icon;
        icon.alt = "";
        icon.setAttribute("aria-hidden", "true");
        container.appendChild(icon);
    }
    const text = document.createElement("span");
    text.className = "account-text";
    const nameIsAddress = account.name === account.address;
    if (account.accountIndex !== undefined) {
        container.setAttribute("aria-label", nameIsAddress ? account.address : `${account.name} ${account.address}`);
    }
    const name = document.createElement("span");
    name.className = nameIsAddress ? "account-address" : "account-name";
    name.textContent = account.name;
    text.appendChild(name);
    if (!nameIsAddress) {
        const address = document.createElement("span");
        address.className = "account-address";
        address.textContent = account.address;
        text.appendChild(address);
    }
    container.appendChild(text);
}

function renderAddChain(state) {
    setText("chain-name", state.review?.chainName || "");
    setText("chain-id", state.review.chainId);
    setText("chain-symbol", state.review.currencySymbol);
    setText("chain-decimals", String(state.review.currencyDecimals));
    setText("chain-rpc", state.review?.rpcURL || "");
}

async function applyCompletedResponses(requests) {
    const items = decodeWireMessage("CompletionBatchItems", requests);
    if (!items || !BigWalletBridgeWire.isValidCompletionBatch(items)) { return null; }
    const id = genId();
    const nativeContext = await captureNativeContext();
    if (!nativeContext) { return null; }
    let pending;
    try {
        pending = browser.runtime.sendMessage({
            subject: "applyCompletedResponses",
            id,
            items,
            [BigWalletBridgeWire.NATIVE_CONTEXT_KEY]: nativeContext,
            workflowVersion: WORKFLOW_VERSION,
        });
    } catch {
        return null;
    }
    const outcome = await settleExtensionMessage(pending, RESPONSE_DELIVERY_TIMEOUT);
    if (outcome.status !== "response") { return null; }
    return BigWalletBridgeWire.decodeNativeAdmissionRejection(outcome.response, id) ||
        BigWalletBridgeWire.decodeCompletionBatchReply(outcome.response, id, items);
}

function bindDecisionButton(id, decide) {
    const button = document.getElementById(id);
    const pointerPresses = new Map;
    let spaceDecision = null;
    const currentDecision = () => {
        const controller = popupQueue.currentRequest;
        return controller?.isActive && !button.disabled ? controller.presentedDecision?.press : null;
    };
    const hitsButton = event => button.contains(event.target) &&
        button.contains(document.elementFromPoint(event.clientX, event.clientY));
    button.addEventListener("pointerdown", event => {
        if (event.isPrimary === false || (event.button ?? 0) !== 0) { return; }
        for (const [id, press] of pointerPresses) {
            if (event.pointerType !== undefined && press.type === event.pointerType) { pointerPresses.delete(id); }
        }
        pointerPresses.set(event.pointerId, {type: event.pointerType, decision: currentDecision(), released: false});
    });
    document.addEventListener("pointercancel", event => pointerPresses.delete(event.pointerId), true);
    document.addEventListener("pointerup", event => {
        const press = pointerPresses.get(event.pointerId);
        if (!press) { return; }
        if (!button.disabled && hitsButton(event)) { press.released = true; }
        else { pointerPresses.delete(event.pointerId); }
    }, true);
    const takePointerDecision = event => {
        const {pointerId = -1, pointerType} = event;
        if (pointerId !== -1) {
            const press = pointerPresses.get(pointerId);
            if (!press?.released) { return null; }
            pointerPresses.delete(pointerId);
            return press.decision;
        }
        if (!hitsButton(event)) { return null; }
        const candidates = [];
        for (const [id, press] of pointerPresses) {
            if (!press.released || (pointerType && press.type !== pointerType)) { continue; }
            pointerPresses.delete(id);
            candidates.push(press.decision);
        }
        return candidates.length === 1 ? candidates[0] : null;
    };
    button.addEventListener("keydown", event => {
        if (event.key !== " " && event.key !== "Enter") { return; }
        if (event.repeat) { event.preventDefault(); return; }
        if (event.key === " ") { spaceDecision = currentDecision(); }
    });
    button.addEventListener("blur", () => { spaceDecision = null; });
    button.addEventListener("keyup", event => {
        if (event.key !== " ") { return; }
        const started = spaceDecision;
        spaceDecision = null;
        if (!started || started !== currentDecision()) { event.preventDefault(); }
    });
    button.addEventListener("click", event => {
        const decision = currentDecision();
        if ((event.pointerType || event.detail > 0) && takePointerDecision(event) !== decision) { return; }
        if (decision) { return decide(popupQueue.currentRequest); }
    });
}

document.addEventListener("DOMContentLoaded", () => {
    popupQueue = new PopupQueueController();
    browser.runtime.onMessage.addListener((request, sender) => {
        const senderContext = BigWalletBridgeWire.authorizeRuntimeMessage(
            "popup", request, sender, browser.runtime
        );
        if (!senderContext) { return false; }
        if (isPendingRequestAvailable(request)) { popupQueue.invalidate(); }
        return false;
    });
    bindDecisionButton("button-approve", controller => controller.approveCurrent());
    bindDecisionButton("button-reject", controller => controller.rejectCurrent());
    document.getElementById("accounts-previous").addEventListener("click", () => popupQueue.currentRequest?.changePage("accountPage", -1));
    document.getElementById("accounts-next").addEventListener("click", () => popupQueue.currentRequest?.changePage("accountPage", 1));
    document.getElementById("networks-previous").addEventListener("click", () => popupQueue.currentRequest?.changePage("networkPage", -1));
    document.getElementById("networks-next").addEventListener("click", () => popupQueue.currentRequest?.changePage("networkPage", 1));
    document.getElementById("message-previous").addEventListener("click", () => popupQueue.currentRequest?.changePage("messagePage", -1));
    document.getElementById("message-next").addEventListener("click", () => popupQueue.currentRequest?.changePage("messagePage", 1));
    document.getElementById("idle-switch-account").addEventListener("click", () => popupQueue.switchAccountFromIdle());
    document.getElementById("idle-check-status").addEventListener("click", () => popupQueue.refreshIdleStatus());
    document.getElementById("tx-reset-nonce").addEventListener("click", () => popupQueue.currentRequest?.dispatch({type: "resetNonce"}));
    document.getElementById("editor-apply").addEventListener("click", () => popupQueue.currentRequest?.applyEdits());
    document.getElementById("editor-suggested").addEventListener("click", () => popupQueue.currentRequest?.applySuggested());
    document.getElementById("network-select").addEventListener("change", () => {
        const chainId = document.getElementById("network-select").value;
        popupQueue.currentRequest?.dispatch({type: "network", chainId});
    });
    document.getElementById("tx-editor-summary").addEventListener("click", event => {
        event.preventDefault();
        const controller = popupQueue.currentRequest;
        if (!controller?.isActive) { return; }
        const editor = document.getElementById("tx-editor");
        editor.open = !editor.open;
        controller.editorToggled();
    });
    document.getElementById("tx-editor").addEventListener("toggle", () => popupQueue.currentRequest?.editorToggled());

    for (const [name, id] of Object.entries(TRANSACTION_EDITOR_FIELDS)) {
        document.getElementById(id).addEventListener("input", event => {
            popupQueue.currentRequest?.editField(name, event.target.value);
        });
    }

    const slider = document.getElementById("tx-slider");
    slider.addEventListener("pointerdown", () => {
        popupQueue.currentRequest?.beginSliderInteraction();
    });
    slider.addEventListener("input", () => {
        if (ignoreSliderUntilRelease) { return; }
        if (popupQueue.currentRequest?.interaction.kind !== "dragging") {
            popupQueue.currentRequest?.beginSliderInteraction();
        }
        popupQueue.currentRequest?.updateSliderValue();
    });
    const endDrag = interaction => {
        if (ignoreSliderUntilRelease) {
            ignoreSliderUntilRelease = false;
            return;
        }
        popupQueue.currentRequest?.finishSliderInteraction(interaction);
    };
    slider.addEventListener("pointerup", () => { endDrag("ended"); });
    slider.addEventListener("pointercancel", () => {
        endDrag("cancelled");
    });
    slider.addEventListener("change", () => { endDrag("ended"); });

    void popupQueue.boot();
});
