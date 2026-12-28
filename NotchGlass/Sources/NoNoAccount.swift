import CryptoKit
import Foundation
import IOKit
import AppKit

/// What the app tells nono about a request besides the request itself: which
/// part of the app sent it, which user action it belongs to, and the app
/// version.
///
/// Sent to nono only — `Provider.extraHeaders` attaches these for `.nono` and
/// for no other provider — and none of it is content. The gateway stores the
/// three values next to the token counts (notch.website/privacy, "nono").
///
/// Carried as a task-local so it reaches the request without threading a
/// parameter through every `stream…` signature: the entry point binds it
/// around the call that creates the stream, and the stream's own task inherits
/// it. Unbound means `unknown`.
struct NoNoRequestContext: Sendable {
    /// Which part of the app sent the request. The gateway accepts any short
    /// identifier, so a new value needs no server change.
    var surface: String
    /// One per user action. An answer that takes three tool rounds is three
    /// requests with the same id, so the gateway can count it as one turn.
    var turnID = UUID()

    /// A question typed into the notch panel.
    static let ask = "ask"
    /// A saved prompt shortcut, run in the panel or in its pointer window.
    static let shortcut = "shortcut"
    /// The Force Touch selection popup.
    static let forceTouch = "forceTouch"
    /// A follow-up or regenerate in a detached conversation window.
    static let window = "window"
    /// A message sent to the Notchi bot in Telegram (`TelegramBridge`).
    static let telegram = "telegram"
    /// A message sent to Notchi via Signal (`SignalBridge`).
    static let signal = "signal"
    /// A message sent to Notchi via Feishu / Lark (`FeishuBridge`).
    static let feishu = "feishu"
    /// A background task the main conversation started (`start_task`).
    static let task = "task"
    /// Background naming of a new prompt shortcut.
    static let naming = "naming"
    /// Background titling of a conversation thread.
    static let title = "title"
    /// Background summary of the main thread's older messages (`ThreadDigest`).
    static let digest = "digest"
    /// Background prediction of the user's next question in a thread.
    static let suggest = "suggest"
    /// The one-time read of past conversations for facts to remember.
    static let memory = "memory"

    /// Whether this request came from an external messaging channel (Telegram,
    /// Signal, …) that delivers its own notification to the user.
    var isExternalChannel: Bool {
        surface == Self.telegram || surface == Self.signal || surface == Self.feishu
    }

    @TaskLocal static var current: NoNoRequestContext?

    /// The headers for the request being built right now.
    static var headers: [String: String] {
        var headers = [
            "X-Notchi-Surface": current?.surface ?? "unknown",
            "X-Notchi-Version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String ?? "0",
        ]
        if let turn = current?.turnID { headers["X-Notchi-Turn-Id"] = turn.uuidString }
        if let device = DeviceIdentity.hash { headers["X-Notchi-Device"] = device }
        return headers
    }
}

/// This Mac, as the gateway knows it: a SHA-256 of the hardware UUID, never the
/// UUID itself. The gateway starts the license trial from the first time it saw
/// this id, so reinstalling does not start a new one (`backend/src/license.ts`).
enum DeviceIdentity {
    static let hash: String? = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let uuid = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString,
                                                         kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String, !uuid.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data("notchi-device-v1:\(uuid)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }()
}

/// The client half of nono's billing: getting a token, reading what credit is
/// left, and handing the user off to Stripe to buy more.
///
/// Nothing spendable is compiled into the app. On first use this asks the
/// gateway for a token and stores it in `UserDefaults` like every other key
/// (`APIKeyStore`); the gateway hands out an account with no credit behind it, so the
/// token is worth nothing until a payment puts some there. That is the whole
/// reason registration can be an open endpoint — see the gateway's `client.ts`.
///
/// Card details never reach this process. Checkout and the billing portal are
/// pages Stripe hosts; the app only opens a URL the gateway produced.
@MainActor
final class NoNoAccount: ObservableObject {
    /// The model the app's own background work runs on (the `title`,
    /// `suggest`, `naming` and `memory` surfaces). The gateway does not bill
    /// those surfaces on this model (`isFreeBackground` in `backend/src/index.ts`).
    static let backgroundModel = "auto-us"
    /// The most characters the gateway takes in one unbilled request
    /// (`FREE_BACKGROUND_MAX_PROMPT_CHARS` in `backend/src/index.ts`).
    static let unbilledPromptLimit = 48_000

    static let shared = NoNoAccount()

    /// What the gateway says about this account. `nil` until the first refresh
    /// lands — the difference between "no plan" and "not asked yet" matters to
    /// what the settings row draws.
    @Published private(set) var snapshot: Snapshot? {
        didSet {
            if snapshot?.survey?.status == "pending" { SettingsNewMarks.surveyWaited = true }
        }
    }
    @Published private(set) var phase: Phase = .idle
    /// Dollars granted this process that the wallet card has not yet shown.
    /// Zero when this launch did not receive a gift, or after the notice is dismissed.
    @Published private(set) var justGrantedUSD: Double = 0
    /// The newest gift counted in `justGrantedUSD`: the prompt's grant chip
    /// shows its name and its own amount.
    @Published private(set) var justGranted: BalanceLine?

    private static let seenGiftsKey = "NotchiSeenGiftIDs"
    /// Gifts dated before this are from an earlier launch, not this one.
    private let sessionStart = Date()

    enum Phase: Equatable {
        case idle
        /// A request is in flight. Carries what it is, so the row can say
        /// "Connecting…" rather than showing a bare spinner.
        case working(Work)
        case failed(String)

        enum Work: Equatable {
            case registering, checkout, portal
            /// Stripe has the browser and the payment has not come back yet.
            /// Distinct from `checkout` because it outlasts the request that
            /// opened the page — and while it holds, the buy button must not be
            /// offered again.
            case awaitingPayment
        }
    }

