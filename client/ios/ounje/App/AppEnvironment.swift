import Foundation
import Security
import StoreKit

private struct PendingCartSyncIntent: Codable, Hashable {
    var planID: UUID
    var cartSignature: String
    var deliveryAnchor: String
    var trigger: String
    var createdAt: String
}

private enum CachedAuthenticatedEntryRoute: String, Codable {
    case onboarding
    case planner
}

private enum RemoteMealPrepCycleLoadState: Equatable {
    case notRequested
    case loaded(Int)
    case empty
    case unavailable

    var confirmsNoUsablePrep: Bool {
        self == .empty
    }
}

struct ProviderConnectionListResponse: Decodable {
    let providers: [ProviderConnectionRecord]
}

struct ProviderConnectionRecord: Codable, Hashable {
    let id: String
    let name: String
    let connected: Bool
}

private struct PrepBatchMutationResponse: Decodable {
    let plan: MealPlan
    let activeBatchID: UUID?

    enum CodingKeys: String, CodingKey {
        case plan
        case activeBatchID = "active_batch_id"
    }
}

private struct PrepBatchCreateRequestPayload: Encodable {
    let userID: String
    let name: String?
    let clientBatchID: UUID?
    let accessToken: String?
    let plan: MealPlan

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case name
        case clientBatchID = "client_batch_id"
        case accessToken = "access_token"
        case plan
    }
}

private final class PrepBatchAPIService {
    static let shared = PrepBatchAPIService()

    private init() {}

    func createBatch(name: String?, clientBatchID: UUID?, plan: MealPlan, userID: String, accessToken: String?) async throws -> PrepBatchMutationResponse {
        var lastError: Error?
        for baseURL in OunjeDevelopmentServer.workerCandidateBaseURLs {
            do {
                return try await createBatch(baseURL: baseURL, name: name, clientBatchID: clientBatchID, plan: plan, userID: userID, accessToken: accessToken)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? URLError(.badServerResponse)
    }

    private func createBatch(baseURL: String, name: String?, clientBatchID: UUID?, plan: MealPlan, userID: String, accessToken: String?) async throws -> PrepBatchMutationResponse {
        guard let url = URL(string: "\(baseURL)/v1/prep/batches") else {
            throw URLError(.badURL)
        }

        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedAccessToken = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let payload = PrepBatchCreateRequestPayload(
            userID: userID,
            name: trimmedName.isEmpty ? nil : trimmedName,
            clientBatchID: clientBatchID,
            accessToken: trimmedAccessToken.isEmpty ? nil : trimmedAccessToken,
            plan: plan
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userID, forHTTPHeaderField: "x-user-id")
        if !trimmedAccessToken.isEmpty {
            request.setValue("Bearer \(trimmedAccessToken)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            let message = (try? JSONDecoder().decode(SupabaseRestErrorResponse.self, from: data))?.message
                ?? (try? JSONDecoder().decode(SupabaseRestErrorResponse.self, from: data))?.error
                ?? "Prep batch creation failed (\(httpResponse.statusCode))."
            throw RecipeImportServiceError.requestFailed(message)
        }

        return try JSONDecoder().decode(PrepBatchMutationResponse.self, from: data)
    }
}

final class ProviderConnectionAPIService {
    static let shared = ProviderConnectionAPIService()

    private init() {}

    func fetchProviders(userID: String?, accessToken: String?) async throws -> [ProviderConnectionRecord] {
        guard let url = URL(string: "\(OunjeDevelopmentServer.workerBaseURL)/v1/connect/providers") else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        if let userID = userID?.trimmingCharacters(in: .whitespacesAndNewlines), !userID.isEmpty {
            request.setValue(userID, forHTTPHeaderField: "x-user-id")
        }
        if let accessToken = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines), !accessToken.isEmpty {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            let message = (try? JSONDecoder().decode(SupabaseRestErrorResponse.self, from: data))?.message
                ?? "Provider connection lookup failed (\(httpResponse.statusCode))."
            throw RecipeImportServiceError.requestFailed(message)
        }

        return try JSONDecoder().decode(ProviderConnectionListResponse.self, from: data).providers
    }
}

@MainActor
final class MealPlanningAppStore: ObservableObject {
    static let maxPrepBatchCount = 4

    /// Canonical auth state for user data reads and writes. Callers that need a token
    /// should go through `freshUserDataSession()` instead of falling back to cached IDs.
    @Published var authSession: AuthSession?
    @Published var isOnboarded = false
    @Published var profile: UserProfile?
    @Published var latestPlan: MealPlan?
    @Published var planHistory: [MealPlan] = []
    @Published var completedMealPrepCycles: [MealPrepCompletedCycle] = []
    @Published var recurringPrepRecipes: [RecurringPrepRecipe] = []
    @Published var automationState: MealPrepAutomationState?
    @Published var latestInstacartRun: InstacartRunLogSummary?
    @Published private(set) var latestBlockingInstacartRun: InstacartRunLogSummary?
    @Published var latestGroceryOrder: GroceryOrderSummaryRecord?
    @Published private(set) var isInstacartProviderConnected = false
    @Published var membershipEntitlement: AppUserEntitlement?
    @Published var availableMembershipProducts: [OunjeMembershipPlan: StoreProductSnapshot] = [:]
    @Published var isBillingBusy = false
    @Published var billingStatusMessage: String?
    /// True after the first `refreshMembershipEntitlement` call completes (success or failure).
    /// Used to hold the paywall gate splash until entitlement is confirmed.
    @Published private(set) var membershipEntitlementResolved: Bool = false
    @Published private(set) var isRefreshingMembershipEntitlement: Bool = false
    /// True only after a server bootstrap or Phase 2 entitlement refresh confirms
    /// the current account's membership state.
    @Published private(set) var membershipEntitlementServerConfirmed: Bool = false
    @Published var manualInstacartRerunQueuedAt: Date?
    @Published var isManualAutoshopRunning = false
    @Published var manualAutoshopErrorMessage: String?
    @Published var isDeactivatingAccount = false
    @Published var isGenerating = false
    @Published var isRefreshingPrepRecipes = false
    @Published private(set) var latestPlanRevision = 0
    /// The plan batch currently selected across Recipes and Cart. nil means
    /// the legacy single-batch view (plan has no named batches yet).
    @Published var activeBatchID: UUID? = nil
    @Published private(set) var isRefreshingMainShopSnapshot = false
    @Published var isHydratingRemoteState = false
    @Published var hasResolvedInitialState = false
    @Published var lastOnboardingStep = 0
    @Published private(set) var isCompletingOnboarding = false
    @Published private(set) var authSessionNilMetrics: [String: Int] = [:]

    private let planner = MealPlanningAgent()
    private var activeGenerationToken = UUID()
    private var prepRecipeOverrides: [PrepRecipeOverride] = []
    private var latestPlanArtifactRefreshTask: Task<Void, Never>?
    private var recurringPrepToggleRecipeIDs = Set<String>()
    private var lastLocalPrepMutationAt: Date?
    private var deletedPrepBatchIDs = Set<UUID>()
    /// Guard against two concurrent calls to maybeStartInstacartRunIfNeeded
    /// (e.g., realtime event + background poll arriving within the same second).
    private var isAutoshopRunInFlight = false

    private let authSessionKey = "agentic-auth-session-v1"
    private let onboardedKey = "agentic-onboarded-v1"
    private let profileKey = "agentic-meal-profile-v1"
    private let historyKeyPrefix = "agentic-meal-history-v2"
    private let completedHistoryKeyPrefix = "agentic-meal-completed-history-v1"
    private let automationStateKeyPrefix = "agentic-meal-automation-state-v1"
    private let pendingCartSyncIntentKeyPrefix = "agentic-pending-cart-sync-intent-v1"
    private let prepRecipeOverridesKeyPrefix = "agentic-prep-recipe-overrides-v1"
    private let recurringPrepRecipesKeyPrefix = "agentic-recurring-prep-recipes-v1"
    private let legacyHistoryKey = "agentic-meal-history-v1"
    private let onboardingStepKey = "agentic-onboarding-step-v1"
    private let cachedEntryRouteKey = "agentic-cached-entry-route-v1"
    private let pendingOnboardingCompletionKeyPrefix = "agentic-pending-onboarding-completion-v1"
    private let sharedAuthSessionKey = "agentic-share-auth-session-v1"
    private let liveUserIDKey = "agentic-live-user-id-v1"
    private let instacartProviderConnectionKeyPrefix = "agentic-instacart-provider-connected-v1"
    private let hiddenMainShopItemsKeyPrefix = "agentic-hidden-main-shop-items-v1"
    private let deletedPrepBatchIDsKeyPrefix = "agentic-deleted-prep-batches-v1"
    private let authKeychainService = "net.ounje.auth"
    private let authKeychainAccount = "agentic-auth-session-v1"
    static let googleDevUserIDKey = "agentic-google-dev-user-id-v1"
    static let googleDevEmailKey = "agentic-google-dev-email-v1"
    private var activeHistoryUserID: String?
    private var isRunningAutomationPass = false
    private var lastGrocerySourceRefreshFingerprint: String?
    private var lastAutomationSceneActiveAt: Date?
    private var lastTrackingAuthFailureAt: Date?
    private var lastTrackingAuthFailureUserID: String?
    private var lastProviderConnectionRefreshAt: Date?
    private var lastProviderConnectionRefreshUserID: String?
    private var lastInstacartRunLoadAt: Date?
    private var lastGroceryOrderLoadAt: Date?
    private var authStateRevision = 0
    private enum AuthSessionRefreshOutcome {
        case refreshed(AuthSession)
        case missingRefreshToken
        case invalidRefreshToken
        case transientFailure
    }

    private enum FreshUserDataSessionNilReason: String {
        case noAuthSession
        case needsReauthentication
        case refreshUnavailable
        case missingAccessToken
    }

    private struct PersistedAuthSessionCandidate {
        let session: AuthSession
        let sourcePriority: Int
    }

    private var authRefreshTask: Task<AuthSessionRefreshOutcome, Never>?
    private var shareImportAuthorizationRefreshTask: Task<Void, Never>?
    private var authSessionNeedsReauthentication = false
    private var lastTransientAuthRefreshFailureAt: Date?
    private var freshUserDataSessionNilCounts: [FreshUserDataSessionNilReason: Int] = [:]
    private var lastFreshUserDataSessionNilLogAt: [FreshUserDataSessionNilReason: Date] = [:]
    private var cachedAuthenticatedEntryRoute: CachedAuthenticatedEntryRoute?
    private var hasPersistedOnboardingState = false
    // Set to true only when the server (or a completed onboarding flow) has positively
    // confirmed the user's onboarding state. Guards against showing the onboarding screen
    // on reinstall + network failure, where hasResolvedInitialState becomes true but
    // isOnboarded stays false simply because the bootstrap network call timed out.
    private var bootstrapDidConfirmOnboardingState = false
    private var pendingCartSyncIntent: PendingCartSyncIntent?
    private var remoteMealPrepCycleLoadState: RemoteMealPrepCycleLoadState = .notRequested
    @Published private(set) var hiddenMainShopItemKeys: Set<String> = []
    private var hiddenMainShopPlanID: UUID?
    /// UI/tracking hint restored from disk when token refresh is not available.
    /// It must not be treated as proof that user-scoped Supabase writes can run.
    private var cachedLiveUserID: String?
    var onRuntimeProfileStateChanged: ((String?, UserProfile?, Bool, Int, AppUserEntitlement?) -> Void)?
    private var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: SharedRecipeImportConstants.appGroupID)
    }

    private var shouldForceOnboardingIncomplete: Bool {
        OunjeLaunchFlags.forceOnboardingIncomplete
    }

    init() {
        loadState()
    }

    var isAutoshopManualBetaOnly: Bool {
        false
    }

    var nextRunDate: Date? {
        guard let profile else { return nil }
        return profile.scheduledDeliveryDate()
    }

    var effectivePricingTier: OunjePricingTier {
        if OunjeLaunchFlags.paywallsEnabled {
            guard entitlementBelongsToCurrentUser else { return .free }
            return membershipEntitlement?.effectiveTier ?? .free
        }
        return membershipEntitlement?.effectiveTier ?? profile?.pricingTier ?? .free
    }

    var hasActivePaidEntitlement: Bool {
        guard OunjeLaunchFlags.paywallsEnabled else {
            return effectivePricingTier != .free
        }
#if DEBUG && targetEnvironment(simulator)
        if OunjeLaunchFlags.usesSimulatorBillingBypass, isAuthenticated {
            return true
        }
#endif
        return entitlementBelongsToCurrentUser
            && membershipEntitlement?.isActive == true
            && membershipEntitlement?.effectiveTier != .free
    }

    private var entitlementBelongsToCurrentUser: Bool {
        guard let entitlementUserID = membershipEntitlement?.userID
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !entitlementUserID.isEmpty,
              let currentUserID = (authSession?.userID ?? resolvedLiveUserID)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !currentUserID.isEmpty else {
            return false
        }
        return entitlementUserID == currentUserID
    }

    var isAuthenticated: Bool {
        authSession != nil
    }

    var canRenderCachedPlannerState: Bool {
        provisionalAuthenticatedEntryRoute == .planner
    }

    func needsLegacyBootstrapRecovery(for snapshot: UserRuntimeSnapshot) -> Bool {
        guard snapshot.userID == (resolvedLiveUserID ?? authSession?.userID) else { return false }
        let hasUsableLocalProfile = profile != nil && !isPlaceholderStarterProfile(profile)
        if snapshot.profileState?.onboarded == true, snapshot.profile == nil, !hasUsableLocalProfile {
            return true
        }
        if snapshot.profileState == nil, !hasUsableLocalProfile {
            return true
        }
        return false
    }

    func markBootstrapRecoveryDeferred() {
        guard isAuthenticated else { return }
        isHydratingRemoteState = false
        isRefreshingPrepRecipes = false
        // Returning users with a cached plan can keep using the app while a
        // partial bootstrap response is retried on the next foreground. Leaving
        // this unresolved produced an indefinite full-screen splash.
        let canUseCachedPlanner = hasCachedPlannerEvidence
        hasResolvedInitialState = true
        if canUseCachedPlanner {
            bootstrapDidConfirmOnboardingState = false
        } else {
            // A confirmed account with no recoverable profile cannot render the
            // planner. Route to profile setup instead of holding a permanent loader.
            profile = profile ?? .starter
            isOnboarded = false
            bootstrapDidConfirmOnboardingState = true
            cacheAuthenticatedEntryRoute(.onboarding)
        }
    }

    var requiresProfileOnboarding: Bool {
        guard isAuthenticated else { return false }
        guard hasResolvedInitialState else {
            return false
        }
        if shouldForceOnboardingIncomplete {
            return true
        }

        // Require positive confirmation before routing to onboarding. On app reopen,
        // a restored auth session can exist before runtime/server bootstrap has
        // re-applied the user snapshot. A stale local `onboarded=false` flag must not
        // win that race and send a returning user through onboarding.
        guard bootstrapDidConfirmOnboardingState || hasPersistedOnboardingState else {
            return false
        }
        if !isOnboarded, !bootstrapDidConfirmOnboardingState, hasCachedPlannerEvidence {
            return false
        }
        // If the user has an active subscription, let them into the app even when
        // onboarding didn't complete cleanly (e.g. after subscribing from the
        // in-onboarding paywall and completeOnboarding is slow or failed).
        if membershipEntitlementResolved && membershipEntitlement?.isActive == true {
            return false
        }
        return !isOnboarded
    }

    var shouldShowBootstrapLoadingView: Bool {
        guard isAuthenticated else { return false }
        guard !hasResolvedInitialState || isHydratingRemoteState else { return false }
        return provisionalAuthenticatedEntryRoute != .planner
    }

    var shouldHoldPlannerSplash: Bool {
        guard isAuthenticated, isOnboarded else { return false }
        if isCompletingOnboarding {
            return true
        }
        if !hasResolvedInitialState || isHydratingRemoteState {
            return !canRenderCachedPlannerState && latestPlan == nil
        }
        return latestPlan == nil && isRefreshingPrepRecipes && !canRenderCachedPlannerState
    }

    var resolvedLiveUserID: String? {
        let authUserID = authSession?.userID.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !authUserID.isEmpty {
            return authUserID
        }

        let cachedUserID = cachedLiveUserID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cachedUserID.isEmpty ? nil : cachedUserID
    }

    var activeRecurringPrepRecipeIDs: Set<String> {
        Set(recurringPrepRecipes.filter(\.isEnabled).map(\.recipeID))
    }

    var liveTrackingSession: AuthSession? {
        guard let resolvedLiveUserID else { return nil }
        return AuthSession(
            provider: authSession?.provider ?? .apple,
            userID: resolvedLiveUserID,
            email: authSession?.email,
            displayName: authSession?.displayName,
            signedInAt: authSession?.signedInAt ?? .now,
            accessToken: authSession?.accessToken,
            refreshToken: authSession?.refreshToken
        )
    }

    var resolvedTrackingSession: AuthSession? {
        authSession ?? liveTrackingSession
    }

    func signIn(
        with session: AuthSession,
        onboarded: Bool,
        profile remoteProfile: UserProfile? = nil,
        lastOnboardingStep remoteStep: Int = 0
    ) {
        authStateRevision += 1
        resetMembershipStateIfNeeded(for: session.userID)
        if activeHistoryUserID != session.userID {
            loadHistory(for: session.userID)
            loadCompletedMealPrepCycleCache(for: session.userID)
            loadAutomationStateCache(for: session.userID)
            loadPendingCartSyncIntentCache(for: session.userID)
            loadPrepRecipeOverridesCache(for: session.userID)
            loadRecurringPrepRecipesCache(for: session.userID)
        }
        remoteMealPrepCycleLoadState = .notRequested
        if shouldForceOnboardingIncomplete {
            profile = .starter
            saveProfile()
        } else if let remoteProfile {
            profile = remoteProfile
            saveProfile()
        } else if profile == nil, !onboarded {
            profile = .starter
            saveProfile()
        }
        authSession = session
        cachedLiveUserID = session.userID
        let effectiveOnboarded = shouldForceOnboardingIncomplete ? false : onboarded
        let effectiveOnboardingStep = shouldForceOnboardingIncomplete ? 0 : remoteStep
        isOnboarded = effectiveOnboarded
        lastOnboardingStep = effectiveOnboardingStep
        bootstrapDidConfirmOnboardingState = true
        hasResolvedInitialState = true
        cacheAuthenticatedEntryRoute(effectiveOnboarded ? .planner : .onboarding)
        saveAuthSession(session)
        loadPersistedProviderConnectionState(for: session.userID)
        saveOnboardingState()
        saveOnboardingStep()
    }

    func persistAuthSession(_ session: AuthSession) {
        authStateRevision += 1
        authSessionNeedsReauthentication = false
        let previousUserID = authSession?.userID ?? cachedLiveUserID
        resetMembershipStateIfNeeded(for: session.userID)
        if previousUserID != session.userID {
            loadHistory(for: session.userID)
            loadCompletedMealPrepCycleCache(for: session.userID)
            loadAutomationStateCache(for: session.userID)
            loadPendingCartSyncIntentCache(for: session.userID)
            loadPrepRecipeOverridesCache(for: session.userID)
            loadRecurringPrepRecipesCache(for: session.userID)
            remoteMealPrepCycleLoadState = .notRequested
        }
        authSession = session
        cachedLiveUserID = session.userID
        // Reset the resolved-state flag so the bootstrap loading splash is shown while we
        // re-confirm the user's onboarding and membership state from the server. Without
        // this, signing out (which sets hasResolvedInitialState=true) then back in would
        // skip the splash and immediately evaluate routing with isOnboarded=false, causing
        // the first onboarding page to flash briefly before bootstrap completes.
        hasResolvedInitialState = false
        saveAuthSession(session)
    }

    func applyRuntimeSnapshot(_ snapshot: UserRuntimeSnapshot, source: UserRuntimeSnapshotSource) {
        let snapshotUserID = snapshot.userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snapshotUserID.isEmpty else { return }

        let currentUserID = resolvedLiveUserID ?? authSession?.userID
        if let currentUserID,
           !currentUserID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           currentUserID != snapshotUserID {
            return
        }

        if snapshot.profileState?.isDeactivated == true {
            resetAll()
            return
        }

        if activeHistoryUserID != snapshotUserID {
            loadHistory(for: snapshotUserID)
            loadCompletedMealPrepCycleCache(for: snapshotUserID)
            loadAutomationStateCache(for: snapshotUserID)
            loadPendingCartSyncIntentCache(for: snapshotUserID)
            loadPrepRecipeOverridesCache(for: snapshotUserID)
            loadRecurringPrepRecipesCache(for: snapshotUserID)
        }

        cachedLiveUserID = snapshotUserID
        saveLiveUserID(snapshotUserID)

        if let state = snapshot.profileState {
            let hasPendingCompletion = hasPendingOnboardingCompletion(for: snapshotUserID)
                && isOnboarded
                && profile != nil
            let localProfile = state.onboarded && snapshot.profile == nil && isPlaceholderStarterProfile(profile)
                ? nil
                : profile
            let recoveredProfile = snapshot.profile ?? localProfile
            let effectiveOnboarded = state.onboarded || hasPendingCompletion
            isOnboarded = shouldForceOnboardingIncomplete ? false : effectiveOnboarded && recoveredProfile != nil
            lastOnboardingStep = shouldForceOnboardingIncomplete
                ? 0
                : max(
                    hasPendingCompletion ? FirstLoginOnboardingView.SetupStep.completedRawValue : 0,
                    state.lastOnboardingStep
                )
            hasPersistedOnboardingState = true
            if source == .remote || snapshot.profile != nil {
                bootstrapDidConfirmOnboardingState = true
            }
            cacheAuthenticatedEntryRoute(isOnboarded ? .planner : .onboarding)
            saveOnboardingState()
            saveOnboardingStep()
            if source == .remote, state.onboarded, recoveredProfile != nil {
                clearPendingOnboardingCompletion(for: snapshotUserID)
            }

            if let authSession {
                self.authSession = AuthSession(
                    provider: state.authProvider ?? authSession.provider,
                    userID: snapshotUserID,
                    email: state.email ?? authSession.email,
                    displayName: state.displayName ?? authSession.displayName,
                    signedInAt: authSession.signedInAt,
                    accessToken: authSession.accessToken,
                    refreshToken: authSession.refreshToken
                )
                if let updatedSession = self.authSession {
                    saveAuthSession(updatedSession)
                }
            }
        }

        if shouldForceOnboardingIncomplete {
            profile = .starter
        } else if let runtimeProfile = snapshot.profile {
            profile = runtimeProfile
        } else if snapshot.profileState?.onboarded == true, isPlaceholderStarterProfile(profile) {
            profile = nil
            UserDefaults.standard.removeObject(forKey: profileKey)
        } else if !isOnboarded, profile == nil {
            // Only create starter state for confirmed incomplete users. If the
            // user is onboarded and an older bootstrap payload lacks profile_json,
            // keep any legacy local profile instead of downgrading the account.
            profile = .starter
        }
        if profile != nil {
            saveProfile()
        }
        if let selectedStyle = snapshot.selectedRecipeTypographyStyle {
            RecipeTypographyPreferenceStore.persist(selectedStyle)
        } else {
            RecipeTypographyPreferenceStore.persistFromProfile(profile)
        }

        if shouldApplyRuntimeEntitlement(snapshot.entitlement) {
            membershipEntitlement = snapshot.entitlement
        }
        syncProfilePricingTierToEntitlement()
        if source == .remote || source == .disk || snapshot.entitlement?.isActive == true {
            membershipEntitlementResolved = true
            billingStatusMessage = nil
        }
        if source == .remote {
            membershipEntitlementServerConfirmed = true
        }

        if let snapshotLatestPlan = snapshot.latestPlan,
           hasPersistablePrepContent(snapshotLatestPlan) {
            let shouldSkipStaleRemotePlan = lastLocalPrepMutationAt.map {
                source == .remote && Date().timeIntervalSince($0) < 45
            } ?? false
            if !shouldSkipStaleRemotePlan {
                let localLatestPlan = latestPlan
                let preferredLatestPlan = localLatestPlan.map {
                    shouldKeepLocalLatestPlan($0, overRemote: snapshotLatestPlan) ? $0 : snapshotLatestPlan
                } ?? snapshotLatestPlan
                let shouldRepairRemoteLatestPlan = source == .remote
                    && localLatestPlan != nil
                    && preferredLatestPlan == localLatestPlan
                    && preferredLatestPlan != snapshotLatestPlan
                updateCurrentPlanCache(with: preferredLatestPlan, persistRemote: false)
                if shouldRepairRemoteLatestPlan {
                    Task(priority: .utility) { [weak self] in
                        _ = await self?.persistLatestPlanRemotelyIfPossible(preferredLatestPlan)
                    }
                }
                let count = max(1, snapshot.prepSummary.historyCount ?? 1)
                remoteMealPrepCycleLoadState = .loaded(count)
                isRefreshingPrepRecipes = false
            }
        } else if source == .remote, snapshot.prepSummary.historyCount == 0 {
            remoteMealPrepCycleLoadState = .empty
        }

        if let latestRun = snapshot.cartSummary.latestInstacartRun {
            latestInstacartRun = latestRun
            let status = latestRun.normalizedStatusKind
            let retryState = latestRun.normalizedRetryState
            latestBlockingInstacartRun = (status == "running" || status == "queued" || retryState == "queued" || retryState == "running" || status == "partial")
                ? latestRun
                : latestBlockingInstacartRun
        } else if source == .remote {
            latestInstacartRun = nil
            latestBlockingInstacartRun = nil
        }
        if let latestOrder = snapshot.cartSummary.latestGroceryOrder {
            latestGroceryOrder = latestOrder
        } else if source == .remote {
            latestGroceryOrder = nil
        }

        if let providerConnections = snapshot.providerConnections {
            applyProviderConnections(providerConnections, for: snapshotUserID)
        }

        hasResolvedInitialState = true
        isHydratingRemoteState = false
    }

    func refreshPostRuntimeBootstrapDetails(session: AuthSession, runtimeSnapshot: UserRuntimeSnapshot? = nil) async {
        guard authSession?.userID == session.userID || resolvedLiveUserID == session.userID else { return }
        guard isOnboarded else { return }

        let bootstrapHistoryCount = runtimeSnapshot?.prepSummary.historyCount ?? 0
        let shouldLoadRemotePlan = latestPlan.map { plan in
            !hasPersistablePrepContent(plan)
                || ((plan.batches?.count ?? 0) <= 1 && bootstrapHistoryCount > 1)
        } ?? true
        if shouldLoadRemotePlan {
            isRefreshingPrepRecipes = true
        }

        async let overridesLoad: Void = loadPrepRecipeOverrides(userID: session.userID, accessToken: session.accessToken)
        async let recurringLoad: Void = loadRecurringPrepRecipes(userID: session.userID, accessToken: session.accessToken)
        let remotePlanLoadState: RemoteMealPrepCycleLoadState? = shouldLoadRemotePlan
            ? await loadMealPrepCycles(userID: session.userID, accessToken: session.accessToken)
            : nil
        _ = await overridesLoad
        _ = await recurringLoad

        if let remotePlanLoadState {
            await repairRemotePrepStateIfNeeded(session: session, remotePlanLoadState: remotePlanLoadState)
        }
        await reconcileLatestPlanWithPrepOverrides()
        isRefreshingPrepRecipes = false

        Task { @MainActor [weak self] in
            guard let self else { return }
            async let completedCyclesLoad: Void = self.loadCompletedMealPrepCycles(userID: session.userID, accessToken: session.accessToken)
            async let automationLoad: Void = self.loadAutomationState(userID: session.userID, accessToken: session.accessToken)
            async let cartRepairLoad: Void = self.repairRemoteCartStateIfNeeded(session: session)
            if runtimeSnapshot == nil {
                async let instacartLoad: Void = self.loadLatestInstacartRun()
                async let groceryLoad: Void = self.loadLatestGroceryOrder()
                async let providerLoad: Void = self.refreshProviderConnectionState()
                _ = await completedCyclesLoad
                _ = await automationLoad
                _ = await cartRepairLoad
                _ = await instacartLoad
                _ = await groceryLoad
                _ = await providerLoad
            } else if runtimeSnapshot?.providerConnections == nil {
                async let providerLoad: Void = self.refreshProviderConnectionState()
                _ = await completedCyclesLoad
                _ = await automationLoad
                _ = await cartRepairLoad
                _ = await providerLoad
            } else {
                _ = await completedCyclesLoad
                _ = await automationLoad
                _ = await cartRepairLoad
            }
        }
    }

    func setInstacartProviderConnected(_ isConnected: Bool, for userID: String? = nil) {
        isInstacartProviderConnected = isConnected
        savePersistedProviderConnectionState(isConnected, for: userID ?? resolvedLiveUserID ?? authSession?.userID)
    }