    // MARK: - Wire types

    struct Snapshot: Decodable, Equatable {
        var accountId: String
        var credit: Credit
        var availableUSD: Double
        var limits: Limits

        struct Credit: Decodable, Equatable {
            /// Cumulative dollars ever bought, what has been consumed, and the
            /// difference. `remainingUSD` is the headline: bought leftover plus
            /// unexpired gift. `grantedUSD` / `usedUSD` stay the bought figures.
            var grantedUSD: Double
            var usedUSD: Double
            var remainingUSD: Double
            /// Milliseconds since the epoch, or nil if nothing has ever been
            /// bought. The one date a prepaid wallet has.
            var lastToppedUpAt: Double?
        }

        /// Operator-given credit that lapses. `null` on the wire when none is
        /// left unexpired. `remainingUSD` is what of it can still spend;
        /// `expiresAt` is when the soonest of it lapses.
        struct Gift: Decodable, Equatable {
            var remainingUSD: Double
            var expiresAt: Double?
        }

        var gift: Gift?

        /// The About pane's survey. `null` on the wire while none runs.
        /// `status` is `none`, `pending`, `approved` or `declined`.
        struct Survey: Decodable, Equatable {
            var status: String
            var amountUSD: Double
        }

        var survey: Survey?

        /// The Notchi license (`NotchiLicense`). Missing from a gateway older
        /// than the license.
        /// Kept on disk by `NotchiLicense`, so a Mac offline at launch is
        /// locked or not as it was when last online.
        struct License: Codable, Equatable {
            /// The gateway's switch. False hides every license surface.
            var live: Bool
            var priceUSD: Double
            /// ISO 8601. Accounts registered before it need no purchase.
            var freeBefore: String?
            /// `active`, `included`, `trial` or `none`.
            var status: String
            var source: String?
            var key: String?
            /// Milliseconds since the epoch: when it was bought or given.
            var issuedAt: Double?
            /// ISO 8601: when the trial ends or ended. Nil without one.
            var trialEndsAt: String?
            var trialDays: Int?
            /// How many Macs the key is active on, of `maxDevices`. Nil without a key.
            var devicesUsed: Int?
            var maxDevices: Int?
            /// What a checkout costs this account now: 0 while it claims its
            /// license before the cutoff.
            var checkoutPriceUSD: Double?
            /// ISO 8601: until when the claim checkout is free. Nil otherwise.
            var claimUntil: String?
            /// ISO 8601: when this account or its Mac was first seen.
            var registeredAt: String?
        }

        var license: License?

        struct Limits: Decodable, Equatable {
            /// The ceiling actually in force today, not the configured floor —
            /// the gateway resolves that before sending it.
            var dailySpendCapUSD: Double
            var daySpentUSD: Double
            var maxRequestsPerMinute: Int
        }

        /// Whether this account has ever bought credit. Not the same as having
        /// some left: someone who bought $5 and spent it is a customer with an
        /// empty wallet, and the row says "Out of credit" rather than offering
        /// them the first-purchase copy again.
        var hasEverPaid: Bool { credit.grantedUSD > 0 }

        var isEmpty: Bool { credit.remainingUSD <= 0 }

        /// Blocked by today's ceiling rather than by an empty wallet. Two
        /// different problems: one is fixed by waiting, the other by paying,
        /// and telling someone with $18 left to buy more would be wrong.
        var cappedForToday: Bool {
            !isEmpty && limits.daySpentUSD >= limits.dailySpendCapUSD
        }

        var lastToppedUp: Date? {
            guard let ms = credit.lastToppedUpAt, ms > 0 else { return nil }
            return Date(timeIntervalSince1970: ms / 1000)
        }

        var hasGift: Bool { (gift?.remainingUSD ?? 0) > 0 }

        var giftExpires: Date? {
            guard let ms = gift?.expiresAt, ms > 0 else { return nil }
            return Date(timeIntervalSince1970: ms / 1000)
        }
    }

    private struct Registration: Decodable { let token: String }
    private struct Redirect: Decodable { let url: String; let amountUSD: Double? }
    private struct Failure: Decodable {
        struct Body: Decodable { let message: String?; let code: String? }
        let error: Body
    }

    // MARK: - Reading

    var token: String { APIKeyStore.stored(for: .nono) }
    var hasToken: Bool { !token.isEmpty }

    /// Ask the gateway for a token if this install has none, then read the
    /// account. Safe to call on every appearance of the settings pane: it
    /// returns at once while a request or refresh is running.
    func load() async {
        if case .working = phase { return }
        if refreshInFlight { return }
        if !hasToken {
            await register()
            guard hasToken else { return }
        }
        await refresh()
    }

    func register() async {
        phase = .working(.registering)
        do {
            let response: Registration = try await post("/register", body: [:], authorized: false)
            APIKeyStore.save(response.token, for: .nono)
            phase = .idle
        } catch {
            phase = .failed(message(for: error))
        }
    }

    private var lastRefreshAt: Date?

    /// The refresh the panel runs each time it opens, so a grant sent while the
    /// app is running shows without a relaunch. At most once per 30 seconds.
    func refreshIfStale() async {
        guard hasToken else { return }
        if case .working = phase { return }
        if refreshInFlight { return }
        if let last = lastRefreshAt, Date().timeIntervalSince(last) < 30 { return }
        await refresh()
    }

    /// No view shows a refresh in progress, so it is tracked here rather than
    /// in `phase`: a published change re-runs the whole settings body, and a
    /// refresh starts on the frame Settings opens.
    private var refreshInFlight = false