    private func applyProviderConnections(_ providers: [ProviderConnectionRecord], for userID: String) {
        let instacartConnected = providers.contains { provider in
            provider.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "instacart"
                && provider.connected
        }
        isInstacartProviderConnected = instacartConnected
        lastProviderConnectionRefreshUserID = userID
        lastProviderConnectionRefreshAt = Date()
        savePersistedProviderConnectionState(instacartConnected, for: userID)
    }

    @discardableResult
    func freshTrackingSession() async -> AuthSession? {
        await freshUserDataSession()
    }

    @discardableResult
    func freshUserDataSession() async -> AuthSession? {
        guard authSession != nil else {
            recordFreshUserDataSessionNil(reason: .noAuthSession)
            return nil
        }
        guard !authSessionNeedsReauthentication else {
            recordFreshUserDataSessionNil(reason: .needsReauthentication)
            return nil
        }
        guard let session = await refreshAuthSessionIfNeeded() else {
            recordFreshUserDataSessionNil(reason: .refreshUnavailable)
            return nil
        }
        let token = session.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty else {
            recordFreshUserDataSessionNil(reason: .missingAccessToken)
            return nil
        }
        return session
    }

    private func recordFreshUserDataSessionNil(reason: FreshUserDataSessionNilReason) {
        let count = (freshUserDataSessionNilCounts[reason] ?? 0) + 1
        freshUserDataSessionNilCounts[reason] = count
        authSessionNilMetrics[reason.rawValue] = count

        let now = Date()
        let lastLoggedAt = lastFreshUserDataSessionNilLogAt[reason] ?? .distantPast
        guard count == 1 || count.isMultiple(of: 10) || now.timeIntervalSince(lastLoggedAt) > 300 else { return }
        lastFreshUserDataSessionNilLogAt[reason] = now
        print("[MealPlanningAppStore] freshUserDataSession returned nil reason=\(reason.rawValue) count=\(count) hasAuthSession=\(authSession != nil) hasCachedUserID=\(cachedLiveUserID != nil) needsReauth=\(authSessionNeedsReauthentication)")
    }

    func refreshMembershipEntitlement(trigger: String) async {
        guard !isRefreshingMembershipEntitlement else { return }
        isRefreshingMembershipEntitlement = true
        defer { isRefreshingMembershipEntitlement = false }

        guard OunjeLaunchFlags.paywallsEnabled else {
            availableMembershipProducts = [:]
            membershipEntitlement = nil
            billingStatusMessage = nil
            syncProfilePricingTierToEntitlement()
            membershipEntitlementResolved = true
            return
        }

        if OunjeLaunchFlags.usesSimulatorBillingBypass {
            // On simulator the bypass always succeeds — even if auth is in a
            // needsReauthentication loop, the entitlement is faked locally so
            // the developer is never blocked by the paywall gate.
            let _ = applySimulatorDevelopmentEntitlement()
            membershipEntitlementResolved = true
            membershipEntitlementServerConfirmed = true
            return
        }

        let previousEntitlement = membershipEntitlement

        guard let session = await freshUserDataSession() else {
            // A stale signed-in session can fail server refresh while StoreKit still
            // knows the user's subscription. Resolve from local membership state
            // instead of leaving the root splash waiting forever.
            if let cachedSession = authSession {
                let localSnapshot = try? await StoreKitMembershipBillingService.shared.currentEntitlementSnapshot(userID: cachedSession.userID)
                let currentEntitlement = membershipEntitlement
                if let localSnapshot {
                    membershipEntitlement = localSnapshot
                    billingStatusMessage = nil
                } else if currentEntitlement?.isActive == true {
                    membershipEntitlement = currentEntitlement
                    billingStatusMessage = nil
                } else if previousEntitlement?.isActive == true {
                    membershipEntitlement = previousEntitlement
                    billingStatusMessage = nil
                } else {
                    membershipEntitlement = nil
                    billingStatusMessage = "[\(trigger)] Membership session is unavailable."
                }
            } else {
                billingStatusMessage = nil
                membershipEntitlement = nil
            }
            syncProfilePricingTierToEntitlement()
            membershipEntitlementResolved = true
            // Missing authentication is not server confirmation. Keep a previously
            // confirmed state only when it still belongs to this account; otherwise
            // the root view holds behind membership verification instead of either
            // showing a false paywall or exposing the app.
            membershipEntitlementServerConfirmed = membershipEntitlementServerConfirmed
                && entitlementBelongsToCurrentUser
            onRuntimeProfileStateChanged?(authSession?.userID ?? cachedLiveUserID, profile, isOnboarded, lastOnboardingStep, membershipEntitlement)
            return
        }

        // ── Phase 1: Local StoreKit scan (reads from device, no network) ──────────
        // Route from the best local/cached state immediately. The server refresh
        // below remains authoritative, but it must not hold the root gate behind a
        // slow network/DB request during sign-in or app launch.
        let localSnapshot = try? await StoreKitMembershipBillingService.shared.currentEntitlementSnapshot(userID: session.userID)
        if let localSnapshot {
            membershipEntitlement = localSnapshot
            syncProfilePricingTierToEntitlement()
            membershipEntitlementResolved = true
        } else if previousEntitlement?.isActive == true {
            membershipEntitlement = previousEntitlement
            syncProfilePricingTierToEntitlement()
            membershipEntitlementResolved = true
        } else {
            membershipEntitlement = nil
            syncProfilePricingTierToEntitlement()
            membershipEntitlementResolved = true
        }
        onRuntimeProfileStateChanged?(session.userID, profile, isOnboarded, lastOnboardingStep, membershipEntitlement)

        // ── Phase 2: Server sync (best-effort, non-blocking for UI) ─────────────
        // Keep the server's entitlement record up to date and pull the authoritative
        // state back.  On no network the 20 s timeouts fire and we keep the local
        // StoreKit snapshot already applied above.
        var syncedEntitlement: AppUserEntitlement?
        if let localSnapshot {
            syncedEntitlement = try? await SupabaseEntitlementService.shared.syncCurrentEntitlement(
                snapshot: localSnapshot,
                userID: session.userID,
                accessToken: session.accessToken
            )
        }
        do {
            let remoteEntitlement = try await SupabaseEntitlementService.shared.fetchCurrentEntitlement(
                userID: session.userID,
                accessToken: session.accessToken
            )
            let currentEntitlement = membershipEntitlement
            if localSnapshot?.isActive == true {
                membershipEntitlement = syncedEntitlement?.isActive == true ? syncedEntitlement : localSnapshot
            } else if let syncedEntitlement {
                membershipEntitlement = syncedEntitlement
            } else if shouldPreserveActiveEntitlementDuringRefresh(currentEntitlement, userID: session.userID) {
                membershipEntitlement = currentEntitlement
            } else if let remoteEntitlement {
                membershipEntitlement = remoteEntitlement
            } else {
                membershipEntitlement = localSnapshot
            }
            syncProfilePricingTierToEntitlement()
            billingStatusMessage = nil
            membershipEntitlementResolved = true
            membershipEntitlementServerConfirmed = true
            onRuntimeProfileStateChanged?(session.userID, profile, isOnboarded, lastOnboardingStep, membershipEntitlement)
        } catch {
            // Server unreachable — keep the local StoreKit snapshot.
            let currentEntitlement = membershipEntitlement
            if localSnapshot == nil,
               currentEntitlement?.isActive != true,
               previousEntitlement?.isActive != true {
                membershipEntitlement = nil
                syncProfilePricingTierToEntitlement()
            }
            billingStatusMessage = "[\(trigger)] \(error.localizedDescription)"
            membershipEntitlementResolved = true
            onRuntimeProfileStateChanged?(session.userID, profile, isOnboarded, lastOnboardingStep, membershipEntitlement)
        }

        // Products are for paywall display only. Do not block entitlement gating
        // behind App Store product lookup.
        do {
            availableMembershipProducts = try await StoreKitMembershipBillingService.shared.fetchProductsByPlan()
        } catch {
            if billingStatusMessage == nil {
                billingStatusMessage = error.localizedDescription
            }
        }
    }

    func purchaseMembershipPlan(_ plan: OunjeMembershipPlan) async -> Bool {
        guard OunjeLaunchFlags.paywallsEnabled else {
            billingStatusMessage = nil
            return false
        }

        if OunjeLaunchFlags.usesSimulatorBillingBypass {
            return applySimulatorDevelopmentEntitlement(plan: plan)
        }

        guard plan.tier != .free, plan.tier != .foundingLifetime else {
            await refreshMembershipEntitlement(trigger: "billing-noop")
            return hasActivePaidEntitlement
        }

        isBillingBusy = true
        defer { isBillingBusy = false }

        do {
            guard let session = await freshUserDataSession() else {
                throw StoreBillingError.authenticationRequired
            }
            let snapshot = try await StoreKitMembershipBillingService.shared.purchase(plan: plan, userID: session.userID)
            membershipEntitlement = snapshot
            syncProfilePricingTierToEntitlement()
            billingStatusMessage = nil
            membershipEntitlementResolved = true
            membershipEntitlementServerConfirmed = false
            onRuntimeProfileStateChanged?(session.userID, profile, isOnboarded, lastOnboardingStep, membershipEntitlement)

            do {
                let syncedEntitlement = try await SupabaseEntitlementService.shared.syncCurrentEntitlement(
                    snapshot: snapshot,
                    userID: session.userID,
                    accessToken: session.accessToken
                )
                let remoteEntitlement = try await SupabaseEntitlementService.shared.fetchCurrentEntitlement(
                    userID: session.userID,
                    accessToken: session.accessToken
                )
                if snapshot.isActive {
                    membershipEntitlement = syncedEntitlement?.isActive == true
                        ? syncedEntitlement
                        : snapshot
                } else if let syncedEntitlement {
                    membershipEntitlement = syncedEntitlement
                } else {
                    membershipEntitlement = remoteEntitlement ?? snapshot
                }
                syncProfilePricingTierToEntitlement()
                membershipEntitlementServerConfirmed = true
                onRuntimeProfileStateChanged?(session.userID, profile, isOnboarded, lastOnboardingStep, membershipEntitlement)
            } catch {
                print("[Membership] Post-purchase entitlement sync failed:", error.localizedDescription)
                onRuntimeProfileStateChanged?(session.userID, profile, isOnboarded, lastOnboardingStep, membershipEntitlement)
            }

            return hasActivePaidEntitlement
        } catch {
            billingStatusMessage = error.localizedDescription
            await refreshMembershipEntitlement(trigger: "billing-purchase-failed")
            return false
        }
    }

    func purchaseMembershipTier(_ tier: OunjePricingTier) async -> Bool {
        await purchaseMembershipPlan(.init(tier: tier, cadence: .monthly))
    }

    func restoreMembershipPurchases() async -> Bool {
        guard OunjeLaunchFlags.paywallsEnabled else {
            billingStatusMessage = nil
            return true
        }

        if OunjeLaunchFlags.usesSimulatorBillingBypass {
            return applySimulatorDevelopmentEntitlement()
        }

        isBillingBusy = true
        defer { isBillingBusy = false }

        do {
            guard let session = await freshUserDataSession() else {
                throw StoreBillingError.authenticationRequired
            }
            let localSnapshot = try await StoreKitMembershipBillingService.shared.restorePurchases(userID: session.userID)
            if let localSnapshot {
                _ = try? await SupabaseEntitlementService.shared.syncCurrentEntitlement(
                    snapshot: localSnapshot,
                    userID: session.userID,
                    accessToken: session.accessToken
                )
            }
            await refreshMembershipEntitlement(trigger: "billing-restore")
            billingStatusMessage = nil
            return true
        } catch {
            billingStatusMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    private func applySimulatorDevelopmentEntitlement(
        plan: OunjeMembershipPlan = .init(tier: .plus, cadence: .monthly)
    ) -> Bool {
#if DEBUG && targetEnvironment(simulator)
        let rawUserID = authSession?.userID
            ?? resolvedLiveUserID
            ?? cachedLiveUserID
            ?? ""
        let userID = rawUserID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userID.isEmpty else {
            billingStatusMessage = StoreBillingError.authenticationRequired.localizedDescription
            return false
        }
#else
        guard let session = authSession,
              !shouldDiscardLocalOnlyAuthSession(session) else {
            billingStatusMessage = StoreBillingError.authenticationRequired.localizedDescription
            return false
        }
        let userID = session.userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userID.isEmpty else {
            billingStatusMessage = StoreBillingError.authenticationRequired.localizedDescription
            return false
        }
#endif

        membershipEntitlement = simulatorDevelopmentEntitlement(userID: userID, plan: plan)
        syncProfilePricingTierToEntitlement()
        membershipEntitlementResolved = true
        billingStatusMessage = nil
        onRuntimeProfileStateChanged?(userID, profile, isOnboarded, lastOnboardingStep, membershipEntitlement)
        return true
    }

    private func simulatorDevelopmentEntitlement(
        userID: String,
        plan: OunjeMembershipPlan = .init(tier: .plus, cadence: .monthly)
    ) -> AppUserEntitlement {
        let effectiveTier = plan.tier == .free ? .plus : plan.tier
        return AppUserEntitlement(
            userID: userID,
            tier: effectiveTier,
            status: .active,
            source: .system,
            productID: "debug.simulator.\(effectiveTier.rawValue).\(plan.cadence.rawValue)",
            transactionID: "debug-simulator-\(userID)",
            originalTransactionID: "debug-simulator-\(userID)",
            expiresAt: Date().addingTimeInterval(60 * 60 * 24 * 30),
            updatedAt: Date(),
            metadata: [
                "environment": "debug_simulator",
                "billing_cadence": plan.cadence.rawValue
            ],
            signedTransactionInfo: nil
        )
    }

    @discardableResult
    func refreshAuthSessionIfNeeded() async -> AuthSession? {
        guard let currentSession = authSession else { return nil }
        guard !authSessionNeedsReauthentication else { return nil }
        let token = currentSession.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !shouldRefreshAccessToken(token) {
            return currentSession
        }
        if shouldBackOffTransientAuthRefresh() {
            return isAccessTokenUsable(token) ? currentSession : nil
        }

        switch await refreshAuthSession(currentSession) {
        case let .refreshed(refreshedSession):
            lastTransientAuthRefreshFailureAt = nil
            return persistRefreshedAuthSession(refreshedSession)
        case .missingRefreshToken, .invalidRefreshToken:
            lastTransientAuthRefreshFailureAt = nil
            if isAccessTokenUsable(token) {
                return currentSession
            }
            markAuthSessionNeedsReauthentication()
            return nil
        case .transientFailure:
            lastTransientAuthRefreshFailureAt = Date()
            // Keep using a still-valid token only for transient network/server failures.
            // Irrecoverable auth failures are handled above by clearing the signed-in state.
            return isAccessTokenUsable(token) ? currentSession : nil
        }
    }

    @discardableResult
    func refreshAuthSessionAfterAuthorizationFailure() async -> AuthSession? {
        guard let currentSession = authSession else { return nil }
        guard !authSessionNeedsReauthentication else { return nil }
        guard !shouldBackOffTransientAuthRefresh() else { return nil }
        switch await refreshAuthSession(currentSession) {
        case let .refreshed(refreshedSession):
            lastTransientAuthRefreshFailureAt = nil
            return persistRefreshedAuthSession(refreshedSession)
        case .missingRefreshToken, .invalidRefreshToken:
            lastTransientAuthRefreshFailureAt = nil
            markAuthSessionNeedsReauthentication()
            return nil
        case .transientFailure:
            lastTransientAuthRefreshFailureAt = Date()
            return nil
        }
    }

    func completeOnboarding(with profile: UserProfile, lastStep: Int) async {
        self.profile = profile
        isOnboarded = shouldForceOnboardingIncomplete ? false : true
        lastOnboardingStep = lastStep
        bootstrapDidConfirmOnboardingState = true
        hasResolvedInitialState = true
        isCompletingOnboarding = true
        cacheAuthenticatedEntryRoute(isOnboarded ? .planner : .onboarding)
        saveProfile()
        saveOnboardingState()
        saveOnboardingStep()
        onRuntimeProfileStateChanged?(resolvedLiveUserID ?? authSession?.userID, profile, isOnboarded, lastOnboardingStep, membershipEntitlement)

        let shouldPersistCompletedState = !shouldForceOnboardingIncomplete
        if shouldPersistCompletedState,
           let userID = resolvedLiveUserID ?? authSession?.userID {
            markPendingOnboardingCompletion(for: userID)
        }
        isCompletingOnboarding = false
        Task { [weak self] in
            guard let self else { return }
            await self.finalizeCompletedOnboarding(
                with: profile,
                lastStep: lastStep,
                persistCompletedState: shouldPersistCompletedState
            )
        }
    }

    func updateProfile(_ updated: UserProfile) {
        profile = updated
        saveProfile()
        onRuntimeProfileStateChanged?(resolvedLiveUserID ?? authSession?.userID, updated, isOnboarded, lastOnboardingStep, membershipEntitlement)

        guard authSession != nil else { return }
        Task(priority: .utility) {
            guard let writeSession = await self.freshUserDataSession() else { return }
            try? await SupabaseProfileStateService.shared.upsertProfile(
                userID: writeSession.userID,
                email: writeSession.email,
                displayName: updated.trimmedPreferredName ?? writeSession.displayName,
                authProvider: writeSession.provider,
                onboarded: isOnboarded,
                lastOnboardingStep: lastOnboardingStep,
                profile: updated,
                accessToken: writeSession.accessToken
                )
        }

        Task {
            await runAutomationPassIfNeeded(trigger: "profile_updated")
        }
    }

    func saveOnboardingDraft(_ profile: UserProfile, step: Int) {
        self.profile = profile
        lastOnboardingStep = step
        cacheAuthenticatedEntryRoute(.onboarding)
        saveProfile()
        saveOnboardingState()
        saveOnboardingStep()
    }

#if DEBUG
    func resetOnboardingForTesting() {
        guard isAuthenticated else { return }
        let currentSession = authSession
        let currentProfile = profile ?? .starter

        profile = currentProfile
        isOnboarded = false
        lastOnboardingStep = 0
        hasResolvedInitialState = true
        isHydratingRemoteState = false
        bootstrapDidConfirmOnboardingState = true
        hasPersistedOnboardingState = true
        cacheAuthenticatedEntryRoute(.onboarding)
        saveProfile()
        saveOnboardingState()
        saveOnboardingStep()
        onRuntimeProfileStateChanged?(resolvedLiveUserID ?? currentSession?.userID, currentProfile, false, 0, membershipEntitlement)
        if let userID = currentSession?.userID ?? resolvedLiveUserID {
            clearPendingOnboardingCompletion(for: userID)
        }

        guard let currentSession else { return }
        Task {
            try? await SupabaseProfileStateService.shared.upsertProfile(
                userID: currentSession.userID,
                email: currentSession.email,
                displayName: currentProfile.trimmedPreferredName ?? currentSession.displayName,
                authProvider: currentSession.provider,
                onboarded: false,
                lastOnboardingStep: 0,
                profile: currentProfile,
                accessToken: currentSession.accessToken
            )
        }
    }
#endif

    func bootstrapFromSupabaseIfNeeded() async {
        let bootstrapRevision = authStateRevision
        if let authSession, shouldDiscardLocalOnlyAuthSession(authSession) {
            resetAll()
            return
        }

        guard resolvedLiveUserID != nil else {
            hasResolvedInitialState = true
            isHydratingRemoteState = false
            return
        }

        guard !isHydratingRemoteState else { return }
        isHydratingRemoteState = true

        defer {
            if authStateRevision == bootstrapRevision {
                isHydratingRemoteState = false
                isRefreshingPrepRecipes = false
                hasResolvedInitialState = true
            }
        }

        guard let session = await freshUserDataSession() else {
            return
        }
        guard authStateRevision == bootstrapRevision else { return }
        cachedLiveUserID = authSession?.userID ?? cachedLiveUserID

        do {
            let remoteState = try await SupabaseProfileStateService.shared.fetchOrCreateProfileState(
                userID: session.userID,
                email: session.email,
                displayName: session.displayName,
                authProvider: session.provider,
                accessToken: session.accessToken
            )
            guard authStateRevision == bootstrapRevision else { return }
            if remoteState.isDeactivated {
                resetAll()
                return
            }

            // The server is authoritative for onboarding status on a CONFIRMED read.
            // We OR in the local "already onboarded" cache ONLY as a safety net for
            // the case where the remote state is missing a profile (network partial read).
            // When the server explicitly returns onboarded=false AND a profile exists,
            // the server wins unless this device has an unacknowledged completion write.
            // That durable intent repairs an interrupted final write; without it, a
            // deliberate server-side reset still re-triggers onboarding.
            // Without remoteState.profile being present, fall back to cached to avoid
            // a broken token clearing a returning user's onboarding state.
            let cachedCompleted = isOnboarded && profile != nil
            let hasPendingCompletion = hasPendingOnboardingCompletion(for: session.userID) && cachedCompleted
            let serverExplicitlyNotOnboarded = !remoteState.onboarded
                && remoteState.profile != nil
                && !hasPendingCompletion
            let persistedOnboarded = hasPendingCompletion
                || (serverExplicitlyNotOnboarded ? false : (remoteState.onboarded || cachedCompleted))
            let resolvedOnboarded = shouldForceOnboardingIncomplete ? false : persistedOnboarded
            let recoveredProfile = remoteState.profile ?? profile
            let recoveredStep = shouldForceOnboardingIncomplete
                ? 0
                : (hasPendingCompletion
                    ? FirstLoginOnboardingView.SetupStep.completedRawValue
                    : (
                    persistedOnboarded
                        ? FirstLoginOnboardingView.SetupStep.latestStoredRawValue(
                            remoteState.lastOnboardingStep,
                            FirstLoginOnboardingView.SetupStep.completedRawValue
                        )
                        // Not onboarded per the server (with profile confirming it's intentional)
                        // → trust the server's step so a manual reset restarts cleanly.
                        // Otherwise keep local step to avoid losing progress on a bad token read.
                        : FirstLoginOnboardingView.SetupStep.latestStoredRawValue(remoteState.lastOnboardingStep, serverExplicitlyNotOnboarded ? 0 : lastOnboardingStep)
                    )
                )

            authSession = AuthSession(
                provider: remoteState.authProvider ?? session.provider,
                userID: session.userID,
                email: remoteState.email ?? session.email,
                displayName: remoteState.displayName ?? session.displayName,
                signedInAt: session.signedInAt,
                accessToken: session.accessToken,
                refreshToken: session.refreshToken
            )
            isOnboarded = resolvedOnboarded
            profile = shouldForceOnboardingIncomplete ? .starter : (recoveredProfile ?? (resolvedOnboarded ? nil : .starter))
            lastOnboardingStep = max(0, recoveredStep)
            cacheAuthenticatedEntryRoute(resolvedOnboarded ? .planner : .onboarding)

            if let authSession {
                saveAuthSession(authSession)
            }
            saveOnboardingState()
            saveOnboardingStep()
            if profile != nil {
                saveProfile()
            }

            bootstrapDidConfirmOnboardingState = true
            hasResolvedInitialState = true

            isRefreshingPrepRecipes = true

            // Critical path: only the loads whose results gate the planner shell.
            // • overrides + recurring: needed before the prep carousel renders.
            // • loadMealPrepCycles: sets latestPlan which gates shouldHoldPlannerSplash.
            // Everything else moves to the background tail below.
            async let overridesLoad: Void = loadPrepRecipeOverrides(userID: session.userID, accessToken: session.accessToken)
            async let recurringLoad: Void = loadRecurringPrepRecipes(userID: session.userID, accessToken: session.accessToken)
            let remotePlanLoadState = await loadMealPrepCycles(userID: session.userID, accessToken: session.accessToken)
            _ = await overridesLoad
            _ = await recurringLoad

            guard authStateRevision == bootstrapRevision else { return }
            if latestPlan.map(hasPersistablePrepContent) == true {
                isRefreshingPrepRecipes = false
            }
            await repairRemotePrepStateIfNeeded(session: session, remotePlanLoadState: remotePlanLoadState)
            guard authStateRevision == bootstrapRevision else { return }
            await reconcileLatestPlanWithPrepOverrides()
            isRefreshingPrepRecipes = false
            isHydratingRemoteState = false
            hasResolvedInitialState = true
            guard authStateRevision == bootstrapRevision else { return }

            // Background tail — none of these need to complete before the shell renders:
            //  • completedCycles: feeds Cookbook history tab only.
            //  • automationState: feeds the prep schedule card.
            //  • repairRemoteCart: Supabase write, only needed when groceries are stale.
            //  • persistLatestPlan: syncs a locally-preferred plan back to Supabase.
            //  • instacart / grocery / provider: affect cart banner + delivery card.
            // All run fully in parallel; each writes to a distinct @Published property
            // so delayed results still update the UI live.
            let capturedSession = session
            let capturedPlanLoadState = remotePlanLoadState
            let capturedLatestPlan = latestPlan
            Task { @MainActor [weak self] in
                guard let self else { return }
                async let completedCyclesLoad: Void = self.loadCompletedMealPrepCycles(userID: capturedSession.userID, accessToken: capturedSession.accessToken)
                async let automationLoad: Void = self.loadAutomationState(userID: capturedSession.userID, accessToken: capturedSession.accessToken)
                async let cartRepairLoad: Void = self.repairRemoteCartStateIfNeeded(session: capturedSession)
                async let instacartLoad: Void = self.loadLatestInstacartRun()
                async let groceryLoad: Void = self.loadLatestGroceryOrder()
                async let providerLoad: Void = self.refreshProviderConnectionState()
                _ = await completedCyclesLoad
                _ = await automationLoad
                _ = await cartRepairLoad
                _ = await instacartLoad
                _ = await groceryLoad
                _ = await providerLoad
                // Persist a locally-preferred plan back to Supabase only when the
                // remote had no usable data (the plan came from local cache).
                if let plan = capturedLatestPlan, self.hasPersistablePrepContent(plan),
                   capturedPlanLoadState.confirmsNoUsablePrep {
                    _ = await self.persistLatestPlanRemotelyIfPossible(plan)
                }
            }

            guard authStateRevision == bootstrapRevision else { return }
            await emitLifecycleNotificationsIfNeeded(trigger: "bootstrap")
            await emitEngagementNudgesIfNeeded()

            if !shouldForceOnboardingIncomplete,
                (persistedOnboarded != remoteState.onboarded ||
                recoveredProfile != nil && remoteState.profile == nil ||
                recoveredStep != remoteState.lastOnboardingStep ||
                remoteState.authProvider != session.provider) {
                do {
                    try await SupabaseProfileStateService.shared.upsertProfile(
                        userID: session.userID,
                        email: remoteState.email ?? session.email,
                        displayName: recoveredProfile?.trimmedPreferredName ?? remoteState.displayName ?? session.displayName,
                        authProvider: session.provider,
                        onboarded: persistedOnboarded,
                        lastOnboardingStep: recoveredStep,
                        profile: recoveredProfile,
                        accessToken: session.accessToken
                    )
                    if hasPendingCompletion, persistedOnboarded {
                        clearPendingOnboardingCompletion(for: session.userID)
                    }
                } catch { }
            }
        } catch { }
    }

    private func persistRefreshedAuthSession(_ session: AuthSession) -> AuthSession {
        authSessionNeedsReauthentication = false
        authSession = session
        saveAuthSession(session)
        return session
    }

    private func markAuthSessionNeedsReauthentication() {
        authSessionNeedsReauthentication = true
        isHydratingRemoteState = false
        isRefreshingPrepRecipes = false
        hasResolvedInitialState = true
        if membershipEntitlement?.isActive == true {
            membershipEntitlementResolved = true
            billingStatusMessage = nil
        }
    }

    private func refreshAuthSession(_ session: AuthSession) async -> AuthSessionRefreshOutcome {
        if let authRefreshTask {
            return await authRefreshTask.value
        }

        let refreshToken = session.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !refreshToken.isEmpty else { return .missingRefreshToken }

        let task = Task<AuthSessionRefreshOutcome, Never> {
            do {
                let tokenResponse = try await SupabaseAuthSessionRefreshService.shared.refreshSession(refreshToken: refreshToken)
                let refreshedSession = AuthSession(
                    provider: session.provider,
                    userID: tokenResponse.userID,
                    email: tokenResponse.email ?? session.email,
                    displayName: tokenResponse.displayName ?? session.displayName,
                    signedInAt: session.signedInAt,
                    accessToken: tokenResponse.accessToken,
                    refreshToken: tokenResponse.refreshToken ?? session.refreshToken
                )
                return .refreshed(refreshedSession)
            } catch {
                return Self.isPermanentAuthRefreshFailure(error) ? .invalidRefreshToken : .transientFailure
            }
        }
        authRefreshTask = task
        let refreshOutcome = await task.value
        authRefreshTask = nil
        return refreshOutcome
    }

    private func shouldRefreshAccessToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return true }
        guard let expiration = accessTokenExpirationDate(token) else { return true }
        return expiration.timeIntervalSinceNow <= 300
    }