    func refresh() async {
        guard hasToken else { return }
        lastRefreshAt = Date()
        refreshInFlight = true
        defer { refreshInFlight = false }
        do {
            var fresh: Snapshot = try await get("/me")
            if let status = demoSurveyStatus {
                fresh.survey = Snapshot.Survey(status: status, amountUSD: 5)
            }
            if fresh != snapshot { snapshot = fresh }
            ChatLoopManager.shared.creditSeen(remaining: fresh.credit.remainingUSD, bought: fresh.credit.grantedUSD)
            if phase != .idle { phase = .idle }
        } catch {
            phase = .failed(message(for: error))
            return
        }
        await refreshJustGranted()
    }

    /// `/v1/me` only says whether any gift is live, so the ids come from
    /// `/v1/balances`. The card shows only what landed this launch, not the
    /// leftover of earlier grants.
    private func refreshJustGranted() async {
        guard snapshot?.hasGift == true else { return }
        guard let lines = try? await loadBalances() else { return }
        let now = Date()
        let gifts = lines.filter {
            $0.kind == .gift && ($0.expiresDate.map { $0 > now } ?? true)
        }
        var known = Set(UserDefaults.standard.stringArray(forKey: Self.seenGiftsKey) ?? [])
        let fresh: [BalanceLine]
        if known.isEmpty {
            // First observation on this install: an older grant must not pop
            // just because its id was never stored. Only a gift dated around
            // this process counts as this launch's.
            let floor = sessionStart.addingTimeInterval(-30)
            fresh = gifts.filter { $0.date >= floor }
        } else {
            fresh = gifts.filter { !known.contains($0.id) }
        }
        let amount = fresh.reduce(0) { $0 + $1.amountUSD }
        if amount > 0.0000005 {
            justGrantedUSD += amount
            justGranted = fresh.max { $0.at < $1.at }
        }
        for gift in gifts { known.insert(gift.id) }
        UserDefaults.standard.set(Array(known), forKey: Self.seenGiftsKey)
    }

    /// Debug aid for NOTCH_DEMO_GIFT: show the grant chip as if a gift had
    /// landed this launch. No effect in normal use.
    func seedDemoGrant(title: String?, amountUSD: Double) {
        justGrantedUSD = amountUSD
        justGranted = BalanceLine(id: "demo", kind: .gift, title: title,
                                  amountUSD: amountUSD, expiresAt: nil,
                                  at: Date().timeIntervalSince1970 * 1000)
    }

    /// The prompt's grant chip was tapped: hide it, and have the wallet card
    /// start its figure at the balance before the grant so it rolls up to the
    /// current one. The gift stays on the balance.
    func claimGrant() {
        if let remaining = snapshot?.credit.remainingUSD {
            let from = remaining - justGrantedUSD
            rollFromUSD = from < 0.01 ? 0 : from
        }
        justGrantedUSD = 0
        justGranted = nil
    }

    /// The figure the wallet card starts from after `claimGrant`. Nil once the
    /// card has rolled to the current balance.
    @Published private(set) var rollFromUSD: Double?

    func finishGrantRoll() {
        rollFromUSD = nil
    }

    /// One settled request against this wallet, as `/v1/usage` returns it.
    struct UsageLine: Decodable, Identifiable, Equatable {
        var requestId: String
        var at: Double
        var model: String
        var promptTokens: Int?
        /// The part of `promptTokens` served from the upstream's cache, billed
        /// at the cached rate. `nil` on a model with one input rate.
        var cachedTokens: Int?
        var completionTokens: Int?
        var billedUSD: Double?
        /// Which part of the app sent the request (`NoNoRequestContext`).
        /// `nil` on lines the gateway wrote before it kept this.
        var surface: String?

        var id: String { requestId }

        /// The label for a request the app made on its own, not for a question
        /// the user asked: the surface itself, untranslated. `nil` for the
        /// user's own requests.
        var backgroundLabel: String? {
            switch surface {
            case NoNoRequestContext.suggest, NoNoRequestContext.title,
                 NoNoRequestContext.naming, NoNoRequestContext.memory:
                return surface
            default: return nil
            }
        }

        var date: Date { Date(timeIntervalSince1970: at / 1000) }
    }

    private struct UsagePage: Decodable {
        var data: [UsageLine]
    }

    /// Newest first. Does not touch `phase`: the wallet card must not spin
    /// because the usage page asked for a list.
    func loadUsage(limit: Int = 100) async throws -> [UsageLine] {
        guard hasToken else { return [] }
        let page: UsagePage = try await get("/usage?limit=\(limit)")
        return page.data
    }

    /// One credit as `/v1/balances` returns it. `amountUSD` is the original amount.
    struct BalanceLine: Decodable, Identifiable, Equatable {
        enum Kind: String, Decodable, Equatable {
            case gift, purchase
        }

        var id: String
        var kind: Kind
        /// A gift's name, set by the operator per campaign. Nil on a purchase
        /// and on gifts from before names existed, which are welcome gifts.
        var title: String?
        var amountUSD: Double
        var expiresAt: Double?
        var at: Double

        var date: Date { Date(timeIntervalSince1970: at / 1000) }
        var expiresDate: Date? {
            guard let ms = expiresAt, ms > 0 else { return nil }
            return Date(timeIntervalSince1970: ms / 1000)
        }
    }

    private struct BalancesPage: Decodable {
        var data: [BalanceLine]
    }

    func loadBalances() async throws -> [BalanceLine] {
        guard hasToken else { return [] }
        let page: BalancesPage = try await get("/balances")
        return page.data
    }

    // MARK: - Stripe hand-off

    /// The bounds the gateway enforces on one purchase. Mirrored here so the
    /// stepper cannot offer a figure the server will refuse; the server is still
    /// the authority, and a mismatch surfaces as its own error message.
    static let minimumTopUpUSD: Double = 1
    static let maximumTopUpUSD: Double = 200

    /// Open Stripe's hosted checkout for `amountUSD`. The credit is not there
    /// when this returns — it arrives when Stripe's webhook reaches the gateway
    /// — so the caller polls afterwards rather than assuming success.
    func buyCredit(amountUSD: Double) async {
        let clamped = min(Self.maximumTopUpUSD, max(Self.minimumTopUpUSD, amountUSD))
        await openHostedPage("/billing/topup", work: .checkout, body: ["amountUSD": clamped])
    }

    /// Open Stripe's billing portal: the receipts, and the card on file.
    func manageBilling() async {
        await openHostedPage("/billing/portal", work: .portal)
    }

    private func openHostedPage(_ path: String, work: Phase.Work, body: [String: Any] = [:]) async {
        guard hasToken else { return }
        phase = .working(work)
        do {
            let redirect: Redirect = try await send(checkoutRequest(path, body: body))
            guard let url = URL(string: redirect.url) else {
                phase = .failed(L("nono.error.badRedirect"))
                return
            }
            NSWorkspace.shared.open(url)
            // Checkout keeps the busy state after the browser opens: the
            // payment happens over there, and a buy button that comes back the
            // instant the tab appears is an invitation to pay twice.
            phase = work == .checkout ? .working(.awaitingPayment) : .idle
        } catch {
            phase = .failed(message(for: error))
        }
    }

    /// Poll for the credit landing after checkout.
    ///
    /// Stripe redirects the browser the moment the payment clears, but the
    /// webhook that credits the wallet is a separate delivery and lands a beat
    /// later. Without this the user comes back to a pane that still shows the
    /// old balance, having just paid.
    ///
    /// The test is the bought total (`credit.grantedUSD`) rising above what it
    /// was before checkout. Not "has any credit": a repeat purchase is the
    /// normal case, and the wallet already had money in it. Not `remainingUSD`
    /// either: that includes gifts, and a welcome gift landing on the first poll
    /// would end the wait before the card was charged.
    ///
    /// A checkout that never opened has nothing to wait for, and the failure it
    /// left in `phase` stays on screen.
    func awaitCredit(boughtAbove previousUSD: Double, timeout: TimeInterval = 90) async {
        guard phase == .working(.awaitingPayment) else { return }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await reload()
            if let now = snapshot?.credit.grantedUSD, now > previousUSD + 0.0000005 {
                phase = .idle
                return
            }
        }
        // The timeout is not a verdict. The payment may still land a moment
        // later, and the row reads whatever `/v1/me` last said rather than
        // assuming failure.
        phase = .idle
        watchLateCredit()
    }

    private var lateCreditWatch: Task<Void, Never>?

    /// The payment outlasted `awaitCredit`. Loops paused for credit go on when
    /// it lands (`ChatLoopManager.creditSeen`), so the account is read every 30
    /// seconds for 15 minutes more, as long as one waits. After that the next
    /// refresh finds it.
    private func watchLateCredit() {
        lateCreditWatch?.cancel()
        lateCreditWatch = Task { [weak self] in
            for _ in 0..<30 {
                guard ChatLoopManager.shared.waitsForCredit else { return }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.reloadQuietly()
            }
        }
    }

    /// Refresh without disturbing a busy phase — used while waiting on Stripe,
    /// where `refresh()`'s own phase writes would clear the awaiting state and
    /// put the buy button back.
    private func reload() async {
        guard hasToken else { return }
        snapshot = try? await get("/me")
        if let snapshot { ChatLoopManager.shared.creditSeen(remaining: snapshot.credit.remainingUSD, bought: snapshot.credit.grantedUSD) }
    }

    // MARK: - License

    private struct LicenseCheckout: Decodable { let url: String }

    /// The Stripe checkout page for the license (`POST /v1/billing/license`).
    func openLicenseCheckout() async throws -> URL {
        if !hasToken { await register() }
        let redirect: LicenseCheckout = try await send(checkoutRequest("/billing/license", body: [:]))
        guard let url = URL(string: redirect.url) else { throw Failed.api(status: 502, code: "", message: L("nono.error.badRedirect")) }
        return url
    }

    /// Hold a license key on this account (`POST /v1/license/activate`).
    func activateLicense(_ key: String) async throws {
        if !hasToken { await register() }
        struct Activated: Decodable {}
        let _: Activated = try await post("/license/activate", body: ["key": key], authorized: true)
    }

    /// Stop holding the license on this account, freeing this Mac's place.
    func deactivateLicense() async throws {
        struct Deactivated: Decodable {}
        let _: Deactivated = try await post("/license/deactivate", body: [String: String](), authorized: true)
    }

    /// Re-read `/v1/me` without touching `phase`.
    func reloadQuietly() async {
        guard hasToken, let fresh: Snapshot = try? await get("/me") else { return }
        if fresh != snapshot { snapshot = fresh }
        ChatLoopManager.shared.creditSeen(remaining: fresh.credit.remainingUSD, bought: fresh.credit.grantedUSD)
    }

    /// The gateway's own words for a failed call, or the unreachable line.
    func describe(_ error: Error) -> String {
        message(for: error)
    }

    /// The gateway's error code for a failed call, or nil for a transport failure.
    func errorCode(_ error: Error) -> String? {
        guard case Failed.api(_, let code, _)? = error as? Failed, !code.isEmpty else { return nil }
        return code
    }

    /// What the wallet holds right now, gifts included.
    var remainingUSD: Double { snapshot?.credit.remainingUSD ?? 0 }

    // MARK: - Copy Sense

    /// Jev's verdict on one copied string (`POST /v1/sense`). `kind` is one of
    /// the gateway's `SENSE_KINDS`; `none` means copied only to paste.
    struct SenseVerdict: Decodable, Equatable {
        var kind: String
        var saveProbability: Double
    }