    private func shouldBackOffTransientAuthRefresh() -> Bool {
        guard let lastTransientAuthRefreshFailureAt else { return false }
        return Date().timeIntervalSince(lastTransientAuthRefreshFailureAt) < 30
    }

    private func isAccessTokenUsable(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        guard let expiration = accessTokenExpirationDate(token) else { return false }
        return expiration.timeIntervalSinceNow > 15
    }

    nonisolated private static func isPermanentAuthRefreshFailure(_ error: Error) -> Bool {
        guard case SupabaseAuthSessionRefreshError.refreshFailed(let message) = error else {
            return false
        }

        let normalized = message.lowercased()
        return normalized.contains("invalid refresh token") ||
            normalized.contains("refresh token not found") ||
            normalized.contains("invalid_grant") ||
            normalized.contains("already used") ||
            normalized.contains("expired refresh token")
    }

    private func accessTokenExpirationDate(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - payload.count % 4) % 4
        if padding > 0 {
            payload.append(String(repeating: "=", count: padding))
        }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        let rawExp = object["exp"]
        let exp = (rawExp as? TimeInterval) ?? (rawExp as? NSNumber)?.doubleValue
        guard let exp else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    private func syncProfilePricingTierToEntitlement() {
        guard var profile else { return }
        let resolvedTier = effectivePricingTier
        guard profile.pricingTier != resolvedTier else { return }
        profile.pricingTier = resolvedTier
        self.profile = profile
        saveProfile()
    }

    private func resetMembershipStateIfNeeded(for nextUserID: String) {
        let normalizedNextUserID = nextUserID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCurrentUserID = (authSession?.userID ?? cachedLiveUserID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEntitlementUserID = membershipEntitlement?.userID
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let changedAccount = normalizedCurrentUserID.map {
            !$0.isEmpty && $0 != normalizedNextUserID
        } ?? false
        let mismatchedEntitlement = normalizedEntitlementUserID.map {
            !$0.isEmpty && $0 != normalizedNextUserID
        } ?? false
        guard changedAccount || mismatchedEntitlement else { return }

        membershipEntitlement = nil
        availableMembershipProducts = [:]
        billingStatusMessage = nil
        isBillingBusy = false
        membershipEntitlementResolved = false
        membershipEntitlementServerConfirmed = false
    }

    private func shouldApplyRuntimeEntitlement(_ runtimeEntitlement: AppUserEntitlement?) -> Bool {
        if runtimeEntitlement?.isActive == true {
            return true
        }
        // Runtime bootstrap is intentionally parallel with StoreKit refresh. A stale
        // server/bootstrap payload must not knock out a locally-confirmed active
        // subscription and send the user back to the paywall mid-launch.
        return membershipEntitlement?.isActive != true
    }

    private func shouldPreserveActiveEntitlementDuringRefresh(
        _ entitlement: AppUserEntitlement?,
        userID: String
    ) -> Bool {
        guard let entitlement,
              entitlement.userID == userID,
              entitlement.isActive,
              entitlement.effectiveTier != .free else {
            return false
        }
#if DEBUG && targetEnvironment(simulator)
        return OunjeLaunchFlags.usesSimulatorBillingBypass
#else
        return false
#endif
    }

    @discardableResult
    func generatePlan(
        options: PrepGenerationOptions = .standard,
        regenerationContext: PrepRegenerationContext? = nil,
        deferSlowArtifacts: Bool = false
    ) async -> MealPlan? {
        guard let profile, profile.isPlanningReady, !isGenerating else { return nil }
        let generationToken = UUID()
        activeGenerationToken = generationToken
        isGenerating = true
        isRefreshingPrepRecipes = true
        defer {
            isGenerating = false
            isRefreshingPrepRecipes = false
        }
        let previousPlan = latestPlan
        let savedRecipeIDs = await resolvedSavedRecipeIDs()
        let savedRecipeTitles = await resolvedSavedRecipeTitles()
        let generationSession = await freshUserDataSession()
        let generatedPlan = await planner.generatePlan(
            profile: profile,
            history: planHistory,
            savedRecipeIDs: savedRecipeIDs,
            recurringRecipes: recurringPrepRecipes.filter(\.isEnabled),
            savedRecipeTitles: savedRecipeTitles,
            options: options,
            regenerationContext: regenerationContext,
            userID: generationSession?.userID ?? authSession?.userID,
            accessToken: generationSession?.accessToken,
            includeRemoteQuotes: !deferSlowArtifacts
        )
        guard activeGenerationToken == generationToken, self.profile == profile else { return nil }
        let hydratedPlan = await planHydratedWithRecipeDetailsIfNeeded(
            generatedPlan,
            refreshProviders: !deferSlowArtifacts
        )
        let plan = planPreservingKnownPrepBatches(hydratedPlan, from: previousPlan)
        guard activeGenerationToken == generationToken, self.profile == profile else { return nil }
        // Never lock in an empty plan. For a brand-new user the candidate fetch can
        // transiently return nothing (e.g. a cold backend timing out on the first
        // post-onboarding call); caching that empty result left them stuck on
        // "No prep meals yet" with nothing to recover from. Keep any previous plan,
        // otherwise leave the plan unset so a retry can populate it.
        if plan.recipes.isEmpty {
            if let previousPlan {
                updateCurrentPlanCache(with: previousPlan)
            }
            return nil
        }
        updateCurrentPlanCache(with: plan, persistRemote: false)
        await persistAutomationGenerationCheckpoint(
            plan: plan,
            reason: regenerationContext?.focus.rawValue ?? options.focus.rawValue
        )
        await reconcileLatestPlanWithPrepOverrides()
        if deferSlowArtifacts {
            let generatedPlan = latestPlan?.id == plan.id ? latestPlan ?? plan : plan
            scheduleGeneratedPlanArtifactRefresh(planID: generatedPlan.id)
        } else {
            if let latestPlan, latestPlan.id == plan.id {
                _ = await persistLatestPlanRemotelyIfPossible(latestPlan)
            } else {
                _ = await persistLatestPlanRemotelyIfPossible(plan)
            }
            await emitMealPrepReadyNotification(plan: plan)
        }
        return latestPlan?.id == plan.id ? latestPlan : plan
    }

    /// Installs one editorially-defined preset used by the first-session guide.
    /// The local cache is updated before any network work so the plan appears
    /// immediately. Recipe selection has already happened in the versioned
    /// preset catalog; this method only derives the cart for those fixed recipes.
    @discardableResult
    func installFirstRunGuidePresetPlan(
        details: [RecipeDetailData],
        title: String?,
        planID: UUID
    ) -> MealPlan? {
        guard let profile, !details.isEmpty else { return nil }

        var seenRecipeIDs = Set<String>()
        let plannedRecipes = details
            .filter { seenRecipeIDs.insert($0.id).inserted }
            .map { detail in
                let recipe = importedRecipePlanModel(from: detail)
                return PlannedRecipe(
                    recipe: recipe,
                    servings: max(1, recipe.servings),
                    carriedFromPreviousPlan: false
                )
            }
        let presetPlan = planner.buildPlanCartOnly(
            profile: profile,
            recipes: plannedRecipes,
            history: planHistory
        )
        let resolvedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let starterBatch = PrepBatch(
            id: planID,
            name: resolvedTitle?.isEmpty == false ? resolvedTitle ?? "Starter" : "Starter",
            recipes: presetPlan.recipes,
            groceryItems: presetPlan.groceryItems,
            recurringRecipeIDs: presetPlan.recurringRecipeIDs,
            createdAt: .now
        )

        let installedPlan: MealPlan
        if var existingPlan = latestPlan, hasPersistablePrepContent(existingPlan) {
            var batches = existingPlan.batches ?? []
            batches.removeAll { $0.id == planID }
            batches.append(starterBatch)
            existingPlan.batches = batches
            existingPlan.activeBatchID = planID
            existingPlan.generatedAt = .now
            installedPlan = planMirroringPrimeBatch(existingPlan, preferredBatchID: planID)
        } else {
            var newPlan = presetPlan
            newPlan.id = planID
            newPlan.batches = [starterBatch]
            newPlan.activeBatchID = starterBatch.id
            installedPlan = newPlan
        }
        updateCurrentPlanCache(with: installedPlan, persistRemote: false)

        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            _ = await self.persistLatestPlanRemotelyIfPossible(installedPlan)
        }
        return installedPlan
    }

    private func planHydratedWithRecipeDetailsIfNeeded(_ plan: MealPlan, refreshProviders: Bool) async -> MealPlan {
        guard let profile, !plan.recipes.isEmpty else { return plan }

        let refreshedRecipes = await hydratedPlannedRecipesForCart(plan.recipes)
        guard refreshedRecipes != plan.recipes else { return plan }

        let recurringRecipeIDs = plan.recurringRecipeIDs ?? recurringPrepRecipes.filter(\.isEnabled).map(\.recipeID)
        if refreshProviders {
            return await planner.rebuildPlan(
                profile: profile,
                basePlan: plan,
                recipes: refreshedRecipes,
                history: planHistory,
                recurringRecipeIDs: recurringRecipeIDs
            )
        }

        return planner.rebuildPlanCartOnly(
            profile: profile,
            basePlan: plan,
            recipes: refreshedRecipes,
            history: planHistory,
            recurringRecipeIDs: recurringRecipeIDs
        )
    }

    private func hydratedPlannedRecipeForCart(
        recipe: Recipe,
        servings: Int,
        carriedFromPreviousPlan: Bool,
        accessToken: String? = nil
    ) async -> PlannedRecipe {
        let plannedRecipe = PlannedRecipe(
            recipe: recipe,
            servings: max(1, servings),
            carriedFromPreviousPlan: carriedFromPreviousPlan
        )
        return await hydratedPlannedRecipesForCart([plannedRecipe], accessToken: accessToken).first ?? plannedRecipe
    }

    private func hydratedPlannedRecipesForCart(_ recipes: [PlannedRecipe], accessToken: String? = nil) async -> [PlannedRecipe] {
        let token: String?
        if let accessToken {
            token = accessToken
        } else {
            token = await freshUserDataSession()?.accessToken
        }
        return await PlannedRecipeRefreshService.shared.refreshedPlannedRecipes(
            from: recipes,
            accessToken: token
        )
    }

    func startManualAutoshopRun(
        trigger: String = "prep_overlay",
        allowedMainShopItemKeys: Set<String>? = nil,
        quantityOverridesByMainShopKey: [String: Int] = [:]
    ) async {
        guard !isManualAutoshopRunning else { return }
        guard let session = await freshUserDataSession() else {
            manualAutoshopErrorMessage = "Sign in again before running Autoshop."
            return
        }
        guard latestPlan != nil else {
            manualAutoshopErrorMessage = "Generate a prep before running Autoshop."
            return
        }
        guard let profile else {
            manualAutoshopErrorMessage = "Refresh your profile before running Autoshop."
            return
        }
        if hasQueuedOrRunningInstacartActivity {
            manualAutoshopErrorMessage = "A cart run is already in progress."
            await loadLatestInstacartRun()
            await loadLatestGroceryOrder()
            return
        }

        isManualAutoshopRunning = true
        manualAutoshopErrorMessage = nil
        defer { isManualAutoshopRunning = false }

        if let latestPlanArtifactRefreshTask {
            await latestPlanArtifactRefreshTask.value
        }

        _ = await rebuildLatestPlanGroceriesIfNeeded(force: true)
        guard await refreshLatestPlanMainShopSnapshotIfNeeded(forceRebuild: true) else {
            manualAutoshopErrorMessage = "Main Shop is still syncing. Try again in a moment."
            return
        }

        guard var latestPlan,
              !latestPlan.groceryItems.isEmpty,
              latestPlan.mainShopSnapshot?.items.isEmpty == false
        else {
            manualAutoshopErrorMessage = "Autoshop needs a synced Instacart cart first."
            return
        }

        let canStartInstacartRun = latestPlan.bestQuote?.provider == .instacart
            || latestGroceryOrder?.normalizedProvider == "instacart"
            || isInstacartProviderConnected
        guard canStartInstacartRun else {
            manualAutoshopErrorMessage = "Connect Instacart first."
            return
        }
        latestPlan = planCappedForAutoshop(latestPlan)

        if let allowedMainShopItemKeys {
            latestPlan = filterPlanForManualAutoshopRun(
                latestPlan,
                allowedMainShopItemKeys: allowedMainShopItemKeys,
                quantityOverridesByMainShopKey: quantityOverridesByMainShopKey
            )
            guard latestPlan.mainShopSnapshot?.items.isEmpty == false else {
                manualAutoshopErrorMessage = "There are no visible shop items to send."
                return
            }
        }

        let cartSignature = automationCartSignature(for: latestPlan.groceryItems)
        let nextDelivery = profile.scheduledDeliveryDate()
        let deliveryAnchor = automationAnchorString(for: nextDelivery)

        do {
            let response = try await InstacartAutomationAPIService.shared.startRun(
                items: latestPlan.groceryItems,
                mealPlan: latestPlan,
                userID: session.userID,
                accessToken: session.accessToken,
                deliveryAddress: profile.deliveryAddress.isComplete == true ? profile.deliveryAddress : nil,
                manualIntent: true,
                trigger: trigger
            )
            automationState = updatedAutomationState {
                $0.autoshopEnabled = profile.isAutoshopOptedIn
                $0.autoshopLeadDays = profile.autoshopLeadDays
                $0.nextPrepAt = ISO8601DateFormatter().string(from: nextDelivery)
                $0.nextCartSyncAt = ISO8601DateFormatter().string(from: cartSetupWindowOpenDate(for: profile, nextDelivery: nextDelivery))
                $0.lastCartSyncTrigger = trigger
                $0.lastCartSyncForDeliveryAt = deliveryAnchor
                $0.lastCartSyncPlanID = latestPlan.id
                $0.lastCartSignature = cartSignature
                $0.lastInstacartRunID = response.runID
                $0.lastInstacartRunStatus = response.normalizedStatus
                $0.lastGeneratedReason = "manual_start:\(trigger)"
            }
            clearPendingCartSyncIntentIfMatched(
                planID: latestPlan.id,
                cartSignature: cartSignature,
                deliveryAnchor: deliveryAnchor
            )
            manualInstacartRerunQueuedAt = nil
            saveAutomationStateCache()
            persistAutomationStateIfPossible()
            await hydrateInstacartArtifacts(
                runID: response.runID,
                groceryOrderID: response.groceryOrderID,
                session: session
            )
            await emitLifecycleNotificationsIfNeeded(trigger: "manual_autoshop_started")
        } catch {
            manualAutoshopErrorMessage = error.localizedDescription
            automationState = updatedAutomationState {
                $0.autoshopEnabled = profile.isAutoshopOptedIn
                $0.autoshopLeadDays = profile.autoshopLeadDays
                $0.nextPrepAt = ISO8601DateFormatter().string(from: nextDelivery)
                $0.nextCartSyncAt = ISO8601DateFormatter().string(from: cartSetupWindowOpenDate(for: profile, nextDelivery: nextDelivery))
                $0.lastCartSyncTrigger = trigger
                $0.lastInstacartRunStatus = "failed"
                $0.lastGeneratedReason = "manual_start_failed:\(trigger)"
            }
            saveAutomationStateCache()
            persistAutomationStateIfPossible()
            await loadLatestInstacartRun()
            await loadLatestGroceryOrder()
        }
    }

    func rerunInstacartShopping(
        trigger: String = "manual_instacart_rerun",
        allowedMainShopItemKeys: Set<String>? = nil,
        quantityOverridesByMainShopKey: [String: Int] = [:]
    ) async {
        let effectiveAllowedMainShopItemKeys: Set<String>
        if let allowedMainShopItemKeys, !allowedMainShopItemKeys.isEmpty {
            effectiveAllowedMainShopItemKeys = allowedMainShopItemKeys
        } else {
            effectiveAllowedMainShopItemKeys = Set(
                latestPlan?.mainShopSnapshot?.items.flatMap { item in
                    mainShopKeys(for: item)
                }
                .filter { !$0.isEmpty } ?? []
            )
        }
        await startManualAutoshopRun(
            trigger: trigger,
            allowedMainShopItemKeys: effectiveAllowedMainShopItemKeys.isEmpty ? nil : effectiveAllowedMainShopItemKeys,
            quantityOverridesByMainShopKey: quantityOverridesByMainShopKey
        )
    }

    func requestInstacartShoppingRerun() async {
        manualInstacartRerunQueuedAt = nil
        await startManualAutoshopRun(trigger: "manual_instacart_rerun")
    }

    private func filterPlanForManualAutoshopRun(
        _ plan: MealPlan,
        allowedMainShopItemKeys: Set<String>,
        quantityOverridesByMainShopKey: [String: Int]
    ) -> MealPlan {
        let allowedKeys = Set(allowedMainShopItemKeys.map(Self.normalizedCartKey).filter { !$0.isEmpty })
        let normalizedOverrides = quantityOverridesByMainShopKey.reduce(into: [String: Int]()) { result, entry in
            let normalizedKey = Self.normalizedCartKey(entry.key)
            guard !normalizedKey.isEmpty else { return }
            result[normalizedKey] = max(1, entry.value)
        }
        guard !allowedKeys.isEmpty,
              var snapshot = plan.mainShopSnapshot else {
            return plan
        }

        let filteredItems = snapshot.items.compactMap { item -> MainShopSnapshotItem? in
            let keys = mainShopKeys(for: item)
            guard keys.contains(where: { allowedKeys.contains($0) }) else { return nil }
            guard let override = keys.compactMap({ normalizedOverrides[$0] }).first else {
                return item
            }
            var adjustedItem = item
            adjustedItem.quantityText = overriddenQuantityText(item.quantityText, count: override)
            return adjustedItem
        }
        snapshot.items = filteredItems

        var filteredPlan = plan
        filteredPlan.mainShopSnapshot = snapshot
        return filteredPlan
    }

    private func planCappedForAutoshop(_ plan: MealPlan, maxRecipes: Int = 10) -> MealPlan {
        guard plan.recipes.count > maxRecipes else { return plan }

        var cappedPlan = plan
        let cappedRecipes = Array(plan.recipes.prefix(maxRecipes))
        let allowedRecipeIDs = Set(cappedRecipes.map { Self.normalizedCartKey($0.recipe.id) })
        cappedPlan.recipes = cappedRecipes
        cappedPlan.groceryItems = plan.groceryItems.compactMap { item in
            guard !item.sourceIngredients.isEmpty else { return item }
            let filteredSources = item.sourceIngredients.filter {
                allowedRecipeIDs.contains(Self.normalizedCartKey($0.recipeID))
            }
            guard !filteredSources.isEmpty else { return nil }
            var copy = item
            copy.sourceIngredients = filteredSources
            return copy
        }

        if var snapshot = plan.mainShopSnapshot {
            snapshot.signature = MainShopSnapshotBuilder.signature(for: cappedPlan.groceryItems)
            snapshot.items = snapshot.items.filter { item in
                guard let sourceIngredients = item.sourceIngredients, !sourceIngredients.isEmpty else { return true }
                return sourceIngredients.contains {
                    allowedRecipeIDs.contains(Self.normalizedCartKey($0.recipeID))
                }
            }
            cappedPlan.mainShopSnapshot = snapshot
        }

        return cappedPlan
    }

    private func mainShopKeys(for item: MainShopSnapshotItem) -> [String] {
        Self.normalizedUnique([
            item.removalKey,
            item.canonicalKey,
            item.name,
            item.sourceEdgeIDs?.joined(separator: " "),
        ].compactMap { $0 })
    }

    private func overriddenQuantityText(_ quantityText: String, count: Int) -> String {
        let trimmed = quantityText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return count == 1 ? "1 item" : "\(count) items"
        }

        let pattern = #"^\s*\d+(?:\.\d+)?\s*(.*)$"#
        if let range = trimmed.range(of: pattern, options: .regularExpression) {
            let unit = trimmed[range]
                .replacingOccurrences(of: #"^\s*\d+(?:\.\d+)?\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return unit.isEmpty ? "\(count)" : "\(count) \(unit)"
        }

        return "\(count) \(trimmed)"
    }

    func updateLatestPlan(with recipe: Recipe, servings: Int, targetBatchID: UUID? = nil) async {
        guard let profile, profile.isPlanningReady else { return }

        let sanitizedServings = max(1, servings)
        let resolvedTargetBatchID = targetBatchID ?? activeBatch?.id
        let immediatePlannedRecipe = PlannedRecipe(
            recipe: recipe,
            servings: sanitizedServings,
            carriedFromPreviousPlan: false
        )
        let override = PrepRecipeOverride(recipe: recipe, servings: sanitizedServings, isIncludedInPrep: true)
        cachePrepRecipeOverride(override)

        if let resolvedTargetBatchID {
            assignRecipeToPrepBatch(immediatePlannedRecipe, batchID: resolvedTargetBatchID, profile: profile)
            if let latestPlan {
                _ = await persistLatestPlanRemotelyIfPossible(latestPlan)
            }
            await persistPrepRecipeOverrideIfPossible(override)
            await syncPrepMutationToAutomation(trigger: "prep_recipe_updated", forceCartSync: true)
            return
        }

        let updatedRecipes: [PlannedRecipe]
        let mutationSummary: String
        if let latestPlan {
            var recipes = latestPlan.recipes
            let hadRecipe = recipes.contains { $0.recipe.id == recipe.id }
            if let index = recipes.firstIndex(where: { $0.recipe.id == recipe.id }) {
                recipes[index].recipe = recipe
                recipes[index].servings = sanitizedServings
            } else {
                recipes.append(immediatePlannedRecipe)
            }
            updatedRecipes = recipes
            mutationSummary = hadRecipe
                ? "Updated \(recipe.title) in prep."
                : "Added \(recipe.title) to prep."
        } else {
            updatedRecipes = [immediatePlannedRecipe]
            mutationSummary = "Added \(recipe.title) to prep."
        }

        await applyImmediateLatestPlanRecipeMutation(
            profile: profile,
            recipes: updatedRecipes,
            basePlan: latestPlan,
            mutationSummary: mutationSummary
        )
        await persistPrepRecipeOverrideIfPossible(override)
        await syncPrepMutationToAutomation(trigger: "prep_recipe_updated", forceCartSync: true)
    }

    func ensureFreshPlanIfNeeded() async {
        guard hasResolvedInitialState, isOnboarded, let profile, profile.isPlanningReady else { return }
        guard !isHydratingRemoteState else { return }
        if let latestPlan, hasPersistablePrepContent(latestPlan) {
            return
        }
        // App entry must not infer "empty prep" means "generate a new prep".
        // Returning users can intentionally clear a prep; only onboarding
        // completion seeds the first Usual bracket automatically.
    }

    @discardableResult
    func regeneratePrepBatch(using options: PrepGenerationOptions = .standard) async -> Bool {
        guard profile?.isPlanningReady == true, !isGenerating else { return false }
        let originalPlan = latestPlan
        let originalOverrides = prepRecipeOverrides
        let originalRecipeIDs = originalPlan?.recipes.map { $0.recipe.id } ?? []
        let enabledRecurringRecipes = recurringPrepRecipes.filter(\.isEnabled)
        let recurringRecipeIDs = Set(enabledRecurringRecipes.map(\.recipeID))
        prepRecipeOverrides = []
        savePrepRecipeOverridesCache()

        let sessionForOverrideCleanup = await freshUserDataSession()

        for attempt in 0..<2 {
            let rerollNonce = UUID().uuidString
            let retryPrompt = attempt == 0
                ? options.userPrompt
                : [
                    options.userPrompt,
                    "Do not repeat the current non-recurring prep recipes."
                ]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")

            let regenerationContext = originalPlan.map {
                PrepRegenerationContext(
                    focus: options.focus,
                    targetRecipeCount: options.targetRecipeCount,
                    currentRecipes: $0.recipes.map(\.recipe),
                    userPrompt: retryPrompt,
                    rerollNonce: rerollNonce
                )
            }

            var rerollOptions = options
            rerollOptions.userPrompt = retryPrompt
            rerollOptions.rerollNonce = rerollNonce

            guard let generatedPlan = await generatePlan(
                options: rerollOptions,
                regenerationContext: regenerationContext,
                deferSlowArtifacts: true
            ) else {
                continue
            }
            let regeneratedActivePlan = generatedPlanByEnforcingRecurringAnchors(
                in: generatedPlan,
                targetRecipeCount: rerollOptions.targetRecipeCount ?? originalPlan?.recipes.count,
                recurringRecipes: enabledRecurringRecipes
            )
            let finalPlan = originalPlan.map {
                planByReplacingActiveBatch(in: $0, with: regeneratedActivePlan)
            } ?? regeneratedActivePlan
            if finalPlan != generatedPlan {
                updateCurrentPlanCache(with: finalPlan, persistRemote: false)
                scheduleGeneratedPlanArtifactRefresh(planID: finalPlan.id)
            }
            let expectedRecipeCount = max(
                enabledRecurringRecipes.count,
                rerollOptions.targetRecipeCount ?? originalPlan?.recipes.count ?? generatedPlan.recipes.count
            )
            guard finalPlan.recipes.count >= expectedRecipeCount else {
                latestPlanArtifactRefreshTask?.cancel()
                latestPlanArtifactRefreshTask = nil
                if let originalPlan {
                    updateCurrentPlanCache(with: originalPlan, persistRemote: false)
                }
                continue
            }

            if didMeaningfullyRegeneratePrep(
                from: originalRecipeIDs,
                to: finalPlan.recipes.map { $0.recipe.id },
                recurringRecipeIDs: recurringRecipeIDs
            ) {
                _ = await persistLatestPlanRemotelyIfPossible(finalPlan)
                deleteRemotePrepOverridesAfterSuccessfulRegeneration(session: sessionForOverrideCleanup)
                return true
            }
        }

        prepRecipeOverrides = originalOverrides
        savePrepRecipeOverridesCache()
        if let session = await freshUserDataSession() {
            for override in originalOverrides {
                try? await SupabasePrepRecipeOverridesService.shared.upsertPrepRecipeOverride(
                    userID: session.userID,
                    override: override,
                    accessToken: session.accessToken
                )
            }
        }

        if let originalPlan {
            updateCurrentPlanCache(with: originalPlan, persistRemote: false)
            _ = await persistLatestPlanRemotelyIfPossible(originalPlan)
        }

        return false
    }

    private func planByReplacingActiveBatch(in originalPlan: MealPlan, with activePlan: MealPlan) -> MealPlan {
        guard var batches = originalPlan.batches, !batches.isEmpty,
              let activeBatchID = resolvedPrimeBatchID(in: originalPlan),
              let activeIndex = batches.firstIndex(where: { $0.id == activeBatchID })
        else {
            return activePlan
        }

        batches[activeIndex].recipes = activePlan.recipes
        batches[activeIndex].groceryItems = activePlan.groceryItems
        batches[activeIndex].recurringRecipeIDs = activePlan.recurringRecipeIDs

        var plan = originalPlan
        plan.activeBatchID = activeBatchID
        plan.batches = batches
        plan.providerQuotes = activePlan.providerQuotes
        plan.mainShopSnapshot = activePlan.mainShopSnapshot
        plan.pipeline = activePlan.pipeline
        plan.generatedAt = Date()
        return planMirroringPrimeBatch(plan, preferredBatchID: activeBatchID)
    }

    private func planPreservingKnownPrepBatches(_ newPlan: MealPlan, from previousPlan: MealPlan?) -> MealPlan {
        guard let previousPlan,
              let knownPreviousBatches = previousPlan.batches,
              !knownPreviousBatches.isEmpty
        else {
            return newPlan
        }

        let deletedBatchIDs = deletedPrepBatchIDs
            .union(previousPlan.deletedBatchIDs ?? [])
            .union(newPlan.deletedBatchIDs ?? [])
        let previousBatches = knownPreviousBatches.filter { !deletedBatchIDs.contains($0.id) }
        guard !previousBatches.isEmpty,
              prepBatchStructureScore(for: previousPlan) > prepBatchStructureScore(for: newPlan)
        else {
            var plan = newPlan
            plan.deletedBatchIDs = Array(deletedBatchIDs).sorted { $0.uuidString < $1.uuidString }
            return plan
        }

        let previousActiveBatchID = resolvedPrimeBatchID(in: previousPlan)
        let activeBatchID = previousActiveBatchID.flatMap { candidate in
            previousBatches.contains(where: { $0.id == candidate }) ? candidate : nil
        } ?? previousBatches.first?.id
        guard let activeBatchID,
              let activeIndex = previousBatches.firstIndex(where: { $0.id == activeBatchID })
        else {
            var plan = newPlan
            plan.deletedBatchIDs = Array(deletedBatchIDs).sorted { $0.uuidString < $1.uuidString }
            return plan
        }

        let preservedBatches = previousBatches
            .enumerated()
            .filter { $0.offset != activeIndex }
            .map { entry -> PrepBatch in
                entry.element
            }
        let preservedRecipeIDs = Set(preservedBatches.flatMap(\.recipes).map(\.recipe.id))

        var activeBatch = previousBatches[activeIndex]
        activeBatch.recipes = newPlan.recipes.filter { !preservedRecipeIDs.contains($0.recipe.id) }
        activeBatch.groceryItems = newPlan.groceryItems.filter { item in
            item.sourceIngredients.isEmpty
                || !item.sourceIngredients.allSatisfy { preservedRecipeIDs.contains($0.recipeID) }
        }
        activeBatch.recurringRecipeIDs = newPlan.recurringRecipeIDs

        var plan = newPlan
        plan.activeBatchID = activeBatchID
        plan.deletedBatchIDs = Array(deletedBatchIDs).sorted { $0.uuidString < $1.uuidString }
        plan.batches = [activeBatch] + preservedBatches
        return planMirroringPrimeBatch(plan, preferredBatchID: activeBatchID)
    }