    /// Whether this account may use Jev at all: any account with a token. Free,
    /// no purchase needed.
    var canUseRemoteSense: Bool { canDecide }

    /// Whether the decision calls (sense, react, link check, follow-up) can
    /// run: through Jev on the gateway with a token, when the user picked
    /// Notchi, or on the user's own key or endpoint once it is set up. An own
    /// choice that is not set up runs nothing: it never falls back to the gateway.
    var canDecide: Bool { DecisionModel.usesOwn || (DecisionModel.usesGateway && hasToken) }

    /// Whether Copy Sense should ask Jev for this copy: the account qualifies
    /// and the user picked Jev in Settings.
    var usesRemoteSense: Bool { CopySenseEngine.current == .jev && canUseRemoteSense }

    /// Ask the gateway about one clip. Nil on any failure — the caller then uses
    /// the on-device classifier. The caller must have run `ClipPrivacy` first.
    func sense(_ text: String) async -> SenseVerdict? {
        guard usesRemoteSense else { return nil }
        if DecisionModel.usesOwn { return await OwnDecisionModel.sense(text) }
        // `purpose: memory` asks whether the copy could be useful later (to act
        // on or to know the person), not whether it looks like a note. A gateway
        // that predates it ignores the field and answers the note question.
        guard var request = try? jsonRequest("/sense", body: ["text": text, "purpose": "memory"],
                                             authorized: true) else { return nil }
        // A hint that arrives after this is no longer about the copy just made.
        request.timeoutInterval = 5
        return try? await jev("sense") { try await send(request) as SenseVerdict }
    }

    // MARK: - Reactions

    /// Jev's reaction to one sent chat message (`POST /v1/react`). `reaction`
    /// is one of the gateway's tapbacks; `none` means no reaction. `emoji` is
    /// the glyph for that tapback — a feeling, or the thing the message is
    /// about (a car, a cake). Older gateways omit the glyph.
    struct ReactVerdict: Decodable, Equatable {
        var reaction: String
        var probability: Double
        /// Glyph the gateway chose. Absent on older gateways; `emoji` then
        /// falls back to the original six names.
        private var glyph: String?

        init(reaction: String, probability: Double, emoji: String?) {
            self.reaction = reaction
            self.probability = probability
            self.glyph = emoji
        }

        enum CodingKeys: String, CodingKey {
            case reaction, probability
            case glyph = "emoji"
        }

        /// The emoji shown on the bubble, nil for `none` or an unknown name.
        var emoji: String? {
            if let glyph, Self.isTapback(glyph) { return glyph }
            switch reaction {
            case "thumbs_up": return "👍"
            case "heart":     return "❤️"
            case "laugh":     return "😂"
            case "exclaim":   return "‼️"
            case "sad":       return "😢"
            case "celebrate": return "🎉"
            default:          return nil
            }
        }

        /// A tapback is a short non-ASCII glyph. A name or a sentence in
        /// `emoji` is not shown.
        private static func isTapback(_ text: String) -> Bool {
            let scalars = Array(text.unicodeScalars)
            guard (1...16).contains(scalars.count) else { return false }
            return scalars.allSatisfy { $0.value > 127 }
        }
    }

    /// Send the survey answers (`POST /v1/survey`), then read the account so
    /// the About row shows the review status. An account that already answered
    /// gets 409, which is the same outcome.
    /// Debug aid: NOTCH_DEMO_SURVEY=none|pending|approved poses the survey's status
    /// without touching the account. `flow` starts at `none`; submitting sends
    /// nothing, shows `pending`, and turns `approved` 20 seconds later. No effect
    /// in normal use.
    private var demoSurveyStatus: String? = {
        let value = ProcessInfo.processInfo.environment["NOTCH_DEMO_SURVEY"]
        return value == "flow" ? "none" : value
    }()

    private func setDemoSurvey(_ status: String) {
        demoSurveyStatus = status
        snapshot?.survey = Snapshot.Survey(status: status, amountUSD: 5)
    }

    func submitSurvey(_ answers: [String: Any]) async throws {
        if demoSurveyStatus != nil {
            setDemoSurvey("pending")
            Task {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                setDemoSurvey("approved")
            }
            return
        }
        struct Accepted: Decodable {}
        do {
            let _: Accepted = try await post("/survey", body: answers, authorized: true)
        } catch Failed.api(status: 409, _, _) {
        }
        await refresh()
    }

    /// Ask the gateway for a reaction to `text`, with the assistant's previous
    /// reply as context. Free for every account with a token, no purchase
    /// needed. Nil on any failure. The caller must have run `ClipPrivacy` first.
    func react(to text: String, previous: String) async -> ReactVerdict? {
        if DecisionModel.usesOwn { return await OwnDecisionModel.react(to: text, previous: previous) }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        guard var request = try? jsonRequest("/react", body: ["text": text, "previous": previous],
                                             authorized: true) else { return nil }
        request.timeoutInterval = 5
        return try? await jev("react") { try await send(request) as ReactVerdict }
    }

    // MARK: - Link pre-check

    /// Jev's verdict on one web address (`POST /v1/linkcheck`). `verdict` is
    /// `open` or `warn`.
    struct LinkVerdict: Decodable, Equatable {
        var verdict: String
        var probability: Double
    }

    /// Ask the gateway whether `address` looks unsafe to open. Free for every
    /// account with a token. Nil on any failure; the caller then opens the link.
    func checkLink(_ address: String) async -> LinkVerdict? {
        if DecisionModel.usesOwn { return await OwnDecisionModel.checkLink(address) }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        guard var request = try? jsonRequest("/linkcheck", body: ["url": address],
                                             authorized: true) else { return nil }
        // The click is waiting on this.
        request.timeoutInterval = 3
        return try? await jev("linkcheck") { try await send(request) as LinkVerdict }
    }

    // MARK: - Locate

    /// Jev's answer for one step of `mac_control action=run` (`POST /v1/locate`).
    /// `index` is the chosen candidate's number, `present` the probability
    /// that a candidate is the step's control, `confidence` the pick's; `done`
    /// the probability that the window shows the previous step worked. Each is
    /// nil when the request did not ask it.
    struct LocateVerdict: Decodable, Equatable {
        var index: Int?
        var present: Double?
        var confidence: Double?
        var done: Double?
        var asksClick: Double?
    }

    /// One question over the window as it is now: which candidate is the
    /// step's control (`target`), and whether the previous step worked
    /// (`previous`). Free for every account with a token. Nil on any failure.
    func locate(_ q: MacControlLocate.Question) async -> LocateVerdict? {
        if DecisionModel.usesOwn { return await OwnDecisionModel.locate(q) }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        var body: [String: Any] = ["app": q.app, "window": q.window,
                                   "elements": q.elements.map { ["n": $0.n, "line": $0.line] }]
        if let target = q.target { body["target"] = target }
        if let message = q.message { body["message"] = message }
        if let previous = q.previous {
            body["previous"] = ["step": previous.step, "expect": previous.expect]
            body["text"] = q.text
        }
        guard var request = try? jsonRequest("/locate", body: body, authorized: true) else { return nil }
        // A step is waiting on this.
        request.timeoutInterval = 5
        return try? await jev("locate") { try await send(request) as LocateVerdict }
    }

    // MARK: - Drive

    /// Jev's answer for one iteration of `mac_control action=drive` (`POST /v1/drive`).
    struct DriveVerdict: Decodable, Equatable {
        var done: Double
        var canHandle: Double
        var index: Int?
        var confidence: Double?
    }

    /// One autonomous step decision: is the goal done, can Jev click one
    /// control right now, and which control number? Free for every account
    /// with a token. Nil on any failure.
    func drive(_ q: MacControlDrive.Question) async -> DriveVerdict? {
        if DecisionModel.usesOwn { return await OwnDecisionModel.drive(q) }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        let body: [String: Any] = [
            "app": q.app,
            "window": q.window,
            "goal": q.goal,
            "stop_when": q.stopWhen,
            "elements": q.elements.map { ["n": $0.n, "line": $0.line] },
            "text": q.text,
            "history": q.history,
        ]
        guard var request = try? jsonRequest("/drive", body: body, authorized: true) else { return nil }
        request.timeoutInterval = 5
        return try? await jev("drive") { try await send(request) as DriveVerdict }
    }

    // MARK: - Follow-up check

    /// Jev's verdict on whether an exchange is worth a predicted next question
    /// (`POST /v1/followup`). `verdict` is `suggest` or `skip`.
    struct FollowUpVerdict: Decodable, Equatable {
        var verdict: String
        var probability: Double
    }

    /// Ask the gateway whether the user is likely to keep going after
    /// `answer`. Free for every account with a token. Nil on any failure; the
    /// caller then generates the prediction anyway. The caller must have run
    /// `ClipPrivacy` first.
    func checkFollowUp(question: String, answer: String) async -> FollowUpVerdict? {
        if DecisionModel.usesOwn {
            return await OwnDecisionModel.checkFollowUp(question: question, answer: answer)
        }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        guard var request = try? jsonRequest("/followup", body: ["question": question, "answer": answer],
                                             authorized: true) else { return nil }
        request.timeoutInterval = 4
        return try? await jev("followup") { try await send(request) as FollowUpVerdict }
    }

    // MARK: - Status word

    /// Which short status fits what the bot is doing (`POST /v1/statusword`):
    /// a name in `StatusWords.all`.
    struct StatusWordPick: Decodable, Equatable {
        var word: String
    }

    /// Ask Jev for the status word for `step` of the answer to `message`. Nil
    /// on any failure, and with a custom decision endpoint. The caller must
    /// have run `ClipPrivacy` first.
    func statusWord(message: String, step: String) async -> StatusWordPick? {
        if DecisionModel.usesOwn { return await OwnDecisionModel.statusWord(message: message, step: step) }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        guard var request = try? jsonRequest("/statusword", body: ["text": message, "step": step],
                                             authorized: true) else { return nil }
        request.timeoutInterval = 3
        return try? await jev("statusword") { try await send(request) as StatusWordPick }
    }

    // MARK: - Context pick

    /// Which earlier exchanges a new message needs (`POST /v1/contextpick`):
    /// 0-based indices into `turns`.
    struct ContextPick: Decodable, Equatable {
        var keep: [Int]
        var probabilities: [Double]
    }

    /// Ask Jev which of `turns` (earlier exchanges, oldest first) are needed to
    /// understand `message`. Nil on any failure, and with a custom decision
    /// endpoint; the caller then picks by recency. The caller must have run
    /// `ClipPrivacy` first.
    func pickContext(message: String, turns: [String]) async -> ContextPick? {
        guard !turns.isEmpty else { return nil }
        if DecisionModel.current == .jevKey, !TypeSafeKey.value.isEmpty {
            return await TypeSafeJevClient.pickContext(message: message, turns: turns)
        }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        guard var request = try? jsonRequest("/contextpick", body: ["message": message, "turns": turns],
                                             authorized: true) else { return nil }
        request.timeoutInterval = 2.5
        return try? await jev("contextpick") { try await send(request) as ContextPick }
    }

    // MARK: - Agent routing

    /// One connected iMessage agent offered to Jev (`POST /v1/agentroute`).
    struct AgentRouteCandidate: Sendable, Equatable {
        var id: String
        var title: String
        var rule: String
        var hot: String?
    }