    private func deleteRemotePrepOverridesAfterSuccessfulRegeneration(session: AuthSession?) {
        guard let session else { return }
        let userID = session.userID
        let accessToken = session.accessToken
        Task.detached(priority: .utility) {
            try? await SupabasePrepRecipeOverridesService.shared.deleteAllPrepRecipeOverrides(
                userID: userID,
                accessToken: accessToken
            )
        }
    }

    private func generatedPlanByEnforcingRecurringAnchors(
        in plan: MealPlan,
        targetRecipeCount: Int?,
        recurringRecipes: [RecurringPrepRecipe]
    ) -> MealPlan {
        guard let profile else { return plan }
        let enabledRecurringRecipes = recurringRecipes.filter(\.isEnabled)
        guard !enabledRecurringRecipes.isEmpty else { return plan }

        let recurringRecipeIDs = enabledRecurringRecipes.map(\.recipeID)
        let recurringRecipeIDSet = Set(recurringRecipeIDs)
        let recurringPlannedRecipes = enabledRecurringRecipes.map { recurringRecipe in
            if let existing = plan.recipes.first(where: { $0.recipe.id == recurringRecipe.recipeID }) {
                return existing
            }

            return PlannedRecipe(
                recipe: recurringRecipe.recipe,
                servings: max(1, recurringRecipe.recipe.servings),
                carriedFromPreviousPlan: false
            )
        }

        let nonRecurringRecipes = plan.recipes.filter { !recurringRecipeIDSet.contains($0.recipe.id) }
        let resolvedTargetCount = max(
            recurringPlannedRecipes.count,
            targetRecipeCount ?? plan.recipes.count
        )
        let remainingSlots = max(0, resolvedTargetCount - recurringPlannedRecipes.count)
        let repairedRecipes = recurringPlannedRecipes + Array(nonRecurringRecipes.prefix(remainingSlots))

        let currentRecipeIDs = plan.recipes.map { $0.recipe.id }
        let repairedRecipeIDs = repairedRecipes.map { $0.recipe.id }
        guard currentRecipeIDs != repairedRecipeIDs || (plan.recurringRecipeIDs ?? []) != recurringRecipeIDs else {
            return plan
        }

        return planner.rebuildPlanCartOnly(
            profile: profile,
            basePlan: plan,
            recipes: repairedRecipes,
            history: planHistory,
            recurringRecipeIDs: recurringRecipeIDs
        )
    }