    /// Jev's routing verdict between Notchi and connected iMessage agents.
    struct AgentRouteVerdict: Decodable, Equatable, Sendable {
        var target: String
        var probability: Double
        var passthrough: Double
        var probabilities: [String: Double]
    }

    /// Ask Jev whether `message` should be handled by Notchi itself (`notchi`)
    /// or routed to one of the connected iMessage agents, and whether it can go
    /// verbatim (`passthrough`). Nil on any failure. The caller must have run
    /// `ClipPrivacy` first.
    func routeAgent(message: String, agents: [AgentRouteCandidate], recent: String? = nil) async -> AgentRouteVerdict? {
        guard !agents.isEmpty else { return nil }
        if DecisionModel.current == .jevKey, !TypeSafeKey.value.isEmpty {
            return await TypeSafeJevClient.routeAgent(message: message, agents: agents, recent: recent)
        }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        let wireAgents: [[String: Any]] = agents.map { agent in
            var entry: [String: Any] = ["id": agent.id, "title": agent.title, "rule": agent.rule]
            if let hot = agent.hot, !hot.isEmpty { entry["hot"] = hot }
            return entry
        }
        var body: [String: Any] = ["message": message, "agents": wireAgents]
        if let recent, !recent.isEmpty { body["recent"] = recent }
        guard var request = try? jsonRequest("/agentroute", body: body, authorized: true) else { return nil }
        request.timeoutInterval = 2.5
        return try? await jev("agentroute") { try await send(request) as AgentRouteVerdict }
    }

    // MARK: - Memory check

    /// Jev's verdict on whether an exchange holds something to keep or
    /// correct in memory (`POST /v1/memorycheck`). `verdict` is `keep` or `skip`.
    struct MemoryCheckVerdict: Decodable, Equatable {
        var verdict: String
        var probability: Double
    }

    /// Ask the gateway whether the round's memory pass is worth running.
    /// Free for every account with a token. Nil on any failure; the caller
    /// then runs the pass. The caller must have run `ClipPrivacy` first.
    func checkMemory(question: String, answer: String) async -> MemoryCheckVerdict? {
        if DecisionModel.usesOwn {
            return await OwnDecisionModel.checkMemory(question: question, answer: answer)
        }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        guard var request = try? jsonRequest("/memorycheck", body: ["question": question, "answer": answer],
                                             authorized: true) else { return nil }
        request.timeoutInterval = 4
        return try? await jev("memorycheck") { try await send(request) as MemoryCheckVerdict }
    }

    // MARK: - Proactive check

    /// Jev's verdict on a message the app is about to write on its own
    /// (`POST /v1/proactive`). `probability` is how likely the message is
    /// worth interrupting the user for; `ProactiveLevel.floor` reads it.
    struct ProactiveVerdict: Decodable, Equatable {
        var verdict: String
        var probability: Double
    }

    /// Ask whether `message` is worth sending now. `kind` is `reminder`,
    /// `event` or `followup`; `incoming` instead asks whether one item that just
    /// arrived is worth looking at before the next scheduled check, with
    /// `watching` as what Notchi follows for the user; `localTime` is the user's time now ("Thursday
    /// 14:05"); `sentToday` is how many proactive messages the last 24 hours
    /// already had. Nil on any failure; the caller then sends. The caller
    /// must have run `ClipPrivacy` first.
    func checkProactive(kind: String, message: String, localTime: String,
                        sentToday: Int, watching: String = "") async -> ProactiveVerdict? {
        if DecisionModel.usesOwn {
            return await OwnDecisionModel.checkProactive(kind: kind, message: message, localTime: localTime,
                                                         sentToday: sentToday, watching: watching)
        }
        guard DecisionModel.usesGateway, hasToken else { return nil }
        var body: [String: Any] = ["kind": kind, "message": message,
                                   "local_time": localTime, "sent_today": sentToday]
        if kind == "incoming" { body["watching"] = String(watching.prefix(1000)) }
        guard var request = try? jsonRequest("/proactive", body: body, authorized: true) else { return nil }
        request.timeoutInterval = 4
        return try? await jev("proactive") { try await send(request) as ProactiveVerdict }
    }

    // MARK: - Web search

    /// One result of `POST /v1/search`.
    struct SearchResult: Decodable, Sendable {
        var title: String
        var url: String
        var description: String
        var date: String?
    }

    private struct SearchResults: Decodable {
        var results: [SearchResult]
    }

    /// Run one web search on the gateway (`POST /v1/search`), billed to this
    /// account per search. Throws `SearchServiceError` on any failure.
    func search(_ query: String) async throws -> [SearchResult] {
        guard hasToken else { throw SearchServiceError(service: "Notchi", detail: L("nono.error.unreachable")) }
        var request = try jsonRequest("/search", body: ["query": query], authorized: true)
        request.timeoutInterval = 20
        for (field, value) in NoNoRequestContext.headers { request.setValue(value, forHTTPHeaderField: field) }
        do {
            let decoded: SearchResults = try await send(request)
            return decoded.results
        } catch Failed.api(let status, _, let message) {
            throw SearchServiceError(service: "Notchi", detail: message.isEmpty ? "HTTP \(status)" : message)
        } catch {
            throw SearchServiceError(service: "Notchi", detail: error.localizedDescription)
        }
    }

    // MARK: - Social search

    /// One result of `POST /v1/social`.
    struct SocialResult: Decodable, Sendable {
        var title: String
        var url: String
        var text: String
        var author: String?
        var date: String?
        var stats: [String: Double]
    }

    private struct SocialResults: Decodable {
        var results: [SocialResult]
    }

    struct SocialSearchFailure: Error, Sendable {
        let status: Int?
        let message: String
    }