    private func scheduleGeneratedPlanArtifactRefresh(planID: UUID) {
        latestPlanArtifactRefreshTask?.cancel()
        latestPlanArtifactRefreshTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            guard let plan = self.latestPlan, plan.id == planID else { return }

            let hydratedPlan = await self.planHydratedWithRecipeDetailsIfNeeded(plan, refreshProviders: false)
            if !Task.isCancelled, hydratedPlan != plan {
                guard self.latestPlan?.id == planID else { return }
                self.updateCurrentPlanCache(with: hydratedPlan, persistRemote: false)
            }

            _ = await self.persistLatestPlanRemotelyIfPossible(hydratedPlan)

            if !Task.isCancelled, let refreshedPlan = self.latestPlan, refreshedPlan.id == planID {
                _ = await self.persistLatestPlanRemotelyIfPossible(refreshedPlan)
                await self.emitMealPrepReadyNotification(plan: refreshedPlan)
            }

            self.latestPlanArtifactRefreshTask = nil
        }
    }

    private func didMeaningfullyRegeneratePrep(from oldRecipeIDs: [String], to newRecipeIDs: [String], recurringRecipeIDs: Set<String>) -> Bool {
        guard !newRecipeIDs.isEmpty else { return false }
        guard !oldRecipeIDs.isEmpty else { return true }

        let oldNonRecurring = Set(oldRecipeIDs).subtracting(recurringRecipeIDs)
        let newNonRecurring = Set(newRecipeIDs).subtracting(recurringRecipeIDs)
        guard !oldNonRecurring.isEmpty else {
            return Set(oldRecipeIDs) != Set(newRecipeIDs)
        }

        return oldNonRecurring != newNonRecurring
    }

    func refreshLatestPlanGrocerySourcesIfNeeded() async -> Bool {
        guard let latestPlan, let profile, !isGenerating else { return false }
        guard !latestPlan.recipes.isEmpty, !latestPlan.groceryItems.isEmpty else { return false }

        guard let refreshFingerprint = grocerySourceRefreshFingerprint(for: latestPlan) else {
            lastGrocerySourceRefreshFingerprint = nil
            return false
        }
        guard lastGrocerySourceRefreshFingerprint != refreshFingerprint else { return false }
        lastGrocerySourceRefreshFingerprint = refreshFingerprint

        let generationToken = UUID()
        activeGenerationToken = generationToken
        isGenerating = true
        defer { isGenerating = false }

        let refreshedPlan = await planner.rebuildPlan(
            profile: profile,
            basePlan: latestPlan,
            recipes: latestPlan.recipes,
            history: planHistory
        )

        guard activeGenerationToken == generationToken, self.profile == profile else { return false }
        guard refreshedPlan != latestPlan else { return false }
        updateCurrentPlanCache(with: refreshedPlan, persistRemote: false)
        _ = await persistLatestPlanRemotelyIfPossible(refreshedPlan)
        if grocerySourceRefreshFingerprint(for: refreshedPlan) == nil {
            lastGrocerySourceRefreshFingerprint = nil
        }
        return true
    }

    private func notifyFounderOnboardingComplete(session: AuthSession) {
        let userID = session.userID
        let accessToken = session.accessToken
        Task.detached(priority: .utility) {
            guard let url = URL(string: "\(BackendEndpoint.primaryBaseURL)/v1/account/onboarding-complete") else { return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(userID, forHTTPHeaderField: "X-User-ID")
            if let accessToken, !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            }
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    private func finalizeCompletedOnboarding(
        with profile: UserProfile,
        lastStep: Int,
        persistCompletedState: Bool
    ) async {
        // Persist the completed profile first — the server must have the latest state
        // before we fire the plan generation (which uses the profile on the backend).
        if let session = await freshUserDataSession() {
            if persistCompletedState {
                _ = await persistCompletedOnboardingState(
                    profile: profile,
                    lastStep: lastStep,
                    session: session
                )
            }
            // Ping the backend so the founder gets a Slack notification for the new
            // signup. Fire-and-forget — the endpoint is idempotent, so it never
            // double-pings, and onboarding must never block on it.
            notifyFounderOnboardingComplete(session: session)
        }

        // The first-run guide owns creation of the preset Starter plan. Onboarding
        // must not race it by generating a separate plan in the background.
        async let membershipRefresh: Void = refreshMembershipEntitlement(trigger: "post-onboarding")
        await membershipRefresh

        // Load all prep / automation / tracking state in one parallel wave.
        if let session = await freshUserDataSession() {
            async let cyclesLoad = loadMealPrepCycles(userID: session.userID, accessToken: session.accessToken)
            async let completedLoad: Void = loadCompletedMealPrepCycles(userID: session.userID, accessToken: session.accessToken)
            async let overridesLoad: Void = loadPrepRecipeOverrides(userID: session.userID, accessToken: session.accessToken)
            async let recurringLoad: Void = loadRecurringPrepRecipes(userID: session.userID, accessToken: session.accessToken)
            async let automationLoad: Void = loadAutomationState(userID: session.userID, accessToken: session.accessToken)
            async let instacartLoad: Void = loadLatestInstacartRun()
            async let groceryLoad: Void = loadLatestGroceryOrder()
            _ = await cyclesLoad
            await completedLoad
            await overridesLoad
            await recurringLoad
            await automationLoad
            await instacartLoad
            await groceryLoad
        } else {
            async let instacartLoad: Void = loadLatestInstacartRun()
            async let groceryLoad: Void = loadLatestGroceryOrder()
            await instacartLoad
            await groceryLoad
        }
    }

    private func persistCompletedOnboardingState(
        profile: UserProfile,
        lastStep: Int,
        session: AuthSession
    ) async -> Bool {
        for attempt in 1...2 {
            do {
                try await SupabaseProfileStateService.shared.upsertProfile(
                    userID: session.userID,
                    email: session.email,
                    displayName: profile.trimmedPreferredName ?? session.displayName,
                    authProvider: session.provider,
                    onboarded: true,
                    lastOnboardingStep: lastStep,
                    profile: profile,
                    accessToken: session.accessToken
                )
                clearPendingOnboardingCompletion(for: session.userID)
                return true
            } catch {
                guard attempt == 1 else {
                    print("[onboarding] failed to persist completed profile:", error.localizedDescription)
                    return false
                }
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
        }
        return false
    }

    func removeRecipeFromLatestPlan(recipeID: String) async {
        guard let profile, let latestPlan, !isGenerating else { return }
        guard let removedRecipe = latestPlan.recipes.first(where: { $0.recipe.id == recipeID }) else { return }

        let override = PrepRecipeOverride(
            recipe: removedRecipe.recipe,
            servings: removedRecipe.servings,
            isIncludedInPrep: false
        )
        cachePrepRecipeOverride(override)

        let remainingRecipes = latestPlan.recipes.filter { $0.recipe.id != recipeID }
        await applyImmediateLatestPlanRecipeMutation(
            profile: profile,
            recipes: remainingRecipes,
            basePlan: latestPlan,
            mutationSummary: "Removed \(removedRecipe.recipe.title) from prep."
        )
        await persistPrepRecipeOverrideIfPossible(override)
        await syncPrepMutationToAutomation(trigger: "prep_recipe_removed", forceCartSync: true)
    }

    func removeRecipe(recipeID: String, fromPrepBatch batchID: UUID) async {
        guard let profile,
              var plan = latestPlan,
              var batches = plan.batches,
              let targetIndex = batches.firstIndex(where: { $0.id == batchID }),
              let removedRecipe = batches[targetIndex].recipes.first(where: { $0.recipe.id == recipeID })
        else { return }

        batches[targetIndex].recipes.removeAll { $0.recipe.id == recipeID }
        let rebuiltTargetPlan = planner.rebuildPlanCartOnly(
            profile: profile,
            basePlan: plan,
            recipes: batches[targetIndex].recipes,
            history: planHistory,
            recurringRecipeIDs: batches[targetIndex].recurringRecipeIDs ?? resolvedRecurringRecipeIDs(for: plan)
        )
        batches[targetIndex].recipes = rebuiltTargetPlan.recipes
        batches[targetIndex].groceryItems = rebuiltTargetPlan.groceryItems
        batches[targetIndex].recurringRecipeIDs = rebuiltTargetPlan.recurringRecipeIDs

        let override = PrepRecipeOverride(
            recipe: removedRecipe.recipe,
            servings: removedRecipe.servings,
            isIncludedInPrep: false
        )
        cachePrepRecipeOverride(override)

        plan.batches = batches
        plan.generatedAt = Date()
        lastLocalPrepMutationAt = .now
        let primeBatchID = resolvedPrimeBatchID(in: plan)
        let updatedPlan = planMirroringPrimeBatch(plan, preferredBatchID: primeBatchID)
        updateCurrentPlanCache(
            with: updatedPlan,
            persistRemote: false,
            allowBatchContraction: true
        )

        _ = await persistLatestPlanRemotelyIfPossible(updatedPlan)
        await persistPrepRecipeOverrideIfPossible(override)
        if primeBatchID == batchID {
            await syncPrepMutationToAutomation(trigger: "prep_recipe_removed", forceCartSync: true)
        }
    }

    func reorderLatestPlanRecipes(recipeIDs orderedRecipeIDs: [String]) async {
        guard let latestPlan, !isGenerating else { return }
        guard orderedRecipeIDs.count == latestPlan.recipes.count else { return }

        let lookup = Dictionary(uniqueKeysWithValues: latestPlan.recipes.map { ($0.recipe.id, $0) })
        let orderedSet = Set(orderedRecipeIDs)
        let reorderedRecipes = orderedRecipeIDs.compactMap { lookup[$0] }
        guard reorderedRecipes.count == latestPlan.recipes.count, orderedSet.count == latestPlan.recipes.count else {
            return
        }

        guard reorderedRecipes != latestPlan.recipes else { return }

        var updatedPlan = latestPlan
        updatedPlan.recipes = reorderedRecipes
        updateCurrentPlanCache(with: updatedPlan)
    }

    func updateLatestPlanMainShopSnapshot(
        _ snapshot: MainShopSnapshot,
        for planID: UUID,
        persistRemote: Bool = false
    ) {
        guard var latestPlan, latestPlan.id == planID else { return }
        guard latestPlan.mainShopSnapshot != snapshot else { return }
        latestPlan.mainShopSnapshot = snapshot
        updateCurrentPlanCache(with: latestPlan, persistRemote: persistRemote)
    }

    func resetAll() {
        shareImportAuthorizationRefreshTask?.cancel()
        shareImportAuthorizationRefreshTask = nil
        let previousUserID = resolvedLiveUserID ?? authSession?.userID ?? cachedLiveUserID
        authStateRevision += 1
        authSessionNeedsReauthentication = false
        activeGenerationToken = UUID()
        authSession = nil
        cachedLiveUserID = nil
        isOnboarded = false
        profile = nil
        latestPlan = nil
        planHistory = []
        deletedPrepBatchIDs = []
        completedMealPrepCycles = []
        recurringPrepRecipes = []
        automationState = nil
        latestInstacartRun = nil
        latestBlockingInstacartRun = nil
        latestGroceryOrder = nil
        membershipEntitlement = nil
        availableMembershipProducts = [:]
        isBillingBusy = false
        billingStatusMessage = nil
        isGenerating = false
        isRefreshingPrepRecipes = false
        isManualAutoshopRunning = false
        manualAutoshopErrorMessage = nil
        isDeactivatingAccount = false
        pendingCartSyncIntent = nil
        prepRecipeOverrides = []
        remoteMealPrepCycleLoadState = .notRequested
        hiddenMainShopItemKeys = []
        hiddenMainShopPlanID = nil
        UserDefaults.standard.removeObject(forKey: authSessionKey)
        sharedDefaults?.removeObject(forKey: authSessionKey)
        sharedDefaults?.removeObject(forKey: sharedAuthSessionKey)
        UserDefaults.standard.removeObject(forKey: liveUserIDKey)
        sharedDefaults?.removeObject(forKey: liveUserIDKey)
        removePersistedProviderConnectionState(for: previousUserID)
        sharedDefaults?.synchronize()
        deleteAuthSessionFromKeychain()
        UserDefaults.standard.removeObject(forKey: onboardedKey)
        UserDefaults.standard.removeObject(forKey: profileKey)
        UserDefaults.standard.removeObject(forKey: onboardingStepKey)
        UserDefaults.standard.removeObject(forKey: cachedEntryRouteKey)
        UserDefaults.standard.removeObject(forKey: automationStateStorageKey(for: activeHistoryUserID))
        UserDefaults.standard.removeObject(forKey: pendingCartSyncIntentStorageKey(for: activeHistoryUserID))
        UserDefaults.standard.removeObject(forKey: prepRecipeOverridesStorageKey(for: activeHistoryUserID))
        UserDefaults.standard.removeObject(forKey: recurringPrepRecipesStorageKey(for: activeHistoryUserID))
        UserDefaults.standard.removeObject(forKey: Self.googleDevUserIDKey)
        UserDefaults.standard.removeObject(forKey: Self.googleDevEmailKey)
        lastOnboardingStep = 0
        hasResolvedInitialState = true
        isHydratingRemoteState = false
        isCompletingOnboarding = false
        activeHistoryUserID = nil
        isRunningAutomationPass = false
        cachedAuthenticatedEntryRoute = nil
        hasPersistedOnboardingState = false
        bootstrapDidConfirmOnboardingState = false
        membershipEntitlementResolved = false
        membershipEntitlementServerConfirmed = false
    }

    func signOutToWelcome() {
        resetAll()
    }

    func deactivateAccount() async throws {
        guard !isDeactivatingAccount else { return }
        guard let session = await freshUserDataSession() else {
            throw OunjeAccountServiceError.requestFailed("Sign in again before deleting your account.")
        }

        isDeactivatingAccount = true
        defer { isDeactivatingAccount = false }

        try await OunjeAccountService.shared.deactivateAccount(
            userID: session.userID,
            accessToken: session.accessToken
        )
        resetAll()
    }

    private func loadState() {
        let decoder = JSONDecoder()

        if let decodedAuth = loadBestPersistedAuthSession() {
            if shouldDiscardLocalOnlyAuthSession(decodedAuth) {
                clearPersistedAuthIdentity()
            } else {
                authSession = decodedAuth
                saveAuthSession(decodedAuth)
            }
        }

        cachedLiveUserID = loadLiveUserID()
        let resolvedUserID = authSession?.userID ?? cachedLiveUserID

        hasPersistedOnboardingState = UserDefaults.standard.object(forKey: onboardedKey) != nil
        let persistedOnboardingState = UserDefaults.standard.bool(forKey: onboardedKey)
        isOnboarded = shouldForceOnboardingIncomplete ? false : persistedOnboardingState
        lastOnboardingStep = shouldForceOnboardingIncomplete ? 0 : UserDefaults.standard.integer(forKey: onboardingStepKey)
        if let rawRoute = UserDefaults.standard.string(forKey: cachedEntryRouteKey) {
            cachedAuthenticatedEntryRoute = CachedAuthenticatedEntryRoute(rawValue: rawRoute)
        }

        if let profileData = UserDefaults.standard.data(forKey: profileKey),
           let decodedProfile = try? decoder.decode(UserProfile.self, from: profileData) {
            profile = decodedProfile
            RecipeTypographyPreferenceStore.persistFromProfile(decodedProfile)
        }

        loadHistory(for: resolvedUserID)
        loadPendingCartSyncIntentCache(for: resolvedUserID)
        loadPrepRecipeOverridesCache(for: resolvedUserID)
        loadRecurringPrepRecipesCache(for: resolvedUserID)
        loadPersistedProviderConnectionState(for: resolvedUserID)

        if shouldPurgePersistedPlan(planHistory) {
            planHistory = usablePersistedPlans(from: planHistory)
            latestPlan = planHistory.first
            saveHistory()
        }

        loadCompletedMealPrepCycleCache(for: resolvedUserID)
        loadAutomationStateCache(for: resolvedUserID)

        hasResolvedInitialState = authSession == nil
    }

    private func isPlaceholderStarterProfile(_ profile: UserProfile?) -> Bool {
        profile == .starter
    }

    private func shouldDiscardLocalOnlyAuthSession(_ session: AuthSession) -> Bool {
        isLocalOnlyAuthSession(session) && !OunjeLaunchFlags.allowsLocalOnlyAuthFallback
    }

    private func isLocalOnlyAuthSession(_ session: AuthSession) -> Bool {
        let accessToken = session.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let refreshToken = session.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return accessToken.isEmpty && refreshToken.isEmpty
    }

    private func clearPersistedAuthIdentity() {
        shareImportAuthorizationRefreshTask?.cancel()
        shareImportAuthorizationRefreshTask = nil
        authSessionNeedsReauthentication = false
        authSession = nil
        cachedLiveUserID = nil
        UserDefaults.standard.removeObject(forKey: authSessionKey)
        sharedDefaults?.removeObject(forKey: authSessionKey)
        sharedDefaults?.removeObject(forKey: sharedAuthSessionKey)
        UserDefaults.standard.removeObject(forKey: liveUserIDKey)
        sharedDefaults?.removeObject(forKey: liveUserIDKey)
        sharedDefaults?.synchronize()
        deleteAuthSessionFromKeychain()
    }

    private func updateCurrentPlanCache(
        with inputPlan: MealPlan,
        persistRemote: Bool = true,
        allowBatchContraction: Bool = false
    ) {
        let batchSafePlan = planPreservingLocalBatchesIfNeeded(
            inputPlan,
            allowBatchContraction: allowBatchContraction
        )
        let plan = planMirroringPrimeBatch(batchSafePlan)
        let previousPlanID = latestPlan?.id
        let previousRecipeSignature = latestPlan?.recipes.map(\.recipe.id).joined(separator: "|") ?? ""
        let nextRecipeSignature = plan.recipes.map(\.recipe.id).joined(separator: "|")
        let previousBatchSignature = prepBatchSignature(for: latestPlan)
        let nextBatchSignature = prepBatchSignature(for: plan)
        if grocerySourceRefreshFingerprint(for: latestPlan) != grocerySourceRefreshFingerprint(for: plan) {
            lastGrocerySourceRefreshFingerprint = nil
        }
        activeBatchID = plan.activeBatchID
        latestPlan = plan
        if previousPlanID != plan.id || previousRecipeSignature != nextRecipeSignature || previousBatchSignature != nextBatchSignature {
            latestPlanRevision += 1
        }
        loadHiddenMainShopItems(for: plan.id)
        planHistory.removeAll { $0.id == plan.id }
        planHistory.insert(plan, at: 0)
        if planHistory.count > 12 {
            planHistory = Array(planHistory.prefix(12))
        }
        saveHistory()

        guard persistRemote else { return }
        persistMealPrepCycleIfPossible(plan)
    }

    private func planPreservingLocalBatchesIfNeeded(
        _ inputPlan: MealPlan,
        allowBatchContraction: Bool
    ) -> MealPlan {
        guard !allowBatchContraction,
              let localPlan = latestPlan,
              localPlan.id == inputPlan.id,
              let localBatches = localPlan.batches,
              !localBatches.isEmpty
        else {
            return inputPlan
        }

        let incomingBatches = inputPlan.batches ?? []
        guard incomingBatches.count < localBatches.count else {
            return inputPlan
        }

        var plan = inputPlan
        plan.batches = localBatches
        if let incomingActiveBatchID = inputPlan.activeBatchID,
           localBatches.contains(where: { $0.id == incomingActiveBatchID }) {
            plan.activeBatchID = incomingActiveBatchID
        } else if let localActiveBatchID = localPlan.activeBatchID,
                  localBatches.contains(where: { $0.id == localActiveBatchID }) {
            plan.activeBatchID = localActiveBatchID
        } else {
            plan.activeBatchID = localBatches.first?.id
        }
        return plan
    }

    private func planMirroringPrimeBatch(_ inputPlan: MealPlan, preferredBatchID: UUID? = nil) -> MealPlan {
        var plan = inputPlan
        guard let batches = plan.batches, !batches.isEmpty else {
            plan.activeBatchID = nil
            return plan
        }

        let resolvedBatchID = resolvedPrimeBatchID(in: plan, preferredBatchID: preferredBatchID)
        guard let resolvedBatchID,
              let batch = batches.first(where: { $0.id == resolvedBatchID })
        else {
            plan.activeBatchID = nil
            return plan
        }

        plan.activeBatchID = resolvedBatchID
        plan.recipes = batch.recipes
        plan.groceryItems = batch.groceryItems
        plan.recurringRecipeIDs = batch.recurringRecipeIDs
        return plan
    }

    private func resolvedPrimeBatchID(in plan: MealPlan, preferredBatchID: UUID? = nil) -> UUID? {
        guard let batches = plan.batches, !batches.isEmpty else { return nil }
        if let preferredBatchID, batches.contains(where: { $0.id == preferredBatchID }) {
            return preferredBatchID
        }
        if let planActiveBatchID = plan.activeBatchID,
           batches.contains(where: { $0.id == planActiveBatchID }) {
            return planActiveBatchID
        }
        if let activeBatchID, batches.contains(where: { $0.id == activeBatchID }) {
            return activeBatchID
        }
        return batches.first?.id
    }

    private func prepBatchSignature(for plan: MealPlan?) -> String {
        (plan?.batches ?? []).map { batch in
            [
                batch.id.uuidString,
                batch.name,
                batch.recipes.map(\.recipe.id).joined(separator: ",")
            ].joined(separator: ":")
        }
        .joined(separator: "|")
    }

    private func prepBatchStructureScore(for plan: MealPlan?) -> Int {
        let batches = plan?.batches ?? []
        let nonPrimaryRecipeCount = batches.dropFirst().reduce(0) { total, batch in
            total + batch.recipes.count
        }
        return batches.count * 1_000 + nonPrimaryRecipeCount
    }

    private func resolvedRecurringRecipeIDs(for plan: MealPlan?) -> [String] {
        recurringPrepRecipes.filter(\.isEnabled).map(\.recipeID)
    }

    private func applyImmediateLatestPlanRecipeMutation(
        profile: UserProfile,
        recipes: [PlannedRecipe],
        basePlan: MealPlan?,
        mutationSummary: String
    ) async {
        let recurringRecipeIDs = resolvedRecurringRecipeIDs(for: basePlan)
        let immediatePlan: MealPlan
        if let basePlan {
            immediatePlan = planner.rebuildPlanCartOnly(
                profile: profile,
                basePlan: basePlan,
                recipes: recipes,
                history: planHistory,
                recurringRecipeIDs: recurringRecipeIDs
            )
        } else {
            immediatePlan = planner.buildPlanCartOnly(
                profile: profile,
                recipes: recipes,
                history: planHistory,
                recurringRecipeIDs: recurringRecipeIDs
            )
        }

        var visiblePlan = immediatePlan
        visiblePlan.pipeline.append(
            PipelineDecision(
                stage: .composeGroceries,
                summary: mutationSummary
            )
        )
        updateCurrentPlanCache(with: visiblePlan)

        let hydratedRecipes = await hydratedPlannedRecipesForCart(recipes)
        guard hydratedRecipes != recipes else {
            _ = await persistLatestPlanRemotelyIfPossible(visiblePlan)
            return
        }

        let hydratedPlan: MealPlan
        if let basePlan {
            hydratedPlan = planner.rebuildPlanCartOnly(
                profile: profile,
                basePlan: basePlan,
                recipes: hydratedRecipes,
                history: planHistory,
                recurringRecipeIDs: recurringRecipeIDs
            )
        } else {
            hydratedPlan = planner.buildPlanCartOnly(
                profile: profile,
                recipes: hydratedRecipes,
                history: planHistory,
                recurringRecipeIDs: recurringRecipeIDs
            )
        }

        var refreshedPlan = hydratedPlan
        refreshedPlan.pipeline.append(
            PipelineDecision(
                stage: .composeGroceries,
                summary: mutationSummary
            )
        )

        updateCurrentPlanCache(with: refreshedPlan)
        _ = await persistLatestPlanRemotelyIfPossible(refreshedPlan)
    }

    private func latestPlanNeedsGroceryRebuild(_ plan: MealPlan) -> Bool {
        guard !plan.recipes.isEmpty else { return false }
        guard !plan.groceryItems.isEmpty else { return true }

        return !planner.hasCompleteGrocerySourceCoverage(
            recipes: plan.recipes,
            groceries: plan.groceryItems
        )
    }

    @discardableResult
    private func rebuildLatestPlanGroceriesIfNeeded(force: Bool = false) async -> Bool {
        guard let latestPlan,
              let profile,
              profile.isPlanningReady,
              !isGenerating
        else {
            return false
        }

        guard force || latestPlanNeedsGroceryRebuild(latestPlan) else {
            return false
        }

        let generationToken = UUID()
        activeGenerationToken = generationToken
        isGenerating = true
        defer { isGenerating = false }

        let refreshedRecipes = await hydratedPlannedRecipesForCart(latestPlan.recipes)
        let recurringRecipeIDs = recurringPrepRecipes.filter(\.isEnabled).map(\.recipeID)
        let rebuiltPlan = planner.rebuildPlanCartOnly(
            profile: profile,
            basePlan: latestPlan,
            recipes: refreshedRecipes,
            history: planHistory,
            recurringRecipeIDs: recurringRecipeIDs
        )

        guard activeGenerationToken == generationToken, self.profile == profile else { return false }
        guard rebuiltPlan != latestPlan else { return false }
        updateCurrentPlanCache(with: rebuiltPlan, persistRemote: false)
        _ = await persistLatestPlanRemotelyIfPossible(rebuiltPlan)
        return true
    }

    private func scheduleLatestPlanArtifactRefresh(
        profile: UserProfile,
        basePlan: MealPlan,
        recipes: [PlannedRecipe],
        recurringRecipeIDs: [String]
    ) {
        let planID = basePlan.id
        latestPlanArtifactRefreshTask?.cancel()
        latestPlanArtifactRefreshTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let refreshedRecipes = await self.hydratedPlannedRecipesForCart(recipes)

            let refreshedPlan = await self.planner.rebuildPlan(
                profile: profile,
                basePlan: basePlan,
                recipes: refreshedRecipes,
                history: self.planHistory,
                recurringRecipeIDs: recurringRecipeIDs
            )

            guard !Task.isCancelled else { return }
            guard let currentPlan = self.latestPlan, currentPlan.id == planID else { return }
            guard currentPlan.recipes == recipes || currentPlan.recipes == refreshedRecipes else { return }
            guard (currentPlan.recurringRecipeIDs ?? []).sorted() == recurringRecipeIDs.sorted() else { return }

            self.updateCurrentPlanCache(with: refreshedPlan)
            _ = await self.persistLatestPlanRemotelyIfPossible(refreshedPlan)
            self.latestPlanArtifactRefreshTask = nil
        }
    }

    private func cachePrepRecipeOverride(_ override: PrepRecipeOverride) {
        guard !override.recipe.isLegacySeedRecipe else { return }

        if let index = prepRecipeOverrides.firstIndex(where: { $0.recipe.id == override.recipe.id }) {
            prepRecipeOverrides[index] = override
        } else {
            prepRecipeOverrides.append(override)
        }
        savePrepRecipeOverridesCache()
    }

    private func prepRecipeOverrideLookup() -> [String: PrepRecipeOverride] {
        Dictionary(uniqueKeysWithValues: prepRecipeOverrides.map { ($0.recipe.id, $0) })
    }

    private func resolvedSavedRecipeIDs() async -> Set<String> {
        guard let session = await freshUserDataSession() else { return [] }
        let ids = await SupabaseSavedRecipesService.shared.resolvedSavedRecipeIDs(
            userID: session.userID,
            accessToken: session.accessToken
        )
        return Set(ids)
    }

    private func resolvedSavedRecipeTitles() async -> [String] {
        guard let session = await freshUserDataSession() else { return [] }
        return (try? await SupabaseSavedRecipesService.shared.fetchSavedRecipeTitles(
            userID: session.userID,
            accessToken: session.accessToken
        )) ?? []
    }

    func isRecurringPrepRecipe(recipeID: String) -> Bool {
        recurringPrepRecipes.first(where: { $0.recipeID == recipeID })?.isEnabled == true
    }

    func isRecurringPrepRecipeToggleInFlight(recipeID: String) -> Bool {
        recurringPrepToggleRecipeIDs.contains(recipeID)
    }

    // MARK: - Batch management

    /// The currently selected batch, or nil for legacy single-batch plans.
    var activeBatch: PrepBatch? {
        guard let batches = latestPlan?.batches, !batches.isEmpty else { return nil }
        return batches.first(where: { $0.id == activeBatchID }) ?? batches.first
    }

    /// Recipes to display in the Prep carousel — active batch's recipes for
    /// multi-batch plans, or the full plan recipes for legacy plans.
    var prepDisplayRecipes: [PlannedRecipe] {
        activeBatch?.recipes ?? latestPlan?.recipes ?? []
    }

    var prepBatchCount: Int {
        guard let latestPlan else { return 0 }
        let batches = latestPlan.batches ?? []
        if !batches.isEmpty {
            return batches.count
        }
        return latestPlan.recipes.isEmpty ? 0 : 1
    }

    var canAddPrepBatch: Bool {
        prepBatchCount < Self.maxPrepBatchCount
    }

    /// Creates a new named batch on the latest plan and selects it.
    @discardableResult
    func addPrepBatch(name: String? = nil) -> UUID? {
        let now = Date()
        var plan: MealPlan
        if let latestPlan {
            plan = latestPlan
        } else {
            let cadence = profile?.cadence ?? .weekly
            plan = MealPlan(
                id: UUID(),
                generatedAt: now,
                periodStart: now,
                periodEnd: now.adding(days: cadence.dayInterval),
                cadence: cadence,
                recipes: [],
                groceryItems: [],
                providerQuotes: [],
                pipeline: [],
                batches: []
            )
        }
        var currentBatches = plan.batches ?? []
        if currentBatches.isEmpty, !plan.recipes.isEmpty {
            // Migrate existing `recipes` into an intent-based default on first named-prep creation.
            let seedBatch = PrepBatch(
                name: "Usual",
                recipes: plan.recipes,
                groceryItems: plan.groceryItems,
                recurringRecipeIDs: plan.recurringRecipeIDs
            )
            currentBatches = [seedBatch]
        }
        guard currentBatches.count < Self.maxPrepBatchCount else { return nil }
        let newIndex = currentBatches.count + 1
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if let trimmedName, !trimmedName.isEmpty {
            resolvedName = trimmedName
        } else {
            resolvedName = "New Plan \(newIndex)"
        }
        let newBatch = PrepBatch(name: resolvedName)
        currentBatches.append(newBatch)
        plan.batches = currentBatches
        plan.activeBatchID = newBatch.id
        plan.generatedAt = Date()
        let submittedPlan = planMirroringPrimeBatch(plan, preferredBatchID: newBatch.id)
        lastLocalPrepMutationAt = .now
        updateCurrentPlanCache(with: submittedPlan, persistRemote: false)
        let submittedBatchSignature = prepBatchSignature(for: submittedPlan)
        let submittedRecipeSignature = submittedPlan.recipes.map(\.recipe.id).joined(separator: "|")

        Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let session = await self.freshUserDataSession()
            guard let session else {
                _ = await self.persistLatestPlanRemotelyIfPossible(submittedPlan)
                return
            }

            do {
                let response = try await PrepBatchAPIService.shared.createBatch(
                    name: resolvedName,
                    clientBatchID: newBatch.id,
                    plan: submittedPlan,
                    userID: session.userID,
                    accessToken: session.accessToken
                )
                await MainActor.run {
                    guard self.latestPlan?.id == submittedPlan.id else { return }
                    let currentBatchSignature = self.prepBatchSignature(for: self.latestPlan)
                    let currentRecipeSignature = self.latestPlan?.recipes.map(\.recipe.id).joined(separator: "|") ?? ""
                    if currentBatchSignature != submittedBatchSignature || currentRecipeSignature != submittedRecipeSignature {
                        _ = self.setPrimePrepBatch(batchID: response.activeBatchID ?? newBatch.id, persistRemote: false)
                        return
                    }
                    guard self.prepBatchMutationResponsePreservesLocalBatches(
                        response.plan,
                        submittedPlan: submittedPlan,
                        requiredBatchID: newBatch.id
                    ) else {
                        _ = self.setPrimePrepBatch(batchID: response.activeBatchID ?? newBatch.id, persistRemote: false)
                        Task(priority: .utility) { [weak self] in
                            guard let self, let latestPlan = self.latestPlan else { return }
                            _ = await self.persistLatestPlanRemotelyIfPossible(latestPlan)
                        }
                        return
                    }
                    self.updateCurrentPlanCache(with: response.plan, persistRemote: false)
                    _ = self.setPrimePrepBatch(batchID: response.activeBatchID ?? newBatch.id, persistRemote: false)
                }
            } catch {
                print("[MealPlanningAppStore] Remote prep batch creation failed; falling back to meal_prep_cycles upsert: \(error.localizedDescription)")
                _ = await self.persistLatestPlanRemotelyIfPossible(submittedPlan)
            }
        }

        return newBatch.id
    }

    private func prepBatchMutationResponsePreservesLocalBatches(
        _ responsePlan: MealPlan,
        submittedPlan: MealPlan,
        requiredBatchID: UUID
    ) -> Bool {
        let submittedBatches = submittedPlan.batches ?? []
        guard !submittedBatches.isEmpty else { return true }
        let responseBatches = responsePlan.batches ?? []
        guard responseBatches.count >= submittedBatches.count else { return false }
        let responseBatchIDs = Set(responseBatches.map(\.id))
        guard responseBatchIDs.contains(requiredBatchID) else { return false }
        return submittedBatches.allSatisfy { responseBatchIDs.contains($0.id) }
    }

    @discardableResult
    func setPrimePrepBatch(batchID: UUID, persistRemote: Bool = true) -> Bool {
        guard let latestPlan,
              latestPlan.batches?.contains(where: { $0.id == batchID }) == true
        else { return false }

        let previousBatchID = activeBatchID
        let previousCartSignature = automationCartSignature(for: latestPlan.groceryItems)
        lastLocalPrepMutationAt = .now
        var sourcePlan = latestPlan
        sourcePlan.generatedAt = Date()
        let plan = planMirroringPrimeBatch(sourcePlan, preferredBatchID: batchID)
        updateCurrentPlanCache(with: plan, persistRemote: persistRemote)
        clearPendingCartSyncIntentIfCurrentPlanChanged()
        if persistRemote,
           previousBatchID != batchID || previousCartSignature != automationCartSignature(for: plan.groceryItems) {
            Task { [weak self] in
                await self?.syncPrimePrepSelectionToCart()
            }
        }
        return true
    }

    private func syncPrimePrepSelectionToCart() async {
        await syncPrepMutationToAutomation(trigger: "prime_prep_changed", forceCartSync: true)
        await enqueueCartSyncForLatestPlan(trigger: "prime_prep_changed", resetSyncedState: true)
        await processQueuedInstacartRerunIfNeeded()
    }

    private func assignRecipeToPrepBatch(_ plannedRecipe: PlannedRecipe, batchID: UUID, profile: UserProfile) {
        guard var plan = latestPlan else { return }
        var batches = plan.batches ?? []
        if batches.isEmpty {
            batches = [
                PrepBatch(
                    name: "Usual",
                    recipes: plan.recipes,
                    groceryItems: plan.groceryItems,
                    recurringRecipeIDs: plan.recurringRecipeIDs
                )
            ]
        }
        guard let targetIndex = batches.firstIndex(where: { $0.id == batchID }) else { return }

        for index in batches.indices {
            batches[index].recipes.removeAll { $0.recipe.id == plannedRecipe.recipe.id }
        }
        batches[targetIndex].recipes.append(plannedRecipe)
        let rebuiltTargetPlan = planner.rebuildPlanCartOnly(
            profile: profile,
            basePlan: plan,
            recipes: batches[targetIndex].recipes,
            history: planHistory,
            recurringRecipeIDs: batches[targetIndex].recurringRecipeIDs ?? resolvedRecurringRecipeIDs(for: plan)
        )
        batches[targetIndex].recipes = rebuiltTargetPlan.recipes
        batches[targetIndex].groceryItems = rebuiltTargetPlan.groceryItems
        batches[targetIndex].recurringRecipeIDs = rebuiltTargetPlan.recurringRecipeIDs
        plan.batches = batches
        plan.activeBatchID = batchID
        plan.providerQuotes = rebuiltTargetPlan.providerQuotes
        plan.mainShopSnapshot = rebuiltTargetPlan.mainShopSnapshot
        plan.pipeline = rebuiltTargetPlan.pipeline
        plan.generatedAt = Date()
        lastLocalPrepMutationAt = .now
        updateCurrentPlanCache(with: plan, persistRemote: true, allowBatchContraction: true)
    }

    /// Renames a plan batch. Legacy single-plan data is migrated in place to a
    /// named batch so every current plan can use the same naming surface.
    func renamePrepBatch(id: UUID, to name: String) {
        guard var plan = latestPlan else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var batches = plan.batches ?? []

        if let idx = batches.firstIndex(where: { $0.id == id }) {
            batches[idx].name = trimmedName.isEmpty ? "Plan \(idx + 1)" : trimmedName
        } else if batches.isEmpty, plan.id == id {
            batches = [
                PrepBatch(
                    id: id,
                    name: trimmedName.isEmpty ? "Usual" : trimmedName,
                    recipes: plan.recipes,
                    groceryItems: plan.groceryItems,
                    recurringRecipeIDs: plan.recurringRecipeIDs
                )
            ]
            plan.activeBatchID = id
        } else {
            return
        }

        plan.batches = batches
        plan.generatedAt = Date()
        lastLocalPrepMutationAt = .now
        updateCurrentPlanCache(with: plan, persistRemote: true)
    }

    /// Deletes a batch while keeping batch-mode canonical once it has been enabled.
    func deletePrepBatch(id: UUID) {
        guard var plan = latestPlan,
              var batches = plan.batches,
              batches.contains(where: { $0.id == id })
        else { return }
        batches.removeAll { $0.id == id }
        deletedPrepBatchIDs.insert(id)
        saveDeletedPrepBatchIDs()
        plan.deletedBatchIDs = Array(
            Set((plan.deletedBatchIDs ?? []) + Array(deletedPrepBatchIDs))
        ).sorted { $0.uuidString < $1.uuidString }
        lastLocalPrepMutationAt = .now

        if batches.isEmpty {
            let deletedPlanID = plan.id
            latestPlan = nil
            activeBatchID = nil
            planHistory.removeAll { $0.id == deletedPlanID }
            latestPlanRevision += 1
            saveHistory()

            Task(priority: .userInitiated) { [weak self] in
                guard let self, let session = await self.freshUserDataSession() else { return }
                do {
                    try await SupabaseMealPrepCycleService.shared.deleteMealPrepCycle(
                        userID: session.userID,
                        planID: deletedPlanID,
                        accessToken: session.accessToken
                    )
                } catch {
                    print("[MealPlanningAppStore] Failed to delete meal prep cycle \(deletedPlanID): \(error.localizedDescription)")
                }
            }
        } else {
            plan.batches = batches
            if activeBatchID == id {
                plan.activeBatchID = batches.first?.id
            } else {
                plan.activeBatchID = activeBatchID
            }
            plan.generatedAt = Date()
            let contractedPlan = planMirroringPrimeBatch(plan, preferredBatchID: plan.activeBatchID)
            updateCurrentPlanCache(
                with: contractedPlan,
                persistRemote: false,
                allowBatchContraction: true
            )

            Task(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                _ = await self.persistLatestPlanRemotelyIfPossible(contractedPlan)
            }
        }
    }

    func toggleRecurringPrepRecipe(_ recipe: Recipe) async -> Bool {
        guard !recurringPrepToggleRecipeIDs.contains(recipe.id) else { return true }
        guard let fallbackSession = await freshUserDataSession() else { return false }

        recurringPrepToggleRecipeIDs.insert(recipe.id)
        defer { recurringPrepToggleRecipeIDs.remove(recipe.id) }

        let now = ISO8601DateFormatter().string(from: .now)
        let previousRecipes = recurringPrepRecipes

        if let existingIndex = recurringPrepRecipes.firstIndex(where: { $0.recipeID == recipe.id }) {
            var existing = recurringPrepRecipes[existingIndex]
            existing.isEnabled.toggle()
            existing.updatedAt = now
            recurringPrepRecipes[existingIndex] = existing
            recurringPrepRecipes = recurringPrepRecipes.sorted { $0.sortDate > $1.sortDate }
            saveRecurringPrepRecipesCache()

            do {
                guard let session = await freshUserDataSession() else {
                    throw URLError(.userAuthenticationRequired)
                }
                try await SupabaseRecurringPrepRecipesService.shared.upsertRecurringPrepRecipe(
                    existing,
                    accessToken: session.accessToken
                )
            } catch {
                recurringPrepRecipes = previousRecipes
                saveRecurringPrepRecipesCache()
                print("[MealPlanningAppStore] Failed to save recurring prep toggle for \(recipe.id): \(error)")
                return false
            }
        } else {
            let recurring = RecurringPrepRecipe(
                userID: fallbackSession.userID,
                recipeID: recipe.id,
                recipe: recipe,
                isEnabled: true,
                createdAt: now,
                updatedAt: now
            )
            recurringPrepRecipes.insert(recurring, at: 0)
            recurringPrepRecipes = recurringPrepRecipes.sorted { $0.sortDate > $1.sortDate }
            saveRecurringPrepRecipesCache()

            do {
                guard let session = await freshUserDataSession() else {
                    throw URLError(.userAuthenticationRequired)
                }
                try await SupabaseRecurringPrepRecipesService.shared.upsertRecurringPrepRecipe(
                    recurring,
                    accessToken: session.accessToken
                )
            } catch {
                recurringPrepRecipes = previousRecipes
                saveRecurringPrepRecipesCache()
                print("[MealPlanningAppStore] Failed to save recurring prep recipe for \(recipe.id): \(error)")
                return false
            }
        }

        return true
    }

    private func applyPrepOverridesIfNeeded(to plan: MealPlan) async -> MealPlan {
        guard let profile, !prepRecipeOverrides.isEmpty else { return plan }

        let overrideLookup = prepRecipeOverrideLookup()
        if var batches = plan.batches, !batches.isEmpty {
            var seenRecipeIDs = Set<String>()
            let activeBatchID = resolvedPrimeBatchID(in: plan) ?? batches.first?.id
            var changed = false

            for index in batches.indices {
                var updatedRecipes: [PlannedRecipe] = []
                for plannedRecipe in batches[index].recipes {
                    let recipeID = plannedRecipe.recipe.id
                    if let override = overrideLookup[recipeID] {
                        guard override.isIncludedInPrep, !override.recipe.isLegacySeedRecipe else {
                            changed = true
                            continue
                        }
                        let updated = PlannedRecipe(
                            recipe: override.recipe,
                            servings: override.servings,
                            carriedFromPreviousPlan: plannedRecipe.carriedFromPreviousPlan
                        )
                        updatedRecipes.append(updated)
                        seenRecipeIDs.insert(updated.recipe.id)
                        if updated != plannedRecipe {
                            changed = true
                        }
                    } else {
                        updatedRecipes.append(plannedRecipe)
                        seenRecipeIDs.insert(recipeID)
                    }
                }
                if updatedRecipes != batches[index].recipes {
                    changed = true
                }
                batches[index].recipes = updatedRecipes
            }

            if let activeBatchID,
               let activeIndex = batches.firstIndex(where: { $0.id == activeBatchID }) {
                for override in prepRecipeOverrides
                    where override.isIncludedInPrep
                        && !override.recipe.isLegacySeedRecipe
                        && !seenRecipeIDs.contains(override.recipe.id) {
                    batches[activeIndex].recipes.append(
                        PlannedRecipe(
                            recipe: override.recipe,
                            servings: override.servings,
                            carriedFromPreviousPlan: false
                        )
                    )
                    seenRecipeIDs.insert(override.recipe.id)
                    changed = true
                }
            }

            guard changed else { return plan }

            var rebuiltBatches = batches
            for index in rebuiltBatches.indices {
                let hydratedRecipes = await hydratedPlannedRecipesForCart(rebuiltBatches[index].recipes)
                let rebuiltPlan = planner.rebuildPlanCartOnly(
                    profile: profile,
                    basePlan: plan,
                    recipes: hydratedRecipes,
                    history: planHistory,
                    recurringRecipeIDs: rebuiltBatches[index].recurringRecipeIDs ?? resolvedRecurringRecipeIDs(for: plan)
                )
                rebuiltBatches[index].recipes = rebuiltPlan.recipes
                rebuiltBatches[index].groceryItems = rebuiltPlan.groceryItems
                rebuiltBatches[index].recurringRecipeIDs = rebuiltPlan.recurringRecipeIDs
            }

            var nextPlan = plan
            nextPlan.batches = rebuiltBatches
            nextPlan.activeBatchID = activeBatchID
            nextPlan.generatedAt = Date()
            return planMirroringPrimeBatch(nextPlan, preferredBatchID: activeBatchID)
        }

        var updatedRecipes: [PlannedRecipe] = []
        var seenRecipeIDs = Set<String>()

        for plannedRecipe in plan.recipes {
            let recipeID = plannedRecipe.recipe.id
            guard let override = overrideLookup[recipeID] else {
                updatedRecipes.append(plannedRecipe)
                continue
            }

            seenRecipeIDs.insert(recipeID)
            guard override.isIncludedInPrep, !override.recipe.isLegacySeedRecipe else { continue }
            updatedRecipes.append(
                PlannedRecipe(
                    recipe: override.recipe,
                    servings: override.servings,
                    carriedFromPreviousPlan: plannedRecipe.carriedFromPreviousPlan
                )
            )
        }

        for override in prepRecipeOverrides
            where override.isIncludedInPrep
                && !override.recipe.isLegacySeedRecipe
                && !seenRecipeIDs.contains(override.recipe.id) {
            updatedRecipes.append(
                PlannedRecipe(
                    recipe: override.recipe,
                    servings: override.servings,
                    carriedFromPreviousPlan: false
                )
            )
        }

        let hydratedRecipes = await hydratedPlannedRecipesForCart(updatedRecipes)
        guard hydratedRecipes != plan.recipes else { return plan }
        return await planner.rebuildPlan(
            profile: profile,
            basePlan: plan,
            recipes: hydratedRecipes,
            history: planHistory
        )
    }

    private func reconcileLatestPlanWithPrepOverrides() async {
        guard let latestPlan else { return }
        let wasRefreshingPrepRecipes = isRefreshingPrepRecipes
        if !wasRefreshingPrepRecipes {
            isRefreshingPrepRecipes = true
        }
        defer {
            if !wasRefreshingPrepRecipes {
                isRefreshingPrepRecipes = false
            }
        }
        let reconciledPlan = await applyPrepOverridesIfNeeded(to: latestPlan)
        guard reconciledPlan != latestPlan else { return }
        updateCurrentPlanCache(with: reconciledPlan, persistRemote: false)
        _ = await persistLatestPlanRemotelyIfPossible(reconciledPlan)
    }

    func refreshLatestPlanMainShopSnapshotIfNeeded(forceRebuild: Bool = false) async -> Bool {
        guard let latestPlan else { return false }
        guard !latestPlan.recipes.isEmpty, !latestPlan.groceryItems.isEmpty else { return false }

        let signature = MainShopSnapshotBuilder.signature(for: latestPlan.groceryItems)
        if !forceRebuild,
           let snapshot = latestPlan.mainShopSnapshot,
           snapshot.signature == signature,
           snapshot.items.allSatisfy({ $0.sectionKindRawValue != nil }) {
            return false
        }

        isRefreshingMainShopSnapshot = true
        defer { isRefreshingMainShopSnapshot = false }

        do {
            let session = await freshUserDataSession()
            let snapshot = try await MainShopSnapshotBuilder.buildSnapshot(
                for: latestPlan,
                profile: profile,
                refreshToken: forceRebuild ? UUID().uuidString : nil,
                accessToken: session?.accessToken
            )
            guard let currentPlan = self.latestPlan, currentPlan.id == latestPlan.id else { return false }
            updateLatestPlanMainShopSnapshot(snapshot, for: currentPlan.id)
            return true
        } catch {
            return false
        }
    }

    private func loadPrepRecipeOverrides(userID: String, accessToken: String?) async {
        guard !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            prepRecipeOverrides = []
            return
        }

        do {
            let fetched = try await SupabasePrepRecipeOverridesService.shared.fetchPrepRecipeOverrides(
                userID: userID,
                accessToken: accessToken
            )
            let legacySeedOverrides = fetched.filter { $0.recipe.isLegacySeedRecipe }
            prepRecipeOverrides = fetched.filter { !$0.recipe.isLegacySeedRecipe }
            savePrepRecipeOverridesCache()

            if !legacySeedOverrides.isEmpty {
                Task(priority: .utility) {
                    for seedOverride in legacySeedOverrides {
                        var disabled = seedOverride
                        disabled.isIncludedInPrep = false
                        try? await SupabasePrepRecipeOverridesService.shared.upsertPrepRecipeOverride(
                            userID: userID,
                            override: disabled,
                            accessToken: accessToken
                        )
                    }
                }
            }
        } catch {
            // Keep the local cache if remote sync fails.
        }
    }

    @discardableResult
    private func loadMealPrepCycles(userID: String, accessToken: String?) async -> RemoteMealPrepCycleLoadState {
        guard !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            remoteMealPrepCycleLoadState = .unavailable
            return .unavailable
        }

        do {
            let fetched = try await SupabaseMealPrepCycleService.shared.fetchMealPrepCycles(
                userID: userID,
                accessToken: accessToken
            )
            let remoteDeletedBatchIDs = Set(fetched.flatMap { $0.deletedBatchIDs ?? [] })
            if !remoteDeletedBatchIDs.isSubset(of: deletedPrepBatchIDs) {
                deletedPrepBatchIDs.formUnion(remoteDeletedBatchIDs)
                saveDeletedPrepBatchIDs()
            }
            let fetchedWithoutDeletedBatches = fetched.compactMap(planApplyingDeletedPrepBatches)
            var usableFetched = usablePersistedPlans(from: fetchedWithoutDeletedBatches)
            guard !usableFetched.isEmpty else {
                remoteMealPrepCycleLoadState = .empty
                return .empty
            }

            let remoteLatestBeforeBatchRepair = usableFetched.first
            usableFetched = plansPreservingRichestKnownBatches(usableFetched)
            let localLatestPlan = latestPlan
            let remoteLatestPlan = usableFetched.first
            let preferredLatestPlan: MealPlan? = {
                guard let localLatestPlan, hasPersistablePrepContent(localLatestPlan) else {
                    return remoteLatestPlan
                }
                guard let remoteLatestPlan else {
                    return localLatestPlan
                }
                return shouldKeepLocalLatestPlan(localLatestPlan, overRemote: remoteLatestPlan)
                    ? localLatestPlan
                    : remoteLatestPlan
            }()
            let shouldRepairRemoteLatestPlan =
                (remoteLatestBeforeBatchRepair != nil
                    && remoteLatestPlan != nil
                    && remoteLatestBeforeBatchRepair != remoteLatestPlan)
                || (localLatestPlan != nil
                    && remoteLatestPlan != nil
                    && preferredLatestPlan == localLatestPlan
                    && preferredLatestPlan != remoteLatestPlan)

            if let preferredLatestPlan {
                let mergedHistory = mergedMealPrepHistory(
                    preferredLatestPlan: preferredLatestPlan,
                    remotePlans: usableFetched,
                    localPlans: planHistory
                )
                if latestPlan != preferredLatestPlan {
                    updateCurrentPlanCache(with: preferredLatestPlan, persistRemote: false)
                }
                if planHistory != mergedHistory {
                    planHistory = mergedHistory
                }
            } else {
                if latestPlan != remoteLatestPlan {
                    latestPlan = remoteLatestPlan
                }
                if planHistory != usableFetched {
                    planHistory = usableFetched
                }
            }
            saveHistory()
            if shouldRepairRemoteLatestPlan, let preferredLatestPlan {
                Task(priority: .utility) { [weak self] in
                    _ = await self?.persistLatestPlanRemotelyIfPossible(preferredLatestPlan)
                }
            }
            let loadedState: RemoteMealPrepCycleLoadState = .loaded(usableFetched.count)
            remoteMealPrepCycleLoadState = loadedState
            return loadedState
        } catch {
            // Keep the local cache if remote sync fails.
            remoteMealPrepCycleLoadState = .unavailable
            return .unavailable
        }
    }

    private func hasRecentLocalPrepMutation(within interval: TimeInterval = 90) -> Bool {
        guard let lastLocalPrepMutationAt else { return false }
        return Date().timeIntervalSince(lastLocalPrepMutationAt) < interval
    }

    private func shouldKeepLocalLatestPlan(_ localPlan: MealPlan, overRemote remotePlan: MealPlan) -> Bool {
        let localMutationIsFresh = hasRecentLocalPrepMutation()
        guard localPlan.id != remotePlan.id else {
            let localBatches = localPlan.batches ?? []
            let remoteBatches = remotePlan.batches ?? []
            guard !localBatches.isEmpty else { return false }
            let localLooksNewer = localPlan.generatedAt > remotePlan.generatedAt
            guard localMutationIsFresh || localLooksNewer else { return false }
            if remoteBatches.isEmpty || localBatches.count > remoteBatches.count {
                return true
            }
            return localBatches.count == remoteBatches.count
                && prepBatchSignature(for: localPlan) != prepBatchSignature(for: remotePlan)
                && (localMutationIsFresh || localPlan.generatedAt >= remotePlan.generatedAt)
        }
        return localMutationIsFresh && localPlan.generatedAt >= remotePlan.generatedAt
    }

    private func mergedMealPrepHistory(
        preferredLatestPlan: MealPlan,
        remotePlans: [MealPlan],
        localPlans: [MealPlan]
    ) -> [MealPlan] {
        var seenPlanIDs = Set<UUID>()
        var remaining: [MealPlan] = []

        func appendIfNeeded(_ plan: MealPlan) {
            guard hasPersistablePrepContent(plan), !seenPlanIDs.contains(plan.id) else { return }
            seenPlanIDs.insert(plan.id)
            if plan.id != preferredLatestPlan.id {
                remaining.append(plan)
            }
        }

        appendIfNeeded(preferredLatestPlan)
        remotePlans.forEach(appendIfNeeded)
        localPlans.forEach(appendIfNeeded)

        return [preferredLatestPlan]
            + remaining
                .sorted { lhs, rhs in
                    if lhs.generatedAt == rhs.generatedAt {
                        return lhs.id.uuidString < rhs.id.uuidString
                    }
                    return lhs.generatedAt > rhs.generatedAt
                }
                .prefix(11)
    }

    private func repairRemotePrepStateIfNeeded(session: AuthSession, remotePlanLoadState: RemoteMealPrepCycleLoadState) async {
        guard remotePlanLoadState.confirmsNoUsablePrep else { return }
        guard let localPlan = latestPlan, hasPersistablePrepContent(localPlan) else { return }

        if latestPlanNeedsGroceryRebuild(localPlan) {
            _ = await rebuildLatestPlanGroceriesIfNeeded(force: true)
        }

        guard let repairedPlan = latestPlan, hasPersistablePrepContent(repairedPlan) else { return }

        do {
            try await SupabaseMealPrepCycleService.shared.upsertMealPrepCycle(
                userID: session.userID,
                plan: repairedPlan,
                accessToken: session.accessToken
            )
            _ = await loadMealPrepCycles(userID: session.userID, accessToken: session.accessToken)
        } catch {
            print("[MealPlanningAppStore] Failed to repair remote prep state for user \(session.userID): \(error.localizedDescription)")
        }
    }

    private func repairRemoteCartStateIfNeeded(session: AuthSession) async {
        guard latestPlan?.recipes.isEmpty == false else { return }
        // Skip immediately when the session is stale — the upsert would fail anyway
        // and this function runs in a background task that gets cancelled on every
        // auth-state revision, flooding the log with "cancelled" noise otherwise.
        guard !authSessionNeedsReauthentication else { return }

        if let plan = latestPlan, latestPlanNeedsGroceryRebuild(plan) {
            _ = await rebuildLatestPlanGroceriesIfNeeded(force: true)
        }
        guard let plan = latestPlan else { return }
        guard !plan.recipes.isEmpty, !plan.groceryItems.isEmpty else { return }

        do {
            try await SupabaseMealPrepCycleService.shared.upsertMealPrepCycle(
                userID: session.userID,
                plan: plan,
                accessToken: session.accessToken
            )
        } catch is CancellationError {
            // Task was cancelled due to an auth-state revision — this is expected
            // during sign-in and does not need to be logged as a failure.
        } catch {
            print("[MealPlanningAppStore] Failed to repair remote cart state for user \(session.userID): \(error.localizedDescription)")
        }
    }

    private func loadCompletedMealPrepCycles(userID: String, accessToken: String?) async {
        guard !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        do {
            let fetched = try await SupabaseMealPrepCycleCompletionService.shared.fetchCompletedMealPrepCycles(
                userID: userID,
                accessToken: accessToken
            )
            let nextCompletedCycles = fetched.sorted { $0.sortDate > $1.sortDate }
            if completedMealPrepCycles != nextCompletedCycles {
                completedMealPrepCycles = nextCompletedCycles
                saveCompletedMealPrepCycleCache()
            }
        } catch {
            // Keep the local cache if remote sync fails.
        }
    }

    private func loadRecurringPrepRecipes(userID: String, accessToken: String?) async {
        guard !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            recurringPrepRecipes = []
            return
        }

        do {
            let fetched = try await SupabaseRecurringPrepRecipesService.shared.fetchRecurringPrepRecipes(
                userID: userID,
                accessToken: accessToken
            )
            recurringPrepRecipes = fetched.sorted { $0.sortDate > $1.sortDate }
            saveRecurringPrepRecipesCache()
        } catch {
            // Keep the local cache if remote sync fails.
        }
    }

    private func loadAutomationState(userID: String, accessToken: String?) async {
        guard !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            automationState = nil
            return
        }

        do {
            automationState = try await SupabaseMealPrepAutomationStateService.shared.fetchAutomationState(
                userID: userID,
                accessToken: accessToken
            )
            saveAutomationStateCache()
        } catch {
            // Keep local cache if remote sync fails.
        }
    }

    private func loadLatestInstacartRun(force: Bool = false) async {
        if !force,
           let lastInstacartRunLoadAt,
           Date().timeIntervalSince(lastInstacartRunLoadAt) < 10 {
            return
        }
        lastInstacartRunLoadAt = Date()

        guard let session = await freshUserDataSession() else {
            latestInstacartRun = nil
            latestBlockingInstacartRun = nil
            return
        }

        do {
            let normalizedCurrentPlanID = latestPlan?.id.uuidString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let selectedRun = try await InstacartRunLogAPIService.shared.fetchCurrentRunSummary(
                userID: session.userID,
                accessToken: session.accessToken,
                mealPlanID: normalizedCurrentPlanID.isEmpty ? nil : normalizedCurrentPlanID
            )
            let isRetryActive: (InstacartRunLogSummary) -> Bool = { run in
                let retryState = run.normalizedRetryState
                return retryState == "queued" || retryState == "running"
            }
            let activeRun = selectedRun.flatMap { run -> InstacartRunLogSummary? in
                let status = run.normalizedStatusKind
                return (status == "running" || status == "queued" || isRetryActive(run) || status == "partial") ? run : nil
            }
            latestBlockingInstacartRun = activeRun
            latestInstacartRun = selectedRun
            if selectedRun?.linkedGroceryOrderID != latestGroceryOrder?.id {
                lastGroceryOrderLoadAt = nil
            }
            if let latestPlan, let profile {
                let currentSignature = automationCartSignature(for: latestPlan.groceryItems)
                let deliveryAnchor = automationAnchorString(for: profile.scheduledDeliveryDate())
                if pendingCartSyncIntent?.planID == latestPlan.id,
                   pendingCartSyncIntent?.cartSignature == currentSignature,
                   pendingCartSyncIntent?.deliveryAnchor == deliveryAnchor,
                   automationState?.lastCartSyncPlanID == latestPlan.id,
                   automationState?.lastCartSignature == currentSignature,
                   automationState?.lastCartSyncForDeliveryAt == deliveryAnchor {
                    pendingCartSyncIntent = nil
                    savePendingCartSyncIntentCache()
                }
            }
            if let latestPlan,
               let profile,
               pendingCartSyncIntent?.planID == latestPlan.id,
               pendingCartSyncIntent?.cartSignature == automationCartSignature(for: latestPlan.groceryItems),
               pendingCartSyncIntent?.deliveryAnchor == automationAnchorString(for: profile.scheduledDeliveryDate()),
               let selectedRun,
               selectedRun.normalizedStatusKind != "running",
               selectedRun.normalizedStatusKind != "queued",
               !["queued", "running"].contains(selectedRun.normalizedRetryState) {
                latestInstacartRun = nil
            }
            await clearStaleQueuedInstacartRerunIfNeeded(trigger: "run_load")
        } catch {
            latestInstacartRun = nil
            latestBlockingInstacartRun = nil
        }
    }

    private func hydrateInstacartArtifacts(
        runID: String?,
        groceryOrderID: UUID?,
        session: AuthSession
    ) async {
        let trimmedRunID = runID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !trimmedRunID.isEmpty,
           let summary = try? await InstacartRunLogAPIService.shared.fetchRunSummary(
                runID: trimmedRunID,
                userID: session.userID,
                accessToken: session.accessToken
           ) {
            if isCurrentPlanRun(summary) {
                latestInstacartRun = summary
            } else if summary.normalizedStatusKind == "running" || ["queued", "running"].contains(summary.normalizedRetryState) {
                latestBlockingInstacartRun = summary
            }
            NotificationCenter.default.post(name: .instacartRunSummaryDidUpdate, object: summary)
        } else {
            await loadLatestInstacartRun(force: true)
        }

        if let groceryOrderID,
           let order = try? await GroceryOrderAPIService.shared.fetchOrder(
                orderID: groceryOrderID,
                userID: session.userID,
                accessToken: session.accessToken
           ) {
            latestGroceryOrder = order
        } else {
            await loadLatestGroceryOrder(force: true)
        }
    }

    private func loadLatestGroceryOrder(force: Bool = false) async {
        if !force,
           let lastGroceryOrderLoadAt,
           Date().timeIntervalSince(lastGroceryOrderLoadAt) < 10 {
            return
        }
        lastGroceryOrderLoadAt = Date()

        guard let session = await freshUserDataSession() else {
            latestGroceryOrder = nil
            return
        }

        if let linkedOrderID = latestInstacartRun?.linkedGroceryOrderID,
           let linkedOrder = try? await GroceryOrderAPIService.shared.fetchOrder(
                orderID: linkedOrderID,
                userID: session.userID,
                accessToken: session.accessToken
           ) {
            latestGroceryOrder = linkedOrder
        } else {
            latestGroceryOrder = nil
        }
    }

    func refreshLatestGroceryOrderTracking() async {
        if latestGroceryOrder == nil {
            await loadLatestGroceryOrder()
        }
        guard let latestGroceryOrder, latestGroceryOrder.normalizedProvider == "instacart" else { return }
        guard let userID = resolvedLiveUserID else {
            await loadLatestGroceryOrder()
            return
        }
        if shouldBackoffTrackingAuthFailure(for: userID) {
            await loadLatestGroceryOrder()
            return
        }

        do {
            if let session = await freshUserDataSession(),
               let accessToken = session.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
               !accessToken.isEmpty {
                try await GroceryOrderAPIService.shared.trackOrder(
                    orderID: latestGroceryOrder.id,
                    userID: userID,
                    accessToken: accessToken
                )
                lastTrackingAuthFailureUserID = nil
                lastTrackingAuthFailureAt = nil
            }
            await loadLatestGroceryOrder()
        } catch {
            if isAuthorizationFailure(error) {
                recordTrackingAuthFailure(for: userID)
            }
            if isAuthorizationFailure(error),
               let retriedSession = await freshUserDataSession(),
               let refreshedToken = retriedSession.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
               !refreshedToken.isEmpty {
                do {
                    try await GroceryOrderAPIService.shared.trackOrder(
                        orderID: latestGroceryOrder.id,
                        userID: userID,
                        accessToken: refreshedToken
                    )
                } catch {}
            }
            await loadLatestGroceryOrder()
        }
    }

    func refreshLiveTrackingState() async {
        _ = await refreshAuthSessionIfNeeded()

        guard resolvedLiveUserID != nil else {
            latestInstacartRun = nil
            latestBlockingInstacartRun = nil
            latestGroceryOrder = nil
            return
        }

        await loadLatestInstacartRun()
        await loadLatestGroceryOrder()
        await refreshProviderConnectionState()
        await clearStaleQueuedInstacartRerunIfNeeded(trigger: "live_refresh")
        await maybeRefreshLatestGroceryOrderTrackingIfNeeded(trigger: "live_refresh")
        await processQueuedInstacartRerunIfNeeded()
    }

    func refreshRealtimeTrackingState(runID: String? = nil, groceryOrderID: UUID? = nil) async {
        _ = await refreshAuthSessionIfNeeded()

        guard resolvedLiveUserID != nil else {
            latestInstacartRun = nil
            latestBlockingInstacartRun = nil
            latestGroceryOrder = nil
            return
        }

        if let session = await freshUserDataSession() {
            await hydrateInstacartArtifacts(
                runID: runID,
                groceryOrderID: groceryOrderID,
                session: session
            )
            await refreshProviderConnectionState()
            await clearStaleQueuedInstacartRerunIfNeeded(trigger: "realtime")
            await maybeRefreshLatestGroceryOrderTrackingIfNeeded(trigger: "realtime")
            await processQueuedInstacartRerunIfNeeded()
        } else {
            await refreshLiveTrackingState()
        }
    }

    func refreshProviderConnectionState(force: Bool = false) async {
        guard let session = await freshUserDataSession() else { return }
        if !force,
           lastProviderConnectionRefreshUserID == session.userID,
           let lastProviderConnectionRefreshAt,
           Date().timeIntervalSince(lastProviderConnectionRefreshAt) < 5 * 60 {
            return
        }

        do {
            let providers = try await ProviderConnectionAPIService.shared.fetchProviders(
                userID: session.userID,
                accessToken: session.accessToken
            )
            let instacartConnected = providers.contains { provider in
                provider.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "instacart"
                    && provider.connected
            }
            isInstacartProviderConnected = instacartConnected
            lastProviderConnectionRefreshUserID = session.userID
            lastProviderConnectionRefreshAt = Date()
            savePersistedProviderConnectionState(instacartConnected, for: session.userID)
        } catch {
            // Keep the last known connection state when the lookup is unavailable.
        }
    }

    func refreshRealtimeMealPrepState(trigger: String = "realtime") async {
        guard let session = await freshUserDataSession() else { return }

        // Coalesce bursts: a single broadcast can fire from multiple tables
        // (cycle, override, automation, etc.) within milliseconds. Without
        // this gate every one of them used to fan out into 8+ network calls.
        // Anything inside the window short-circuits and reuses the prior
        // refresh's results.
        let now = Date()
        if let last = lastRealtimeMealPrepRefreshAt,
           now.timeIntervalSince(last) < realtimeMealPrepRefreshMinIntervalSeconds {
            // Schedule a single trailing refresh if one isn't already pending
            // so the most recent state still gets loaded after the window.
            if !realtimeMealPrepRefreshTrailingScheduled {
                realtimeMealPrepRefreshTrailingScheduled = true
                let delaySeconds = realtimeMealPrepRefreshMinIntervalSeconds
                    - now.timeIntervalSince(last)
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, delaySeconds) * 1_000_000_000))
                    await MainActor.run {
                        self?.realtimeMealPrepRefreshTrailingScheduled = false
                    }
                    await self?.refreshRealtimeMealPrepState(trigger: "\(trigger).trailing")
                }
            }
            return
        }
        lastRealtimeMealPrepRefreshAt = now

        let shouldShowPrepRefresh = latestPlan.map { !hasPersistablePrepContent($0) } ?? true
        if shouldShowPrepRefresh {
            isRefreshingPrepRecipes = true
        }
        defer { isRefreshingPrepRecipes = false }

        // Run the independent loads in parallel — they used to serialize, so
        // every realtime event added up to ~5× a single round-trip latency.
        async let remotePlanLoadStateTask = loadMealPrepCycles(
            userID: session.userID,
            accessToken: session.accessToken
        )
        async let completedTask: Void = loadCompletedMealPrepCycles(userID: session.userID, accessToken: session.accessToken)
        async let overridesTask: Void = loadPrepRecipeOverrides(userID: session.userID, accessToken: session.accessToken)
        async let recurringTask: Void = loadRecurringPrepRecipes(userID: session.userID, accessToken: session.accessToken)
        async let automationTask: Void = loadAutomationState(userID: session.userID, accessToken: session.accessToken)

        let remotePlanLoadState = await remotePlanLoadStateTask
        _ = await (completedTask, overridesTask, recurringTask, automationTask)

        // Reconciliation steps must run AFTER loads complete and are ordered
        // (each depends on the prior having applied state).
        await repairRemotePrepStateIfNeeded(session: session, remotePlanLoadState: remotePlanLoadState)
        await reconcileLatestPlanWithPrepOverrides()
        await repairRemoteCartStateIfNeeded(session: session)

        if trigger == "main_shop_snapshot.updated" {
            _ = await refreshLatestPlanMainShopSnapshotIfNeeded(forceRebuild: false)
        }
    }

    // Coalesce realtime meal-prep refreshes so a single broadcast burst can't
    // amplify into a request storm. We use a 1.2s "leading + trailing" window
    // so the first event triggers an immediate refresh, and a single follow-
    // up refresh is scheduled after the window if any later events fired
    // during the cooldown.
    private var lastRealtimeMealPrepRefreshAt: Date? = nil
    private var realtimeMealPrepRefreshTrailingScheduled: Bool = false
    private let realtimeMealPrepRefreshMinIntervalSeconds: TimeInterval = 1.2

    func refreshRealtimeRecurringPrepRecipes(trigger: String = "realtime") async {
        guard let session = await freshUserDataSession() else { return }
        await loadRecurringPrepRecipes(userID: session.userID, accessToken: session.accessToken)
    }

    private func clearStaleQueuedInstacartRerunIfNeeded(trigger: String) async {
        guard let latestRun = latestInstacartRun else { return }
        guard latestRun.normalizedStatusKind == "completed",
              latestRun.unresolvedCount == 0,
              latestRun.shortfallCount == 0 else {
            return
        }

        var didClearState = false
        if manualInstacartRerunQueuedAt != nil {
            manualInstacartRerunQueuedAt = nil
            didClearState = true
        }
        if let latestPlan,
           let pendingCartSyncIntent,
           pendingCartSyncIntent.planID == latestPlan.id,
           pendingCartSyncIntent.cartSignature == automationCartSignature(for: latestPlan.groceryItems) {
            self.pendingCartSyncIntent = nil
            savePendingCartSyncIntentCache()
            didClearState = true
        }

        if automationState?.lastInstacartRetryQueuedForRunID != nil || automationState?.lastInstacartRetryQueuedAt != nil {
            automationState = updatedAutomationState {
                $0.lastInstacartRetryQueuedForRunID = nil
                $0.lastInstacartRetryQueuedAt = nil
                $0.lastInstacartRunStatus = "completed"
                $0.lastGeneratedReason = "instacart_completed:\(trigger)"
            }
            saveAutomationStateCache()
            persistAutomationStateIfPossible()
            didClearState = true
        }

        if didClearState {
            NotificationCenter.default.post(name: .instacartRunSummaryDidUpdate, object: latestRun)
        }
    }

    private func processQueuedInstacartRerunIfNeeded() async {
        guard manualInstacartRerunQueuedAt != nil || pendingCartSyncIntent != nil else { return }
        guard !hasQueuedOrRunningInstacartActivity else { return }

        if pendingCartSyncIntent != nil {
            // Forward to maybeStartInstacartRunIfNeeded with force=true — it reads
            // hasPendingCartSyncIntent and handles deduplication itself. Do NOT clear
            // the intent here; maybeStartInstacartRunIfNeeded clears it on success.
            await maybeStartInstacartRunIfNeeded(trigger: "pending_sync_intent", force: true)
            return
        }

        manualInstacartRerunQueuedAt = nil
        await rerunInstacartShopping()
    }

    var hasLiveInstacartActivity: Bool {
        for run in [latestInstacartRun, latestBlockingInstacartRun].compactMap({ $0 }) {
            if ["queued", "running"].contains(run.normalizedRetryState) {
                return true
            }
            switch run.normalizedStatusKind {
            case "running", "queued", "partial":
                return true
            default:
                break
            }
        }

        if latestGroceryOrderBelongsToCurrentRun, let order = latestGroceryOrder {
            let status = order.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if status == "failed" || status == "cancelled" || status == "completed" {
                return false
            }
            if order.deliveredAt != nil {
                return false
            }
            if order.normalizedTrackingStatus == "delivered" {
                return false
            }
            if order.normalizedProvider == "instacart" {
                return true
            }
        }

        return false
    }

    private var hasQueuedOrRunningInstacartActivity: Bool {
        for run in [latestInstacartRun, latestBlockingInstacartRun].compactMap({ $0 }) {
            if ["queued", "running"].contains(run.normalizedRetryState) {
                return true
            }
            if ["queued", "running"].contains(run.normalizedStatusKind) {
                return true
            }
        }
        return false
    }

    var hasBlockingInstacartActivity: Bool {
        for run in [latestInstacartRun, latestBlockingInstacartRun].compactMap({ $0 }) {
            if ["queued", "running"].contains(run.normalizedRetryState) {
                return true
            }
            switch run.normalizedStatusKind {
            case "running", "queued":
                return true
            default:
                break
            }
        }

        if latestGroceryOrderBelongsToCurrentRun, let order = latestGroceryOrder {
            let status = order.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["awaiting_review", "user_approved", "checkout_started", "shopping", "out_for_delivery"].contains(status) {
                return true
            }
            if order.deliveredAt != nil || order.normalizedTrackingStatus == "delivered" {
                return false
            }
        }

        return false
    }

    private var latestGroceryOrderBelongsToCurrentRun: Bool {
        guard let linkedOrderID = latestInstacartRun?.linkedGroceryOrderID,
              let latestGroceryOrder else {
            return false
        }
        return linkedOrderID == latestGroceryOrder.id
    }

    var resolvedRecurringAnchorCount: Int {
        recurringPrepRecipes.filter(\.isEnabled).count
    }

    private func persistMealPrepCycleIfPossible(_ plan: MealPlan) {
        guard hasPersistablePrepContent(plan) else {
            print("[MealPlanningAppStore] Skipping remote meal prep cycle persistence for empty-shell plan \(plan.id)")
            return
        }

        Task(priority: .utility) {
            _ = await self.persistLatestPlanRemotelyIfPossible(plan)
        }
    }

    @discardableResult
    private func persistLatestPlanRemotelyIfPossible(_ plan: MealPlan, syncCart: Bool = false) async -> Bool {
        guard let session = await freshUserDataSession() else { return false }
        guard isUsablePersistedPlan(plan) else {
            print("[MealPlanningAppStore] Skipping remote meal prep cycle persistence for unsupported plan \(plan.id) with \(plan.recipes.count) recipes")
            return false
        }

        do {
            try await SupabaseMealPrepCycleService.shared.upsertMealPrepCycle(
                userID: session.userID,
                plan: plan,
                accessToken: session.accessToken,
                syncCart: syncCart
            )
            return true
        } catch {
            print("[MealPlanningAppStore] Failed to immediately persist meal prep cycle \(plan.id) for user \(session.userID): \(error.localizedDescription)")
            return false
        }
    }

    private func persistPrepRecipeOverrideIfPossible(_ override: PrepRecipeOverride) async {
        guard !override.recipe.isLegacySeedRecipe else { return }
        guard let session = await freshUserDataSession() else { return }

        try? await SupabasePrepRecipeOverridesService.shared.upsertPrepRecipeOverride(
            userID: session.userID,
            override: override,
            accessToken: session.accessToken
        )
    }

    private func persistAutomationStateIfPossible() {
        guard let state = automationState else { return }
        Task(priority: .utility) {
            guard let session = await self.freshUserDataSession() else { return }
            var stateToPersist = state
            if stateToPersist.userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stateToPersist.userID = session.userID
            }
            try? await SupabaseMealPrepAutomationStateService.shared.upsertAutomationState(
                stateToPersist,
                accessToken: session.accessToken
            )
        }
    }

    private func syncPrepMutationToAutomation(trigger: String, forceCartSync: Bool) async {
        if forceCartSync {
            let needsGroceryRebuild = latestPlan.map { latestPlanNeedsGroceryRebuild($0) } ?? false
            _ = await rebuildLatestPlanGroceriesIfNeeded(force: needsGroceryRebuild)
        }
        automationState = updatedAutomationState {
            $0.lastEvaluatedAt = ISO8601DateFormatter().string(from: .now)
            $0.lastGeneratedReason = trigger
            if forceCartSync {
                $0.lastCartSignature = nil
                $0.lastCartSyncPlanID = nil
                $0.lastCartSyncForDeliveryAt = nil
            }
        }
        if forceCartSync,
           let latestRun = latestInstacartRun,
           latestRun.normalizedStatusKind == "partial" || latestRun.normalizedStatusKind == "failed" || !isCurrentPlanRun(latestRun) {
            latestInstacartRun = nil
        }
        saveAutomationStateCache()
        persistAutomationStateIfPossible()
    }

    func runAutomationPassIfNeeded(trigger: String) async {
        let isPassiveStartupTrigger = trigger == "scene_active" || trigger == "ensure_fresh_plan"
        if !hasResolvedInitialState {
            return
        }
        if isPassiveStartupTrigger && latestPlan == nil && planHistory.isEmpty {
            return
        }

        guard let profile,
              isOnboarded,
              profile.isAutomationReady,
              !isGenerating,
              !isRunningAutomationPass
        else {
            return
        }

        if trigger == "scene_active",
           let lastAutomationSceneActiveAt,
           Date().timeIntervalSince(lastAutomationSceneActiveAt) < 30 {
            return
        }

        isRunningAutomationPass = true
        defer { isRunningAutomationPass = false }
        if trigger == "scene_active" {
            lastAutomationSceneActiveAt = .now
        }

        let nextDelivery = profile.scheduledDeliveryDate()
        await loadLatestInstacartRun()
        await loadLatestGroceryOrder()
        await maybeRefreshLatestGroceryOrderTrackingIfNeeded(trigger: trigger)
        automationState = updatedAutomationState {
            let formatter = ISO8601DateFormatter()
            $0.lastEvaluatedAt = formatter.string(from: .now)
            $0.nextPlanningWindowAt = formatter.string(from: planningWindowOpenDate(for: profile, nextDelivery: nextDelivery))
            $0.autoshopEnabled = profile.isAutoshopOptedIn
            $0.autoshopLeadDays = profile.autoshopLeadDays
            $0.nextPrepAt = formatter.string(from: nextDelivery)
            $0.nextCartSyncAt = formatter.string(from: cartSetupWindowOpenDate(for: profile, nextDelivery: nextDelivery))
        }
        saveAutomationStateCache()
        persistAutomationStateIfPossible()

        await maybeRotateCompletedPrepIfNeeded()

        if isPassiveStartupTrigger {
            // Passive app-entry triggers should never mutate prep recipes/groceries.
            // Keep this to view-model hygiene only.
            return
        } else if shouldGeneratePlan(for: profile, nextDelivery: nextDelivery) {
            await generatePlan()
            return
        }

        if !isPassiveStartupTrigger {
            _ = await rebuildLatestPlanGroceriesIfNeeded(force: false)
        }
    }

    private func shouldGeneratePlan(for profile: UserProfile, nextDelivery: Date) -> Bool {
        let now = Date()
        let planningWindowOpen = planningWindowOpenDate(for: profile, nextDelivery: nextDelivery)
        guard now >= planningWindowOpen else { return false }

        guard let latestPlan else { return true }

        let hasLegacySeedRecipes = latestPlan.recipes.contains(where: { $0.recipe.isLegacySeedRecipe })
        let hasKnownSampleRecipes = latestPlan.recipes.contains(where: { $0.recipe.isKnownSampleRecipe })
        let missingImageCount = latestPlan.recipes.reduce(into: 0) { partialResult, plannedRecipe in
            if plannedRecipe.recipe.isImagePoor {
                partialResult += 1
            }
        }
        let planIsImagePoor = missingImageCount >= max(2, Int(ceil(Double(latestPlan.recipes.count) * 0.5)))
        let planIsExpired = latestPlan.periodEnd < now
        let planDrift = abs(latestPlan.periodStart.timeIntervalSince(nextDelivery))
        let isMisalignedWithNextDelivery = planDrift > max(18 * 60 * 60, Double(profile.cadence.dayInterval) * 0.18 * 24 * 60 * 60)
        let alreadyGeneratedForAnchor = automationState?.lastGeneratedForDeliveryAt == automationAnchorString(for: nextDelivery)

        if alreadyGeneratedForAnchor && latestPlan.periodEnd >= now && !isMisalignedWithNextDelivery {
            return false
        }

        return hasLegacySeedRecipes
            || hasKnownSampleRecipes
            || planIsImagePoor
            || planIsExpired
            || isMisalignedWithNextDelivery
            || latestPlan.recipes.isEmpty
            || latestPlan.groceryItems.isEmpty
    }

    private func maybeStartInstacartRunIfNeeded(
        trigger: String,
        force: Bool = false,
        allowPlanRepair: Bool = true
    ) async {
        guard !isAutoshopManualBetaOnly else { return }
        // Prevent two concurrent auto-run attempts from racing through the same
        // guard checks before either one has updated latestInstacartRun.
        guard !isAutoshopRunInFlight else { return }
        isAutoshopRunInFlight = true
        defer { isAutoshopRunInFlight = false }
        if let latestPlanArtifactRefreshTask {
            await latestPlanArtifactRefreshTask.value
        }

        guard let session = await freshUserDataSession(),
              let profile,
              profile.deliveryAddress.isComplete,
              profile.isAutoshopOptedIn
        else {
            return
        }

        if allowPlanRepair {
            if let latestPlan, latestPlanNeedsGroceryRebuild(latestPlan) {
                _ = await rebuildLatestPlanGroceriesIfNeeded(force: true)
            } else if latestPlan?.groceryItems.isEmpty == true {
                _ = await refreshLatestPlanGrocerySourcesIfNeeded()
            }
        }

        guard let latestPlan,
              latestPlan.bestQuote?.provider == .instacart,
              !latestPlan.groceryItems.isEmpty
        else {
            return
        }
        let autoshopPlan = planCappedForAutoshop(latestPlan)

        let nextDelivery = profile.scheduledDeliveryDate()
        let initialSetupWindowOpen = cartSetupWindowOpenDate(for: profile, nextDelivery: nextDelivery)
        let confirmationWindowOpen = cartConfirmationWindowOpenDate(for: profile, nextDelivery: nextDelivery)
        let now = Date()

        let normalizedItems = autoshopPlan.groceryItems

        guard !normalizedItems.isEmpty else { return }
        let cartSignature = automationCartSignature(for: normalizedItems)
        let deliveryAnchor = automationAnchorString(for: nextDelivery)
        if let intent = pendingCartSyncIntent,
           intent.planID != autoshopPlan.id || intent.cartSignature != cartSignature || intent.deliveryAnchor != deliveryAnchor {
            pendingCartSyncIntent = nil
            savePendingCartSyncIntentCache()
        }
        let hasPendingCartSyncIntent = pendingCartSyncIntent?.planID == autoshopPlan.id
            && pendingCartSyncIntent?.cartSignature == cartSignature
            && pendingCartSyncIntent?.deliveryAnchor == deliveryAnchor
        let shouldForceRun = force || hasPendingCartSyncIntent
        guard shouldForceRun || now >= initialSetupWindowOpen else { return }
        let hasSyncedCurrentSignature = automationState?.lastCartSignature == cartSignature
            && automationState?.lastCartSyncForDeliveryAt == deliveryAnchor
        let latestRun = latestInstacartRun
        let latestRunReady = latestRun.map { run in
            let normalizedStatus = run.statusKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalizedStatus == "completed"
                && run.unresolvedCount == 0
                && run.shortfallCount == 0
        } ?? false
        if hasBlockingInstacartActivity, latestRun?.normalizedStatusKind != "running" {
            manualInstacartRerunQueuedAt = .now
            return
        }
        if latestRun?.normalizedStatusKind == "running" {
            return
        }
        if !shouldForceRun, let partialRun = latestRun, partialRun.normalizedStatusKind == "partial" {
            if !partialRun.normalizedRetryState.isEmpty {
                return
            }
            if automationState?.lastInstacartRetryQueuedForRunID == partialRun.runId {
                return
            }

            await queuePartialInstacartRetryIfNeeded(
                rootRunID: partialRun.runId,
                latestPlan: autoshopPlan,
                session: session,
                deliveryAddress: profile.deliveryAddress.isComplete == true ? profile.deliveryAddress : nil,
                trigger: trigger
            )
            return
        }
        let needsConfirmationPass = now >= confirmationWindowOpen && !latestRunReady

        if !shouldForceRun, hasSyncedCurrentSignature && !needsConfirmationPass {
            return
        }

        do {
            let response = try await InstacartAutomationAPIService.shared.startRun(
                items: normalizedItems,
                mealPlan: autoshopPlan,
                userID: session.userID,
                accessToken: session.accessToken,
                deliveryAddress: profile.deliveryAddress
            )
            automationState = updatedAutomationState {
                $0.autoshopEnabled = profile.isAutoshopOptedIn
                $0.autoshopLeadDays = profile.autoshopLeadDays
                $0.nextPrepAt = ISO8601DateFormatter().string(from: nextDelivery)
                $0.nextCartSyncAt = ISO8601DateFormatter().string(from: initialSetupWindowOpen)
                $0.lastCartSyncTrigger = needsConfirmationPass ? "confirm:\(trigger)" : trigger
                $0.lastCartSyncForDeliveryAt = deliveryAnchor
                $0.lastCartSyncPlanID = autoshopPlan.id
                $0.lastCartSignature = cartSignature
                $0.lastInstacartRunID = response.runID
                $0.lastInstacartRunStatus = response.normalizedStatus
                $0.lastGeneratedReason = needsConfirmationPass ? "confirm:\(trigger)" : trigger
            }
            clearPendingCartSyncIntentIfMatched(
                planID: autoshopPlan.id,
                cartSignature: cartSignature,
                deliveryAnchor: deliveryAnchor
            )
            manualInstacartRerunQueuedAt = nil
            saveAutomationStateCache()
            persistAutomationStateIfPossible()
            await hydrateInstacartArtifacts(
                runID: response.runID,
                groceryOrderID: response.groceryOrderID,
                session: session
            )
            await emitLifecycleNotificationsIfNeeded(trigger: needsConfirmationPass ? "confirmation_run_started" : (force ? "manual_rerun_started" : "instacart_run_started"))
        } catch is InstacartRunAlreadyInProgressError {
            // Server says a run is already queued/running — not an error.
            // Refresh tracking state so the client reflects the existing run.
            await loadLatestInstacartRun()
            await loadLatestGroceryOrder()
        } catch {
            automationState = updatedAutomationState {
                $0.autoshopEnabled = profile.isAutoshopOptedIn
                $0.autoshopLeadDays = profile.autoshopLeadDays
                $0.nextPrepAt = ISO8601DateFormatter().string(from: nextDelivery)
                $0.nextCartSyncAt = ISO8601DateFormatter().string(from: initialSetupWindowOpen)
                $0.lastCartSyncTrigger = needsConfirmationPass ? "confirm:\(trigger)" : trigger
                $0.lastCartSyncForDeliveryAt = nil
                $0.lastCartSyncPlanID = nil
                $0.lastCartSignature = nil
                $0.lastInstacartRunStatus = "failed"
                $0.lastGeneratedReason = needsConfirmationPass ? "instacart_confirm_failed:\(trigger)" : "instacart_run_failed:\(trigger)"
            }
            saveAutomationStateCache()
            persistAutomationStateIfPossible()
            await loadLatestInstacartRun()
            await loadLatestGroceryOrder()
            await emitInstacartIssueNotification(
                title: "Ounje is updating Instacart",
                body: "We hit a snag while lining up your groceries. Ounje will keep retrying in the background.",
                dedupeSuffix: "\(deliveryAnchor)-\(trigger)"
            )
        }
    }

    private func queuePartialInstacartRetryIfNeeded(
        rootRunID: String,
        latestPlan: MealPlan,
        session: AuthSession,
        deliveryAddress: DeliveryAddress?,
        trigger: String
    ) async {
        let trimmedRunID = rootRunID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRunID.isEmpty else { return }
        guard automationState?.lastInstacartRetryQueuedForRunID != trimmedRunID else { return }

        do {
            let trace = try await InstacartRunLogAPIService.shared.fetchRunTrace(
                runID: trimmedRunID,
                userID: session.userID,
                accessToken: session.accessToken
            )
            let retryItems = partialRetryItems(from: trace, in: latestPlan)
            guard !retryItems.isEmpty else {
            automationState = updatedAutomationState {
                $0.lastInstacartRetryQueuedForRunID = trimmedRunID
                $0.lastInstacartRetryQueuedAt = ISO8601DateFormatter().string(from: Date())
                $0.lastInstacartRunStatus = "partial_retry_skipped"
            }
                saveAutomationStateCache()
                persistAutomationStateIfPossible()
                return
            }

            automationState = updatedAutomationState {
                $0.lastInstacartRetryQueuedForRunID = trimmedRunID
                $0.lastInstacartRetryQueuedAt = ISO8601DateFormatter().string(from: Date())
                $0.lastInstacartRunStatus = "partial_retry_queued"
                $0.lastGeneratedReason = "partial_retry_queued:\(trigger)"
            }
            saveAutomationStateCache()
            persistAutomationStateIfPossible()

            automationState = updatedAutomationState {
                $0.lastInstacartRetryQueuedForRunID = trimmedRunID
                $0.lastInstacartRetryQueuedAt = ISO8601DateFormatter().string(from: Date())
                $0.lastInstacartRunStatus = "running"
                $0.lastGeneratedReason = "partial_retry_running:\(trigger)"
            }
            saveAutomationStateCache()
            persistAutomationStateIfPossible()

            let response = try await InstacartAutomationAPIService.shared.startRun(
                items: retryItems,
                mealPlan: latestPlan,
                userID: session.userID,
                accessToken: session.accessToken,
                deliveryAddress: deliveryAddress?.isComplete == true ? deliveryAddress : nil,
                retryContext: InstacartAutomationRetryContextPayload(
                    kind: "partial_retry",
                    rootRunID: trimmedRunID,
                    attempt: 1
                )
            )

            automationState = updatedAutomationState {
                $0.lastCartSignature = automationCartSignature(for: retryItems)
                $0.lastInstacartRunID = response.runID
                if response.normalizedStatus == "queued" || response.normalizedStatus == "running" {
                    $0.lastInstacartRunStatus = "partial_retry_queued"
                    $0.lastGeneratedReason = "partial_retry_queued:\(trigger)"
                } else if response.success {
                    $0.lastInstacartRunStatus = "completed"
                    $0.lastGeneratedReason = "partial_retry_completed:\(trigger)"
                } else if response.partialSuccess {
                    $0.lastInstacartRunStatus = "partial_retry_started"
                    $0.lastGeneratedReason = "partial_retry_started:\(trigger)"
                } else {
                    $0.lastInstacartRunStatus = "partial_retry_failed"
                    $0.lastGeneratedReason = "partial_retry_failed:\(trigger)"
                }
            }
            saveAutomationStateCache()
            persistAutomationStateIfPossible()
            await hydrateInstacartArtifacts(
                runID: response.runID,
                groceryOrderID: response.groceryOrderID,
                session: session
            )
            await emitLifecycleNotificationsIfNeeded(trigger: "partial_retry_started")
        } catch {
            automationState = updatedAutomationState {
                $0.lastInstacartRetryQueuedForRunID = trimmedRunID
                $0.lastInstacartRetryQueuedAt = ISO8601DateFormatter().string(from: Date())
                $0.lastInstacartRunStatus = "partial_retry_failed"
                $0.lastGeneratedReason = "partial_retry_failed:\(trigger)"
            }
            saveAutomationStateCache()
            persistAutomationStateIfPossible()
            await emitInstacartIssueNotification(
                title: "Ounje is updating Instacart",
                body: "The unfinished items are queued for background retry.",
                dedupeSuffix: "partial-retry-\(trimmedRunID)"
            )
        }
    }

    private func partialRetryItems(from trace: InstacartRunTracePayload, in latestPlan: MealPlan) -> [GroceryItem] {
        let retryKeys = Set(
            trace.items.compactMap { item -> String? in
                let status = item.finalStatus?.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                let shortfall = item.finalStatus?.shortfall ?? 0
                guard status == "unresolved" || status == "failed" || shortfall > 0 else {
                    return nil
                }
                return [
                    item.requested,
                    item.canonicalName,
                    item.normalizedQuery
                ]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first
            }
            .map { Self.normalizedCartKey($0) }
            .filter { !$0.isEmpty }
        )

        guard !retryKeys.isEmpty else { return [] }

        var items: [GroceryItem] = []
        var seen = Set<String>()
        for item in latestPlan.groceryItems {
            let itemKey = Self.normalizedCartKey(item.name)
            guard !itemKey.isEmpty, retryKeys.contains(itemKey), seen.insert(itemKey).inserted else {
                continue
            }
            items.append(item)
        }

        return items
    }

    private func maybeRefreshLatestGroceryOrderTrackingIfNeeded(trigger: String) async {
        guard let latestGroceryOrder,
              latestGroceryOrder.normalizedProvider == "instacart",
              latestGroceryOrder.needsTrackingRefresh
        else {
            return
        }

        let normalizedTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedTrigger == "profile_updated" {
            return
        }

        await refreshLatestGroceryOrderTracking()
    }

    private func maybeRotateCompletedPrepIfNeeded() async {
        if let latestPlan, latestPlan.periodEnd < .now {
            await recordCompletedMealPrepCycleIfNeeded(for: latestPlan)
            return
        }

        guard let latestPlan,
              let latestGroceryOrder,
              latestGroceryOrder.normalizedTrackingStatus == "delivered"
        else {
            return
        }

        let calendar = Calendar.current
        let deliveryDate = latestGroceryOrder.deliveredAt ?? latestGroceryOrder.completedAt ?? .now
        let deliveredOnOrAfterPlanStart = deliveryDate >= latestPlan.periodStart.addingTimeInterval(-12 * 60 * 60)
        let deliveredInCurrentCycle = calendar.isDate(deliveryDate, inSameDayAs: latestPlan.periodStart)
            || deliveryDate >= latestPlan.periodStart

        if deliveredOnOrAfterPlanStart || deliveredInCurrentCycle {
            await recordCompletedMealPrepCycleIfNeeded(for: latestPlan)
        }
    }

    private func maybeAdvanceGroceryCheckoutIfNeeded(trigger: String) async {
        guard !isAutoshopManualBetaOnly else { return }
        guard let profile,
              let latestGroceryOrder,
              latestGroceryOrder.normalizedProvider == "instacart"
        else {
            return
        }

        guard let session = await freshUserDataSession() else { return }

        let normalizedStatus = latestGroceryOrder.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch normalizedStatus {
        case "awaiting_review":
            guard canAutoAdvanceCheckout(for: profile) else { return }
            do {
                try await approveOrderWithRefresh(orderID: latestGroceryOrder.id, session: session)
                await loadLatestGroceryOrder()
                await emitNotificationEvent(
                    kind: "grocery_order_confirmed",
                    dedupeKey: "grocery-auto-approved-\(latestGroceryOrder.id.uuidString)",
                    title: "Checkout moved forward automatically",
                    body: "Ounje approved the Instacart checkout because it stayed within your budget.",
                    orderID: latestGroceryOrder.id,
                    metadata: [
                        "trigger": trigger,
                        "approval_mode": "auto"
                    ]
                )
            } catch {
                await loadLatestGroceryOrder()
            }
        case "checkout_started", "user_approved":
            guard latestGroceryOrder.normalizedTrackingStatus != "unknown"
                    || (latestGroceryOrder.providerTrackingURLString?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            else {
                return
            }
            do {
                try await completeOrderWithRefresh(orderID: latestGroceryOrder.id, session: session)
                await loadLatestGroceryOrder()
            } catch {
                await loadLatestGroceryOrder()
            }
        default:
            return
        }
    }

    private func approveOrderWithRefresh(orderID: UUID, session: AuthSession) async throws {
        do {
            try await GroceryOrderAPIService.shared.approveOrder(
                orderID: orderID,
                tipCents: 0,
                userID: session.userID,
                accessToken: session.accessToken
            )
        } catch {
            guard isAuthorizationFailure(error),
                  let refreshedSession = await refreshAuthSessionAfterAuthorizationFailure()
            else {
                throw error
            }
            try await GroceryOrderAPIService.shared.approveOrder(
                orderID: orderID,
                tipCents: 0,
                userID: refreshedSession.userID,
                accessToken: refreshedSession.accessToken
            )
        }
    }

    private func completeOrderWithRefresh(orderID: UUID, session: AuthSession) async throws {
        do {
            try await GroceryOrderAPIService.shared.completeOrder(
                orderID: orderID,
                providerOrderID: nil,
                userID: session.userID,
                accessToken: session.accessToken
            )
        } catch {
            guard isAuthorizationFailure(error),
                  let refreshedSession = await refreshAuthSessionAfterAuthorizationFailure()
            else {
                throw error
            }
            try await GroceryOrderAPIService.shared.completeOrder(
                orderID: orderID,
                providerOrderID: nil,
                userID: refreshedSession.userID,
                accessToken: refreshedSession.accessToken
            )
        }
    }

    private func isAuthorizationFailure(_ error: Error) -> Bool {
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return message.contains("authorization")
            || message.contains("jwt")
            || message.contains("token is expired")
            || message.contains("401")
            || message.contains("userauthenticationrequired")
    }

    private func shouldBackoffTrackingAuthFailure(for userID: String) -> Bool {
        guard lastTrackingAuthFailureUserID == userID,
              let lastTrackingAuthFailureAt
        else {
            return false
        }

        return Date().timeIntervalSince(lastTrackingAuthFailureAt) < 15 * 60
    }

    private func recordTrackingAuthFailure(for userID: String) {
        lastTrackingAuthFailureUserID = userID
        lastTrackingAuthFailureAt = Date()
    }

    private func canAutoAdvanceCheckout(for profile: UserProfile) -> Bool {
        switch effectivePricingTier {
        case .free:
            return false
        case .plus:
            return profile.orderingAutonomy == .autoOrderWithinBudget
        case .autopilot, .foundingLifetime:
            return profile.orderingAutonomy == .autoOrderWithinBudget
                || profile.orderingAutonomy == .fullyAutonomousGuardrails
        }
    }

    private func emitLifecycleNotificationsIfNeeded(trigger: String) async {
        guard let profile,
              let latestPlan
        else {
            return
        }

        let nextDelivery = profile.scheduledDeliveryDate()
        let anchor = automationAnchorString(for: nextDelivery)

        if let latestInstacartRun,
           latestInstacartRun.normalizedStatusKind == "completed",
           latestInstacartRun.unresolvedCount == 0,
           latestInstacartRun.shortfallCount == 0 {
            if profile.orderingAutonomy == .approvalRequired {
                await emitNotificationEvent(
                    kind: "checkout_approval_required",
                    dedupeKey: "checkout-approval-\(anchor)-\(latestPlan.id.uuidString)",
                    title: "Meal prep is locked. Checkout needs your go-ahead.",
                    body: "Cart, store, and groceries are ready. Give Instacart the final yes so delivery stays on track.",
                    actionURLString: latestInstacartRun.trackingURL?.absoluteString,
                    actionLabel: "Open cart",
                    planID: latestPlan.id,
                    metadata: [
                        "trigger": trigger,
                        "run_id": latestInstacartRun.runId,
                    ]
                )
            } else {
                await emitNotificationEvent(
                    kind: "grocery_cart_ready",
                    dedupeKey: "grocery-cart-ready-\(anchor)-\(latestPlan.id.uuidString)",
                    title: "Groceries are set for this prep",
                    body: "Instacart has the cart lined up and ready for the delivery flow.",
                    actionURLString: latestInstacartRun.trackingURL?.absoluteString,
                    actionLabel: "Open cart",
                    planID: latestPlan.id,
                    metadata: [
                        "trigger": trigger,
                        "run_id": latestInstacartRun.runId,
                    ]
                )
            }
        } else if let latestInstacartRun,
                  latestInstacartRun.normalizedStatusKind == "partial" || latestInstacartRun.normalizedStatusKind == "failed" {
            await emitInstacartIssueNotification(
                title: "Instacart still has loose ends",
                body: latestInstacartRun.topIssue ?? "A few grocery matches are still syncing before delivery is fully set.",
                dedupeSuffix: "\(anchor)-\(latestInstacartRun.runId)"
            )
        }
    }

    private func emitMealPrepReadyNotification(plan: MealPlan) async {
        guard let profile else { return }
        let nextDelivery = profile.scheduledDeliveryDate()
        let body = "Meals, servings, and grocery plan are lined up for \(nextDelivery.formatted(.dateTime.weekday(.wide).month(.wide).day()))."
        await emitNotificationEvent(
            kind: "meal_prep_ready",
            dedupeKey: "meal-prep-ready-\(plan.id.uuidString)",
            title: "Your next prep is ready",
            body: body,
            planID: plan.id,
            metadata: [
                "recipe_count": "\(plan.recipes.count)",
            ]
        )
    }

    private func emitInstacartIssueNotification(title: String, body: String, dedupeSuffix: String) async {
        await emitNotificationEvent(
            kind: "grocery_issue",
            dedupeKey: "grocery-issue-\(dedupeSuffix)",
            title: title,
            body: body
        )
    }

    private func emitEngagementNudgesIfNeeded() async {
        guard let profile,
              let session = await freshUserDataSession()
        else {
            return
        }

        let weekKey = ISO8601DateFormatter().string(from: Calendar.current.dateInterval(of: .weekOfYear, for: .now)?.start ?? .now)
        let savedTitles = await resolvedSavedRecipeTitles()

        if let savedTitle = savedTitles.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            await emitNotificationEvent(
                kind: "recipe_nudge",
                dedupeKey: "saved-recipe-nudge-\(session.userID)-\(weekKey)",
                title: "You saved \(savedTitle) this week",
                body: "Bring it into your next prep if you want something familiar in the rotation.",
                metadata: [
                    "source": "saved_recipe",
                    "preferred_name": profile.trimmedPreferredName ?? "",
                ]
            )
        }

        let trendingRecipes = (try? await SupabaseDiscoverRecipeService.shared.fetchRecipes(limit: 12)) ?? []
        if let trending = trendingRecipes.first,
           !savedTitles.contains(where: { $0.caseInsensitiveCompare(trending.title) == .orderedSame }) {
            await emitNotificationEvent(
                kind: "trending_recipe_nudge",
                dedupeKey: "trending-recipe-nudge-\(session.userID)-\(weekKey)",
                title: "Try something new",
                body: trending.title,
                imageURLString: trending.imageURL?.absoluteString,
                recipeID: trending.id,
                metadata: [
                    "source": "discover_trending",
                ]
            )
        }
    }

    private func emitNotificationEvent(
        kind: String,
        dedupeKey: String,
        title: String,
        body: String,
        subtitle: String? = nil,
        imageURLString: String? = nil,
        actionURLString: String? = nil,
        actionLabel: String? = nil,
        orderID: UUID? = nil,
        planID: UUID? = nil,
        recipeID: String? = nil,
        metadata: [String: String] = [:],
        scheduledFor: Date = .now
    ) async {
        guard let session = await freshUserDataSession() else {
            return
        }
        do {
            try await SupabaseAppNotificationEventService.shared.createEvent(
                userID: session.userID,
                accessToken: session.accessToken,
                kind: kind,
                dedupeKey: dedupeKey,
                title: title,
                body: body,
                subtitle: subtitle,
                imageURLString: imageURLString,
                actionURLString: actionURLString,
                actionLabel: actionLabel,
                orderID: orderID,
                planID: planID,
                recipeID: recipeID,
                metadata: metadata,
                scheduledFor: scheduledFor
            )
        } catch {
            return
        }
    }

    private func persistAutomationGenerationCheckpoint(plan: MealPlan, reason: String) async {
        guard let profile else { return }
        let nextDelivery = profile.scheduledDeliveryDate()
        automationState = updatedAutomationState {
            $0.lastGeneratedForDeliveryAt = automationAnchorString(for: nextDelivery)
            $0.lastGeneratedPlanID = plan.id
            $0.lastGeneratedReason = reason
        }
        saveAutomationStateCache()
        persistAutomationStateIfPossible()
    }

    private func updatedAutomationState(_ mutate: (inout MealPrepAutomationState) -> Void) -> MealPrepAutomationState {
        var state = automationState ?? MealPrepAutomationState(
            userID: authSession?.userID ?? "",
            lastEvaluatedAt: nil,
            nextPlanningWindowAt: nil,
            autoshopEnabled: nil,
            autoshopLeadDays: nil,
            nextPrepAt: nil,
            nextCartSyncAt: nil,
            lastCartSyncTrigger: nil,
            lastGeneratedForDeliveryAt: nil,
            lastGeneratedPlanID: nil,
            lastGeneratedReason: nil,
            lastCartSyncForDeliveryAt: nil,
            lastCartSyncPlanID: nil,
            lastCartSignature: nil,
            lastInstacartRunID: nil,
            lastInstacartRunStatus: nil,
            lastInstacartRetryQueuedForRunID: nil,
            lastInstacartRetryQueuedAt: nil
        )
        if state.userID.isEmpty {
            state.userID = authSession?.userID ?? ""
        }
        mutate(&state)
        return state
    }

    private func automationAnchorString(for date: Date) -> String {
        ISO8601DateFormatter().string(from: Calendar.current.startOfDay(for: date))
    }

    private func planningWindowOpenDate(for profile: UserProfile, nextDelivery: Date) -> Date {
        let leadHours: Double
        switch profile.cadence {
        case .daily:
            leadHours = 4
        case .everyFewDays:
            leadHours = 10
        case .twiceWeekly:
            leadHours = 14
        case .weekly:
            leadHours = 24
        case .biweekly:
            leadHours = 40
        case .monthly:
            leadHours = 72
        }
        return nextDelivery.addingTimeInterval(-(leadHours * 60 * 60))
    }

    private func cartSetupWindowOpenDate(for profile: UserProfile, nextDelivery: Date) -> Date {
        let calendar = Calendar.current
        let prepDayStart = calendar.startOfDay(for: nextDelivery)
        return calendar.date(byAdding: .day, value: -profile.autoshopLeadDays, to: prepDayStart) ?? nextDelivery
    }

    private func cartConfirmationWindowOpenDate(for profile: UserProfile, nextDelivery: Date) -> Date {
        let calendar = Calendar.current
        let prepDayStart = calendar.startOfDay(for: nextDelivery)
        guard profile.autoshopLeadDays > 1 else {
            return cartSetupWindowOpenDate(for: profile, nextDelivery: nextDelivery)
        }
        return calendar.date(byAdding: .day, value: -1, to: prepDayStart) ?? nextDelivery
    }

    private func automationCartSignature(for items: [GroceryItem]) -> String {
        items
            .map { item in
                let sourceSignature = item.sourceIngredients
                    .map { source in
                        [
                            source.recipeID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                            source.ingredientName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                            source.unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                        ].joined(separator: "::")
                    }
                    .sorted()
                    .joined(separator: "|")

                return [
                    item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    String(format: "%.3f", item.amount),
                    item.unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    String(format: "%.2f", item.estimatedPrice),
                    sourceSignature,
                ].joined(separator: "::")
            }
            .sorted()
            .joined(separator: "\n")
    }

    private func isCurrentPlanRun(_ run: InstacartRunLogSummary?) -> Bool {
        guard let run, let latestPlan else { return false }
        return normalizedPlanID(run.mealPlanID) == normalizedPlanID(latestPlan.id.uuidString)
    }

    private func normalizedPlanID(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    private func enqueueCartSyncForLatestPlan(trigger: String, resetSyncedState: Bool) async {
        guard let latestPlan,
              let profile,
              !latestPlan.groceryItems.isEmpty
        else {
            pendingCartSyncIntent = nil
            savePendingCartSyncIntentCache()
            return
        }

        let cartSignature = automationCartSignature(for: latestPlan.groceryItems)
        let deliveryAnchor = automationAnchorString(for: profile.scheduledDeliveryDate())
        pendingCartSyncIntent = PendingCartSyncIntent(
            planID: latestPlan.id,
            cartSignature: cartSignature,
            deliveryAnchor: deliveryAnchor,
            trigger: trigger,
            createdAt: ISO8601DateFormatter().string(from: .now)
        )
        savePendingCartSyncIntentCache()

        if resetSyncedState {
            if let currentRun = latestInstacartRun,
               currentRun.normalizedStatusKind == "running" || currentRun.normalizedStatusKind == "queued" || ["queued", "running"].contains(currentRun.normalizedRetryState) {
                latestBlockingInstacartRun = currentRun
            }
            automationState = updatedAutomationState {
                $0.lastCartSignature = nil
                $0.lastCartSyncPlanID = nil
                $0.lastCartSyncForDeliveryAt = nil
                $0.lastGeneratedReason = trigger
            }
            saveAutomationStateCache()
            persistAutomationStateIfPossible()
            latestInstacartRun = nil
            latestGroceryOrder = nil
        } else if !isCurrentPlanRun(latestInstacartRun) {
            latestInstacartRun = nil
            latestGroceryOrder = nil
        }
    }

    private func clearPendingCartSyncIntentIfMatched(planID: UUID, cartSignature: String, deliveryAnchor: String) {
        guard let intent = pendingCartSyncIntent,
              intent.planID == planID,
              intent.cartSignature == cartSignature,
              intent.deliveryAnchor == deliveryAnchor
        else { return }
        pendingCartSyncIntent = nil
        savePendingCartSyncIntentCache()
    }

    private func clearPendingCartSyncIntentIfCurrentPlanChanged() {
        guard let latestPlan, let intent = pendingCartSyncIntent else { return }
        let currentSignature = automationCartSignature(for: latestPlan.groceryItems)
        guard intent.planID != latestPlan.id || intent.cartSignature != currentSignature else { return }
        pendingCartSyncIntent = nil
        savePendingCartSyncIntentCache()
        automationState = updatedAutomationState {
            $0.lastCartSignature = nil
            $0.lastCartSyncPlanID = nil
            $0.lastGeneratedReason = "prime_prep_changed"
        }
        saveAutomationStateCache()
        persistAutomationStateIfPossible()
    }

    private func saveProfile() {
        guard let profile else { return }
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(profile) else { return }
        UserDefaults.standard.set(data, forKey: profileKey)
        RecipeTypographyPreferenceStore.persistFromProfile(profile)
    }

    private func saveAuthSession(_ authSession: AuthSession) {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(authSession) else { return }
        authSessionNeedsReauthentication = false
        cachedLiveUserID = authSession.userID
        let existingSharedSession = sharedDefaults?
            .data(forKey: sharedAuthSessionKey)
            .flatMap { try? JSONDecoder().decode(SharedAuthSessionRecord.self, from: $0) }
        let sharedSessionData = try? encoder.encode(SharedAuthSessionRecord(
            userID: authSession.userID,
            accessToken: authSession.accessToken,
            shareImportAuthorization: existingSharedSession?.userID == authSession.userID
                ? existingSharedSession?.shareImportAuthorization
                : nil,
            shareImportAuthorizationExpiresAt: existingSharedSession?.userID == authSession.userID
                ? existingSharedSession?.shareImportAuthorizationExpiresAt
                : nil
        ))
        UserDefaults.standard.set(data, forKey: authSessionKey)
        UserDefaults.standard.synchronize()
        // Keep rotating Supabase refresh tokens out of the app-group defaults.
        // The share extension only needs a compact user/access-token snapshot;
        // loading old full sessions from app-group defaults can resurrect an
        // already-used refresh token and wipe local runtime state on launch.
        sharedDefaults?.removeObject(forKey: authSessionKey)
        saveLiveUserID(authSession.userID)
        if let sharedSessionData {
            sharedDefaults?.set(sharedSessionData, forKey: sharedAuthSessionKey)
        }
        sharedDefaults?.synchronize()
        saveAuthSessionToKeychain(data)
        refreshShareImportAuthorizationIfNeeded(for: authSession, existing: existingSharedSession)
    }

    private func refreshShareImportAuthorizationIfNeeded(
        for authSession: AuthSession,
        existing: SharedAuthSessionRecord?
    ) {
        let accessToken = authSession.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !accessToken.isEmpty else { return }

        let existingToken = existing?.shareImportAuthorization?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let refreshThreshold = Date().addingTimeInterval(30 * 24 * 60 * 60)
        if existing?.userID == authSession.userID,
           !existingToken.isEmpty,
           let expiresAt = existing?.shareImportAuthorizationExpiresAt,
           expiresAt > refreshThreshold {
            return
        }
        guard shareImportAuthorizationRefreshTask == nil else { return }

        let userID = authSession.userID
        shareImportAuthorizationRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.shareImportAuthorizationRefreshTask = nil }
            do {
                let authorization = try await RecipeImportAPIService.shared.createShareImportAuthorization(
                    userID: userID,
                    accessToken: accessToken
                )
                guard !Task.isCancelled, self.authSession?.userID == userID else { return }
                guard let expiresAt = Self.shareImportAuthorizationDate(from: authorization.expiresAt) else { return }

                let sharedRecord = SharedAuthSessionRecord(
                    userID: userID,
                    accessToken: self.authSession?.accessToken,
                    shareImportAuthorization: authorization.token,
                    shareImportAuthorizationExpiresAt: expiresAt
                )
                if let sharedData = try? JSONEncoder().encode(sharedRecord) {
                    self.sharedDefaults?.set(sharedData, forKey: self.sharedAuthSessionKey)
                    self.sharedDefaults?.synchronize()
                }
            } catch {
                // A later session refresh retries provisioning. Normal app auth is unaffected.
            }
        }
    }

    private static func shareImportAuthorizationDate(from value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        return ISO8601DateFormatter().date(from: value)
    }

    private func providerConnectionStateKey(for userID: String?) -> String? {
        let trimmed = userID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        return "\(instacartProviderConnectionKeyPrefix)::\(trimmed)"
    }

    private func loadPersistedProviderConnectionState(for userID: String?) {
        guard let key = providerConnectionStateKey(for: userID) else { return }
        if UserDefaults.standard.object(forKey: key) != nil {
            isInstacartProviderConnected = UserDefaults.standard.bool(forKey: key)
            return
        }
        if let sharedDefaults, sharedDefaults.object(forKey: key) != nil {
            isInstacartProviderConnected = sharedDefaults.bool(forKey: key)
        }
    }

    private func savePersistedProviderConnectionState(_ isConnected: Bool, for userID: String?) {
        guard let key = providerConnectionStateKey(for: userID) else { return }
        UserDefaults.standard.set(isConnected, forKey: key)
        sharedDefaults?.set(isConnected, forKey: key)
    }

    private func removePersistedProviderConnectionState(for userID: String?) {
        guard let key = providerConnectionStateKey(for: userID) else { return }
        UserDefaults.standard.removeObject(forKey: key)
        sharedDefaults?.removeObject(forKey: key)
    }

    private func saveLiveUserID(_ userID: String) {
        let trimmed = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UserDefaults.standard.set(trimmed, forKey: liveUserIDKey)
        sharedDefaults?.set(trimmed, forKey: liveUserIDKey)
    }

    private func loadLiveUserID() -> String? {
        let sharedValue = sharedDefaults?.string(forKey: liveUserIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !sharedValue.isEmpty {
            return sharedValue
        }
        let defaultsValue = UserDefaults.standard.string(forKey: liveUserIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return defaultsValue.isEmpty ? nil : defaultsValue
    }

    private func saveOnboardingState() {
        hasPersistedOnboardingState = true
        UserDefaults.standard.set(isOnboarded, forKey: onboardedKey)
    }

    private func saveOnboardingStep() {
        UserDefaults.standard.set(lastOnboardingStep, forKey: onboardingStepKey)
    }

    private func pendingOnboardingCompletionKey(for userID: String) -> String {
        "\(pendingOnboardingCompletionKeyPrefix)::\(userID)"
    }

    private func markPendingOnboardingCompletion(for userID: String) {
        UserDefaults.standard.set(true, forKey: pendingOnboardingCompletionKey(for: userID))
    }

    private func hasPendingOnboardingCompletion(for userID: String) -> Bool {
        UserDefaults.standard.bool(forKey: pendingOnboardingCompletionKey(for: userID))
    }

    private func clearPendingOnboardingCompletion(for userID: String) {
        UserDefaults.standard.removeObject(forKey: pendingOnboardingCompletionKey(for: userID))
    }

    private var provisionalAuthenticatedEntryRoute: CachedAuthenticatedEntryRoute? {
        guard isAuthenticated else { return nil }
        if isOnboarded {
            return .planner
        }
        if let cachedAuthenticatedEntryRoute {
            return cachedAuthenticatedEntryRoute
        }
        if hasPersistedOnboardingState {
            return .onboarding
        }
        if latestPlan != nil || !planHistory.isEmpty || automationState != nil {
            return .planner
        }
        return nil
    }

    private var hasCachedPlannerEvidence: Bool {
        cachedAuthenticatedEntryRoute == .planner
            || latestPlan != nil
            || !planHistory.isEmpty
            || automationState != nil
            || profile?.isPlanningReady == true
    }

    private func cacheAuthenticatedEntryRoute(_ route: CachedAuthenticatedEntryRoute) {
        cachedAuthenticatedEntryRoute = route
        UserDefaults.standard.set(route.rawValue, forKey: cachedEntryRouteKey)
    }

    func hideMainShopItem(removalKey: String, for planID: UUID?) {
        let normalizedKey = removalKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedKey.isEmpty else { return }
        loadHiddenMainShopItems(for: planID)
        guard let currentPlanID = planID ?? latestPlan?.id else { return }
        hiddenMainShopPlanID = currentPlanID
        hiddenMainShopItemKeys.insert(normalizedKey)
        saveHiddenMainShopItems(for: currentPlanID)

        Task(priority: .utility) {
            guard let session = await self.freshUserDataSession() else { return }
            try? await SupabaseMealPrepCycleService.shared.deleteMainShopItem(
                userID: session.userID,
                planID: currentPlanID,
                removalKey: normalizedKey,
                accessToken: session.accessToken
            )
        }
    }

    func unhideMainShopItem(removalKey: String, for planID: UUID?) {
        let trimmedKey = removalKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKey = Self.normalizedCartKey(trimmedKey)
        guard !trimmedKey.isEmpty || !normalizedKey.isEmpty else { return }
        loadHiddenMainShopItems(for: planID)
        guard let currentPlanID = planID ?? latestPlan?.id else { return }
        hiddenMainShopPlanID = currentPlanID
        hiddenMainShopItemKeys.remove(trimmedKey)
        hiddenMainShopItemKeys.remove(normalizedKey)
        saveHiddenMainShopItems(for: currentPlanID)

        Task {
            await refreshLatestPlanMainShopSnapshotIfNeeded(forceRebuild: true)
        }
    }

    func markMainShopItemOwned(removalKey: String, for planID: UUID?) {
        let normalizedKey = removalKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedKey.isEmpty else { return }
        hideMainShopItem(removalKey: normalizedKey, for: planID)

        let ownedKey = Self.normalizedCartKey(normalizedKey)
        guard !ownedKey.isEmpty else { return }

        var updatedProfile = profile ?? .starter
        let existingOwnedKeys = Set(updatedProfile.ownedMainShopItems.map(Self.normalizedCartKey))
        if !existingOwnedKeys.contains(ownedKey) {
            updatedProfile.ownedMainShopItems = Self.normalizedUnique(
                updatedProfile.ownedMainShopItems + [normalizedKey]
            )
            profile = updatedProfile
            saveProfile()

            Task(priority: .utility) {
                guard let session = await self.freshUserDataSession() else { return }
                try? await SupabaseProfileStateService.shared.upsertProfile(
                    userID: session.userID,
                    email: session.email,
                    displayName: updatedProfile.trimmedPreferredName ?? session.displayName,
                    authProvider: session.provider,
                    onboarded: isOnboarded,
                    lastOnboardingStep: lastOnboardingStep,
                    profile: updatedProfile,
                    accessToken: session.accessToken
                )
            }
        }

        Task {
            await refreshLatestPlanMainShopSnapshotIfNeeded(forceRebuild: true)
        }
    }

    func unmarkMainShopItemOwned(removalKey: String, for planID: UUID?) {
        let normalizedKey = Self.normalizedCartKey(removalKey)
        guard !normalizedKey.isEmpty else { return }

        var updatedProfile = profile ?? .starter
        updatedProfile.ownedMainShopItems.removeAll {
            Self.matchesOwnedMainShopItem($0, candidate: normalizedKey)
        }
        profile = updatedProfile
        saveProfile()

        Task(priority: .utility) {
            guard let session = await self.freshUserDataSession() else { return }
            try? await SupabaseProfileStateService.shared.upsertProfile(
                userID: session.userID,
                email: session.email,
                displayName: updatedProfile.trimmedPreferredName ?? session.displayName,
                authProvider: session.provider,
                onboarded: isOnboarded,
                lastOnboardingStep: lastOnboardingStep,
                profile: updatedProfile,
                accessToken: session.accessToken
            )
        }

        unhideMainShopItem(removalKey: normalizedKey, for: planID)
    }

    func isOwnedMainShopItem(_ value: String) -> Bool {
        guard let profile else { return false }
        let candidate = Self.normalizedCartKey(value)
        guard !candidate.isEmpty else { return false }

        return profile.ownedMainShopItems.contains { owned in
            Self.matchesOwnedMainShopItem(owned, candidate: candidate)
        }
    }

    func ownedMainShopItemKeys() -> Set<String> {
        Set(
            (profile?.ownedMainShopItems ?? [])
                .map(Self.normalizedCartKey)
                .filter { !$0.isEmpty }
        )
    }

    func mainShopRemovalKey(for itemName: String) -> String {
        Self.normalizedCartKey(itemName)
    }

    func correctMainShopItemName(originalName: String, correctedName: String) {
        let originalKey = Self.normalizedCartKey(originalName)
        let corrected = correctedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var plan = latestPlan, !originalKey.isEmpty, !corrected.isEmpty else { return }

        var groceries = plan.groceryItems
        var matchedItem = false
        for index in groceries.indices {
            let itemKey = Self.normalizedCartKey(groceries[index].name)
            let hasSourceMatch = groceries[index].sourceIngredients.contains {
                let sourceKey = Self.normalizedCartKey($0.ingredientName)
                return sourceKey == originalKey
                    || sourceKey.contains(originalKey)
                    || originalKey.contains(sourceKey)
            }
            guard itemKey == originalKey
                    || itemKey.contains(originalKey)
                    || originalKey.contains(itemKey)
                    || hasSourceMatch else {
                continue
            }
            groceries[index].name = corrected
            matchedItem = true
        }

        if !matchedItem {
            groceries.append(
                GroceryItem(
                    name: corrected,
                    amount: 1,
                    unit: "item",
                    estimatedPrice: 0
                )
            )
        }

        plan.groceryItems = groceries
        if var batches = plan.batches,
           let activeBatchID = plan.activeBatchID ?? self.activeBatchID,
           let activeIndex = batches.firstIndex(where: { $0.id == activeBatchID }) {
            batches[activeIndex].groceryItems = groceries
            plan.batches = batches
        }
        plan.mainShopSnapshot = nil
        plan.generatedAt = Date()
        lastLocalPrepMutationAt = .now
        updateCurrentPlanCache(with: plan, persistRemote: true)

        Task { [weak self] in
            guard let self else { return }
            _ = await self.refreshLatestPlanMainShopSnapshotIfNeeded(forceRebuild: true)
            await self.syncPrepMutationToAutomation(trigger: "cart_item_corrected", forceCartSync: true)
        }
    }

    private func saveHistory() {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(planHistory) else { return }
        UserDefaults.standard.set(data, forKey: historyStorageKey(for: activeHistoryUserID))
    }

    private func saveDeletedPrepBatchIDs() {
        guard let data = try? JSONEncoder().encode(deletedPrepBatchIDs.map(\.uuidString).sorted()) else {
            return
        }
        UserDefaults.standard.set(data, forKey: deletedPrepBatchIDsStorageKey(for: activeHistoryUserID))
    }

    private func saveCompletedMealPrepCycleCache() {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(completedMealPrepCycles) else { return }
        UserDefaults.standard.set(data, forKey: completedHistoryStorageKey(for: activeHistoryUserID))
    }

    private func saveAutomationStateCache() {
        let encoder = JSONEncoder()
        let key = automationStateStorageKey(for: activeHistoryUserID)
        guard let state = automationState,
              let data = try? encoder.encode(state) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(data, forKey: key)
    }

    private func savePendingCartSyncIntentCache() {
        let encoder = JSONEncoder()
        let key = pendingCartSyncIntentStorageKey(for: activeHistoryUserID)
        guard let intent = pendingCartSyncIntent,
              let data = try? encoder.encode(intent) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(data, forKey: key)
    }

    private func savePrepRecipeOverridesCache() {
        let encoder = JSONEncoder()
        let key = prepRecipeOverridesStorageKey(for: activeHistoryUserID)
        let persistedOverrides = prepRecipeOverrides.filter { !$0.recipe.isLegacySeedRecipe }
        guard !persistedOverrides.isEmpty,
              let data = try? encoder.encode(persistedOverrides) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(data, forKey: key)
    }

    private func saveRecurringPrepRecipesCache() {
        let encoder = JSONEncoder()
        let key = recurringPrepRecipesStorageKey(for: activeHistoryUserID)
        guard !recurringPrepRecipes.isEmpty,
              let data = try? encoder.encode(recurringPrepRecipes) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(data, forKey: key)
    }

    private func loadHiddenMainShopItems(for planID: UUID?) {
        guard let planID else {
            hiddenMainShopPlanID = nil
            hiddenMainShopItemKeys = []
            return
        }

        if hiddenMainShopPlanID == planID {
            return
        }

        hiddenMainShopPlanID = planID
        let defaults = UserDefaults.standard
        let key = hiddenMainShopStorageKey(for: activeHistoryUserID, planID: planID)
        let data = defaults.data(forKey: key)

        guard
            let data,
            let decoded = try? JSONDecoder().decode([String].self, from: data)
        else {
            hiddenMainShopItemKeys = []
            return
        }

        hiddenMainShopItemKeys = Set(decoded.map(Self.normalizedCartKey))
    }

    private func saveHiddenMainShopItems(for planID: UUID) {
        let encoder = JSONEncoder()
        let key = hiddenMainShopStorageKey(for: activeHistoryUserID, planID: planID)
        let data = try? encoder.encode(Array(hiddenMainShopItemKeys).sorted())
        UserDefaults.standard.set(data, forKey: key)
    }

    private func hiddenMainShopStorageKey(for userID: String?, planID: UUID) -> String {
        "\(hiddenMainShopItemsKeyPrefix)-\(userID ?? "guest")-\(planID.uuidString)"
    }

    private func loadHistory(for userID: String?) {
        let defaults = UserDefaults.standard
        let primaryKey = historyStorageKey(for: userID)
        let fallbackKeys = userID == nil
            ? [legacyHistoryKey].filter { $0 != primaryKey }
            : []
        let data = defaults.data(forKey: primaryKey)
            ?? fallbackKeys.compactMap { defaults.data(forKey: $0) }.first

        activeHistoryUserID = userID
        loadDeletedPrepBatchIDs(for: userID)

        guard let data,
              let decodedHistory = try? JSONDecoder().decode([MealPlan].self, from: data)
        else {
            planHistory = []
            latestPlan = nil
            activeBatchID = nil
            return
        }

        let migratedHistory = decodedHistory.map(\.withMigratedPublicMediaURLs)
        planHistory = migratedHistory
        latestPlan = migratedHistory.first
        activeBatchID = migratedHistory.first?.activeBatchID

        if migratedHistory != decodedHistory,
           let migratedData = try? JSONEncoder().encode(migratedHistory) {
            defaults.set(migratedData, forKey: primaryKey)
        }

        if defaults.data(forKey: primaryKey) == nil {
            defaults.set(data, forKey: primaryKey)
        }
    }

    private func loadDeletedPrepBatchIDs(for userID: String?) {
        guard let data = UserDefaults.standard.data(forKey: deletedPrepBatchIDsStorageKey(for: userID)),
              let values = try? JSONDecoder().decode([String].self, from: data)
        else {
            deletedPrepBatchIDs = []
            return
        }
        deletedPrepBatchIDs = Set(values.compactMap(UUID.init(uuidString:)))
    }

    private static func matchesOwnedMainShopItem(_ ownedValue: String, candidate: String) -> Bool {
        let owned = normalizedCartKey(ownedValue)
        let normalizedCandidate = normalizedCartKey(candidate)
        guard !owned.isEmpty, !normalizedCandidate.isEmpty else { return false }

        if owned == normalizedCandidate {
            return true
        }

        if owned.contains(normalizedCandidate) || normalizedCandidate.contains(owned) {
            return true
        }

        let ownedTokens = Set(owned.split(separator: " ").map(String.init))
        let candidateTokens = Set(normalizedCandidate.split(separator: " ").map(String.init))
        guard !ownedTokens.isEmpty, !candidateTokens.isEmpty else { return false }

        return ownedTokens.isSubset(of: candidateTokens) || candidateTokens.isSubset(of: ownedTokens)
    }

    private func loadCompletedMealPrepCycleCache(for userID: String?) {
        let defaults = UserDefaults.standard
        let primaryKey = completedHistoryStorageKey(for: userID)
        let data = defaults.data(forKey: primaryKey)

        guard let data,
              let decodedCycles = try? JSONDecoder().decode([MealPrepCompletedCycle].self, from: data)
        else {
            completedMealPrepCycles = []
            return
        }

        let migratedCycles = decodedCycles.map { cycle in
            var updated = cycle
            updated.plan = cycle.plan.withMigratedPublicMediaURLs
            return updated
        }
        completedMealPrepCycles = migratedCycles.sorted { $0.sortDate > $1.sortDate }

        if migratedCycles != decodedCycles,
           let migratedData = try? JSONEncoder().encode(migratedCycles) {
            defaults.set(migratedData, forKey: primaryKey)
        }

        if defaults.data(forKey: primaryKey) == nil {
            defaults.set(data, forKey: primaryKey)
        }
    }

    private func loadAutomationStateCache(for userID: String?) {
        let defaults = UserDefaults.standard
        let primaryKey = automationStateStorageKey(for: userID)
        guard let data = defaults.data(forKey: primaryKey),
              let decoded = try? JSONDecoder().decode(MealPrepAutomationState.self, from: data)
        else {
            automationState = nil
            return
        }

        automationState = decoded
    }

    private func loadPendingCartSyncIntentCache(for userID: String?) {
        let defaults = UserDefaults.standard
        let primaryKey = pendingCartSyncIntentStorageKey(for: userID)
        guard let data = defaults.data(forKey: primaryKey),
              let decoded = try? JSONDecoder().decode(PendingCartSyncIntent.self, from: data)
        else {
            pendingCartSyncIntent = nil
            return
        }

        pendingCartSyncIntent = decoded
    }

    private func loadPrepRecipeOverridesCache(for userID: String?) {
        let defaults = UserDefaults.standard
        let primaryKey = prepRecipeOverridesStorageKey(for: userID)
        guard let data = defaults.data(forKey: primaryKey),
              let decoded = try? JSONDecoder().decode([PrepRecipeOverride].self, from: data)
        else {
            prepRecipeOverrides = []
            return
        }

        prepRecipeOverrides = decoded.filter { !$0.recipe.isLegacySeedRecipe }
    }

    private func loadRecurringPrepRecipesCache(for userID: String?) {
        let defaults = UserDefaults.standard
        let primaryKey = recurringPrepRecipesStorageKey(for: userID)
        guard let data = defaults.data(forKey: primaryKey),
              let decoded = try? JSONDecoder().decode([RecurringPrepRecipe].self, from: data)
        else {
            recurringPrepRecipes = []
            return
        }

        recurringPrepRecipes = decoded.sorted { $0.sortDate > $1.sortDate }
    }

    private func historyStorageKey(for userID: String?) -> String {
        "\(historyKeyPrefix)-\(userID ?? "guest")"
    }

    private func deletedPrepBatchIDsStorageKey(for userID: String?) -> String {
        "\(deletedPrepBatchIDsKeyPrefix)-\(userID ?? "guest")"
    }

    private func completedHistoryStorageKey(for userID: String?) -> String {
        "\(completedHistoryKeyPrefix)-\(userID ?? "guest")"
    }

    private func automationStateStorageKey(for userID: String?) -> String {
        "\(automationStateKeyPrefix)-\(userID ?? "guest")"
    }

    private func pendingCartSyncIntentStorageKey(for userID: String?) -> String {
        "\(pendingCartSyncIntentKeyPrefix)-\(userID ?? "guest")"
    }

    private func prepRecipeOverridesStorageKey(for userID: String?) -> String {
        "\(prepRecipeOverridesKeyPrefix)-\(userID ?? "guest")"
    }

    private func recurringPrepRecipesStorageKey(for userID: String?) -> String {
        "\(recurringPrepRecipesKeyPrefix)-\(userID ?? "guest")"
    }

    private func grocerySourceRefreshFingerprint(for plan: MealPlan?) -> String? {
        guard let plan else { return nil }
        let missingSourceCount = plan.groceryItems.reduce(into: 0) { count, item in
            if item.sourceIngredients.isEmpty {
                count += 1
            }
        }
        guard missingSourceCount > 0 else { return nil }
        return "\(plan.id.uuidString)::\(plan.groceryItems.count)::\(missingSourceCount)"
    }

    private static func normalizedCartKey(_ value: String) -> String {
        value
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .split(separator: " ")
            .filter { !$0.isEmpty }
            .map(String.init)
            .joined(separator: " ")
    }

    private static func normalizedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var unique: [String] = []

        for value in values {
            let normalized = normalizedCartKey(value)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            unique.append(normalized)
        }

        return unique
    }

    private func loadBestPersistedAuthSession() -> AuthSession? {
        let decoder = JSONDecoder()
        let rawCandidates: [(Data, Int)] = [
            loadAuthSessionFromKeychain().map { ($0, 0) },
            UserDefaults.standard.data(forKey: authSessionKey).map { ($0, 1) },
        ].compactMap { $0 }

        return rawCandidates
            .compactMap { data, sourcePriority -> PersistedAuthSessionCandidate? in
                guard let session = try? decoder.decode(AuthSession.self, from: data) else {
                    return nil
                }
                return PersistedAuthSessionCandidate(session: session, sourcePriority: sourcePriority)
            }
            .sorted(by: isBetterPersistedAuthSession)
            .first?
            .session
    }

    private func isBetterPersistedAuthSession(
        _ lhs: PersistedAuthSessionCandidate,
        than rhs: PersistedAuthSessionCandidate
    ) -> Bool {
        let lhsRefresh = hasRefreshToken(lhs.session)
        let rhsRefresh = hasRefreshToken(rhs.session)
        if lhsRefresh != rhsRefresh {
            return lhsRefresh
        }

        let lhsUsableAccess = isAccessTokenUsable(accessTokenString(for: lhs.session))
        let rhsUsableAccess = isAccessTokenUsable(accessTokenString(for: rhs.session))
        if lhsUsableAccess != rhsUsableAccess {
            return lhsUsableAccess
        }

        let lhsHasAccess = !accessTokenString(for: lhs.session).isEmpty
        let rhsHasAccess = !accessTokenString(for: rhs.session).isEmpty
        if lhsHasAccess != rhsHasAccess {
            return lhsHasAccess
        }

        if lhs.session.signedInAt != rhs.session.signedInAt {
            return lhs.session.signedInAt > rhs.session.signedInAt
        }

        return lhs.sourcePriority < rhs.sourcePriority
    }

    private func hasRefreshToken(_ session: AuthSession) -> Bool {
        !(session.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
    }

    private func accessTokenString(for session: AuthSession) -> String {
        session.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func saveAuthSessionToKeychain(_ data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: authKeychainService,
            kSecAttrAccount as String: authKeychainAccount,
        ]

        SecItemDelete(query as CFDictionary)

        let addQuery: [String: Any] = query.merging([
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { _, new in new }

        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private func loadAuthSessionFromKeychain() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: authKeychainService,
            kSecAttrAccount as String: authKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private func deleteAuthSessionFromKeychain() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: authKeychainService,
            kSecAttrAccount as String: authKeychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func shouldPurgePersistedPlan(_ history: [MealPlan]) -> Bool {
        history.contains(where: { plan in
            !isUsablePersistedPlan(plan)
        })
    }

    private func usablePersistedPlans(from history: [MealPlan]) -> [MealPlan] {
        history.filter(isUsablePersistedPlan)
    }

    private func planApplyingDeletedPrepBatches(_ inputPlan: MealPlan) -> MealPlan? {
        let planDeletedBatchIDs = Set(inputPlan.deletedBatchIDs ?? [])
        let allDeletedBatchIDs = deletedPrepBatchIDs.union(planDeletedBatchIDs)
        guard !allDeletedBatchIDs.isEmpty,
              let existingBatches = inputPlan.batches,
              !existingBatches.isEmpty
        else {
            return inputPlan
        }

        let remainingBatches = existingBatches.filter { !allDeletedBatchIDs.contains($0.id) }
        guard remainingBatches.count != existingBatches.count else {
            var plan = inputPlan
            plan.deletedBatchIDs = Array(allDeletedBatchIDs).sorted { $0.uuidString < $1.uuidString }
            return plan
        }
        guard !remainingBatches.isEmpty else { return nil }

        var plan = inputPlan
        plan.batches = remainingBatches
        plan.deletedBatchIDs = Array(allDeletedBatchIDs).sorted { $0.uuidString < $1.uuidString }
        let preferredBatchID = plan.activeBatchID.flatMap { activeID in
            remainingBatches.contains(where: { $0.id == activeID }) ? activeID : nil
        } ?? remainingBatches.first?.id
        plan.activeBatchID = preferredBatchID
        return planMirroringPrimeBatch(plan, preferredBatchID: preferredBatchID)
    }

    private func plansPreservingRichestKnownBatches(_ plans: [MealPlan]) -> [MealPlan] {
        guard let latestPlan = plans.first,
              let richestBatchPlan = plans
              .filter({ $0.id == latestPlan.id })
              .max(by: { lhs, rhs in
                  prepBatchStructureScore(for: lhs) < prepBatchStructureScore(for: rhs)
              })
        else {
            return plans
        }

        let repairedLatestPlan = planPreservingKnownPrepBatches(latestPlan, from: richestBatchPlan)
        guard repairedLatestPlan != latestPlan else { return plans }
        return [repairedLatestPlan] + plans.dropFirst()
    }

    private func isUsablePersistedPlan(_ plan: MealPlan) -> Bool {
        let persistedRecipes = persistedPrepRecipes(in: plan)
        guard !persistedRecipes.isEmpty else { return false }
        return !persistedRecipes.contains(where: { recipe in
            recipe.recipe.isLegacySeedRecipe || recipe.recipe.isKnownSampleRecipe
        })
    }

    private func hasPersistablePrepContent(_ plan: MealPlan) -> Bool {
        !persistedPrepRecipes(in: plan).isEmpty
    }

    private func persistedPrepRecipes(in plan: MealPlan) -> [PlannedRecipe] {
        if let batches = plan.batches, !batches.isEmpty {
            return batches.flatMap(\.recipes)
        }
        return plan.recipes
    }

    private func recordCompletedMealPrepCycleIfNeeded(for plan: MealPlan) async {
        guard let session = await freshUserDataSession() else { return }
        guard !completedMealPrepCycles.contains(where: { $0.planID == plan.id }) else { return }

        let completedCycle = MealPrepCompletedCycle(
            id: UUID(),
            userID: session.userID,
            planID: plan.id,
            plan: plan,
            completedAt: ISO8601DateFormatter().string(from: Date())
        )

        completedMealPrepCycles.removeAll { $0.planID == plan.id }
        completedMealPrepCycles.insert(completedCycle, at: 0)
        if completedMealPrepCycles.count > 12 {
            completedMealPrepCycles = Array(completedMealPrepCycles.prefix(12))
        }
        saveCompletedMealPrepCycleCache()

        Task(priority: .utility) {
            try? await SupabaseMealPrepCycleCompletionService.shared.upsertMealPrepCycleCompletion(
                userID: session.userID,
                cycle: completedCycle,
                accessToken: session.accessToken
            )
        }
    }
}

private struct SharedAuthSessionRecord: Codable {
    let userID: String
    let accessToken: String?
    let shareImportAuthorization: String?
    let shareImportAuthorizationExpiresAt: Date?
}