    /// Search posts and videos on one platform through the gateway
    /// (`POST /v1/social`). Free to the user. Throws `SocialSearchFailure`.
    func socialSearch(platform: String, query: String) async throws -> [SocialResult] {
        if !hasToken { await register() }
        guard hasToken else { throw SocialSearchFailure(status: nil, message: L("nono.error.unreachable")) }
        var request = try jsonRequest("/social", body: ["platform": platform, "query": query], authorized: true)
        // Monid runs take 6 to 60 seconds.
        request.timeoutInterval = 90
        for (field, value) in NoNoRequestContext.headers { request.setValue(value, forHTTPHeaderField: field) }
        do {
            let decoded: SocialResults = try await send(request)
            return decoded.results
        } catch Failed.api(let status, _, let message) {
            throw SocialSearchFailure(status: status, message: message.isEmpty ? "HTTP \(status)" : message)
        } catch {
            throw SocialSearchFailure(status: nil, message: error.localizedDescription)
        }
    }

    // MARK: - Transport

    /// The gateway's API root — the chat endpoint minus its method path, so the
    /// local-development override in `Provider.nonoEndpoint` carries over here
    /// rather than being configured twice.
    private var base: String {
        let endpoint = Provider.nonoEndpoint
        guard let range = endpoint.range(of: "/chat/completions", options: .backwards) else { return endpoint }
        return String(endpoint[endpoint.startIndex..<range.lowerBound])
    }

    // MARK: - Issue

    struct IssueFailure: Error { let message: String }

    /// One `@issue` line to the operator's Discord (`POST /v1/issue`). Every
    /// install can send: one without a token registers first. The caller must
    /// have run `ClipPrivacy` first.
    func sendIssue(_ text: String) async -> Result<Void, IssueFailure> {
        if !hasToken { await register() }
        guard hasToken else { return .failure(IssueFailure(message: L("issue.failed"))) }
        struct Accepted: Decodable { let id: String }
        do {
            let _: Accepted = try await post("/issue", body: ["text": text], authorized: true)
            return .success(())
        } catch Failed.api(status: 429, _, _) {
            return .failure(IssueFailure(message: L("issue.limited")))
        } catch {
            return .failure(IssueFailure(message: L("issue.failed")))
        }
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        var request = URLRequest(url: URL(string: base + path)!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try await send(request)
    }

    private func post<T: Decodable>(_ path: String, body: [String: Any], authorized: Bool) async throws -> T {
        try await send(jsonRequest(path, body: body, authorized: authorized))
    }

    /// A checkout request carries the Mac's region setting. The gateway keeps
    /// buyers in mainland China off Stripe Managed Payments, which does not
    /// serve them, and the IP alone misses anyone behind a proxy abroad.
    private func checkoutRequest(_ path: String, body: [String: Any]) throws -> URLRequest {
        var request = try jsonRequest(path, body: body, authorized: true)
        if let region = Locale.current.region?.identifier { request.setValue(region, forHTTPHeaderField: "X-Notchi-Region") }
        return request
    }

    private func jsonRequest(_ path: String, body: [String: Any], authorized: Bool) throws -> URLRequest {
        var request = URLRequest(url: URL(string: base + path)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if authorized { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Run one Jev call with its own record on Settings → Stats' request chart.
    /// The gateway route is what the chart labels the call with ("sense",
    /// "react", "linkcheck", "followup") — there is no model id here, because
    /// the model behind these routes is the gateway's own business.
    private func jev<T>(_ surface: String, _ run: () async throws -> T) async throws -> T {
        let audit = RequestAudit.shared.beginJev(surface: surface,
                                                 host: URL(string: base)?.host ?? "notch.website")
        audit.attempt()
        do {
            let value = try await RequestAudit.$current.withValue(audit) { try await run() }
            audit.finish(.ok)
            return value
        } catch {
            var status: Int?
            if let failure = error as? Failed, case let .api(code, _, _) = failure { status = code }
            audit.finish(.failed, error: error, status: status)
            throw error
        }
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        // The gateway gives the welcome gift only to a `/v1/me` that carries
        // the app's version: a request without one is a build too old to send
        // it on completions either, and those would read as a script's.
        var request = request
        for (field, value) in NoNoRequestContext.headers where field == "X-Notchi-Version" || field == "X-Notchi-Device" {
            request.setValue(value, forHTTPHeaderField: field)
        }
        RequestAudit.current?.request(request)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failed.transport }
        guard (200..<300).contains(http.statusCode) else {
            // The gateway answers in the same error envelope every provider
            // uses, so its own words are the best message available.
            let decoded = try? JSONDecoder().decode(Failure.self, from: data)
            throw Failed.api(status: http.statusCode,
                             code: decoded?.error.code ?? "",
                             message: decoded?.error.message ?? "")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private enum Failed: Error {
        case transport
        case api(status: Int, code: String, message: String)
    }

    private func message(for error: Error) -> String {
        guard case Failed.api(_, _, let text)? = error as? Failed, !text.isEmpty else {
            return L("nono.error.unreachable")
        }
        return text
    }
}

/// Which classifier Copy Sense asks: on-device, or Jev through the gateway
/// route (`/v1/sense`), free for any account with a token.
enum CopySenseEngine: String, CaseIterable, Identifiable {
    /// `IntentEngine` alone. The copied text never leaves the Mac.
    case onDevice
    /// Jev through the gateway, with `IntentEngine` as the fallback whenever the
    /// request fails or the account stops qualifying. `ClipPrivacy` drops
    /// credentials before anything is sent, and the route stores no text.
    case jev

    var id: String { rawValue }

    var label: String {
        switch self {
        case .onDevice: return L("senseEngine.local")
        case .jev:      return L("senseEngine.jev")
        }
    }

    private static let key = "copySenseEngine"
    static var current: CopySenseEngine {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(CopySenseEngine.init) ?? .jev
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}
