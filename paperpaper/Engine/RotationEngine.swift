import Foundation
import Observation
import SwiftData
import CoreLocation
import AppKit
import os

@MainActor
@Observable
final class RotationEngine {
    static let shared = RotationEngine()

    @ObservationIgnored
    private let log = Logger(subsystem: "me.ethanpan.paperpaper", category: "rotation")

    private(set) var isRunning: Bool = false
    private(set) var lastError: String?
    private(set) var nextFireAt: Date?

    /// When a rotation came due but a guard (offline / on battery) deferred it.
    /// Persisted, so quitting the app — or the Mac being asleep or shut down —
    /// doesn't lose the fact that a rotation is still owed. The loop clears it
    /// the moment the deferred rotation actually lands.
    private(set) var owedSince: Date?

    /// Outcome of the most recent rotation attempt, for the Schedule → Status
    /// debug panel. Lets the user see at a glance whether the last tick applied
    /// a new photo, was deferred (and why), or failed (and why).
    private(set) var lastTrigger: TriggerStatus?

    /// Where the most recent pick came from — "Near you · Berkeley CA (8 km)"
    /// or "Worldwide · architecture". Surfaced in Settings → Schedule → Status
    /// so a photo from the other side of the planet is explainable instead of
    /// looking like the location setting is broken.
    private(set) var lastPickProvenance: String?

    struct TriggerStatus: Sendable {
        enum Kind: Sendable { case rotated, skipped, failed }
        let kind: Kind
        /// Short human-readable detail, e.g. "On battery" or "No matching photos".
        let detail: String
        let at: Date

        var label: String {
            switch kind {
            case .rotated: return "Rotated — \(detail)"
            case .skipped: return "Waiting — \(detail)"
            case .failed:  return "Failed — \(detail)"
            }
        }
    }

    private func record(_ kind: TriggerStatus.Kind, _ detail: String) {
        lastTrigger = TriggerStatus(kind: kind, detail: detail, at: .now)
    }

    private var loopTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    /// True for the duration of a `rotate()` call. Guards the wake / network /
    /// power observers from cancelling the loop mid-fetch — restarting the
    /// loop cancels `loopTask`, which would abort an in-flight download and
    /// surface a spurious failure. Also drives the "Rotating…" spinner, since
    /// a rotation can take several seconds on a slow connection and a button
    /// that looks like it did nothing is the most common "is it broken?".
    private(set) var isRotating = false
    /// Set by the resume triggers (wake, network back, power plugged in) to
    /// cut the current wait short instead of sitting out the remaining backoff.
    private var resumeRequested = false

    /// Outcome of a single `rotate()` attempt. `.skipped` means a guard
    /// (offline / on battery) DEFERRED the rotation — it stays owed, the
    /// schedule baseline does not advance, and the loop retries as soon as
    /// the blocking condition clears.
    private enum RotateOutcome {
        case rotated
        case failed
        case skipped(reason: String)
    }

    /// Longest single `Task.sleep` the loop will ever take. The wait is then
    /// re-evaluated against the WALL CLOCK, which is what makes the schedule
    /// survive sleep, lid-close, timer coalescing and clock changes: a 6-hour
    /// nap can't overshoot by more than one chunk, because every chunk asks
    /// "what time is it actually?" instead of trusting one long timer.
    private static let maxSleepChunk: TimeInterval = 60

    /// Deferral backoff: 1m, 2m, 4m, 8m, capped at 15m. The cap matters for
    /// battery — the old fixed 2-minute retry woke the CPU 30 times an hour
    /// for the entire time you were offline. Resume triggers (network / power /
    /// wake) short-circuit the backoff, so a long cap costs nothing in practice.
    private static let deferralBaseSeconds: TimeInterval = 60
    private static let deferralMaxSeconds: TimeInterval = 900

    /// How long to wait before re-attempting a rotation that FAILED (Unsplash
    /// 5xx, momentary DNS, a transient decode). Longer than the guard backoff
    /// since a failure is less likely to clear in seconds, but far shorter than
    /// a whole interval so a blip doesn't cost an hour of stale wallpaper.
    private static let failureRetrySeconds: TimeInterval = 300

    /// Cap on consecutive fast retries after a failure. Once exhausted the
    /// failure is treated as persistent (bad key, no matching photos, an
    /// Unsplash outage) and we advance the schedule baseline so the loop falls
    /// back to the normal interval instead of re-fetching every 5 minutes
    /// indefinitely. Reset on any successful rotation.
    private static let maxFailureRetries = 3

    /// Number of back-to-back `.failed` rotations since the last success.
    private var consecutiveFailures = 0
    /// Cap on pre-apply locality screens per rotation. Each one is a model
    /// call plus a download, so a model that vetoes everything costs the user
    /// a couple of seconds, not an unbounded hunt.
    private static let maxLocalityScreens = 3

    /// Cap on paged-search rescues per rotation. Each costs 1–2 extra
    /// Unsplash calls and the free demo key allows only 50 an hour.
    private static let maxSearchRescues = 2

    /// Number of back-to-back deferrals since the last successful rotation.
    /// Drives the backoff curve above.
    private var deferralCount = 0

    private init() {
        owedSince = Self.loadOwedSince()

        // Restart the loop when the Mac wakes from sleep. The chunked wall-
        // clock wait already catches a missed rotation within a minute, but
        // waking immediately makes "open the lid, see a fresh wallpaper" the
        // common case rather than "…wait a bit".
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.requestResume(reason: "wake")
            }
        }
        self.wakeObserver = observer

        // A deferred rotation is owed until the blocking condition clears —
        // so react to the conditions themselves rather than polling for them.
        NetworkMonitor.shared.onChange { [weak self] connected in
            guard connected else { return }
            self?.requestResume(reason: "network")
        }
        PowerService.onChange { [weak self] onBattery in
            guard !onBattery else { return }
            self?.requestResume(reason: "power")
        }
    }

    /// Persisted across launches so re-opening the app does NOT trigger an
    /// immediate rotation if the schedule isn't due. Only consulted by the
    /// loop; not part of @Observable state.
    private static let lastRotationKey = "rotation.lastRotationAt"
    private static let owedSinceKey = "rotation.owedSince"

    private var lastRotationAt: Date? {
        get {
            let raw = UserDefaults.standard.double(forKey: Self.lastRotationKey)
            return raw > 0 ? Date(timeIntervalSince1970: raw) : nil
        }
        set {
            UserDefaults.standard.set(newValue?.timeIntervalSince1970 ?? 0, forKey: Self.lastRotationKey)
        }
    }

    private static func loadOwedSince() -> Date? {
        let raw = UserDefaults.standard.double(forKey: owedSinceKey)
        return raw > 0 ? Date(timeIntervalSince1970: raw) : nil
    }

    private func setOwed(_ date: Date?) {
        owedSince = date
        UserDefaults.standard.set(date?.timeIntervalSince1970 ?? 0, forKey: Self.owedSinceKey)
    }

    /// Cut the current wait short. Called on wake, on reconnect and on plug-in
    /// — the three events that un-block a deferred rotation. Never cancels a
    /// rotation that's already running.
    private func requestResume(reason: String) {
        guard isRunning, !isRotating else { return }
        // Nothing to hurry along unless a rotation is owed or already past due.
        let rule = Store.shared.rule()
        let due = owedSince != nil || Scheduler.nextFire(for: rule, after: lastRotationAt ?? .now) <= .now
        guard due else { return }
        log.info("resume requested (\(reason, privacy: .public)) — retrying owed rotation")
        resumeRequested = true
    }

    func startIfEnabled() {
        let rule = Store.shared.rule()
        if rule.enabled { start() } else { stop() }
    }

    /// Idempotent re-sync between persisted rule and engine state. Cheap to
    /// call repeatedly — invoked from menu-bar popover open, settings save,
    /// and iCloud-sync landings so `isRunning` / `nextFireAt` never drift.
    /// Also recomputes `nextFireAt` while paused so the UI can always show
    /// what the next fire WOULD be.
    func reconcile() {
        let rule = Store.shared.rule()
        if rule.enabled {
            if !isRunning { start() }
        } else {
            if isRunning { stop() }
        }
        let baseline = lastRotationAt ?? .now
        nextFireAt = Scheduler.nextFire(for: rule, after: baseline)
    }

    func start() {
        stop()
        isRunning = true
        lastError = nil
        // Prompt for location up front when a location-aware mode is on, so the
        // permission dialog appears at the natural "I just turned on rotation"
        // moment — not silently deferred to the first fetch (which would fall
        // back to a worldwide query and never prompt at all if the status is
        // undetermined). No-ops once the status is already determined.
        let rule = Store.shared.rule()
        if rule.preferNearby || rule.matchDaylight {
            Task { await LocationService.shared.ensureAuthorized() }
        }
        loopTask = Task { [weak self] in
            await self?.loop()
        }
        // Both start() and stop() broadcast the rule to iCloud — together
        // they cover every entry point: launch (startIfEnabled → start/stop),
        // the schedule editor (which calls startIfEnabled after save), and
        // the bare enable/disable toggle in RotationView (which calls start
        // or stop directly). Coordinator no-ops if sync is disabled or this
        // Mac isn't primary, so this stays cheap.
        iCloudSyncCoordinator.shared.publishRotationRule()
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        isRunning = false
        // Keep `nextFireAt` populated based on the persisted rule so the
        // menu bar can show "would fire at HH:MM" while paused. Truly
        // clearing it is left to reconcile() / start() which both repopulate.
        let rule = Store.shared.rule()
        let baseline = lastRotationAt ?? .now
        nextFireAt = Scheduler.nextFire(for: rule, after: baseline)
        iCloudSyncCoordinator.shared.publishRotationRule()
    }

    func rotateNow() async {
        // Manual rotation is an explicit user request — bypass the offline /
        // battery guards. If there's genuinely no network the fetch fails and
        // surfaces lastError, which is the honest outcome for a button press.
        // `isRotating` also parks the resume triggers for the duration, so a
        // network blip mid-fetch can't kick the loop into a second rotation.
        isRotating = true
        let outcome = await rotate(force: true)
        isRotating = false
        // Only a rotation that actually happened restarts the clock. Advancing
        // the baseline on a failed button press pushed the next scheduled
        // rotation out by a full interval — a 5xx from Unsplash cost the user
        // an hour of stale wallpaper.
        if case .rotated = outcome {
            lastRotationAt = .now
            setOwed(nil)
            deferralCount = 0
        }
        // The loop is asleep on a deadline computed from the OLD baseline —
        // wake it so the next automatic rotation is a full interval from this
        // one rather than from whenever the last scheduled tick was.
        if isRunning { resumeRequested = true }
    }

    private func loop() async {
        // First-run anchor: if we've never rotated, mark "now" as the
        // baseline so the first rotation happens one full interval from
        // launch — not immediately. Without this, the very first launch
        // would rotate within seconds.
        if lastRotationAt == nil {
            lastRotationAt = .now
        }

        // Tell macOS this process has timing-sensitive background work, so
        // App Nap doesn't coalesce our wait into "some time later, maybe".
        // A menu-bar app with no visible window is exactly what App Nap
        // targets, and it's a large part of why rotations landed late.
        // `.background` only — it keeps our timers out of App Nap's coalescing
        // without asking macOS to stay awake. Sleeping is fine; the wall-clock
        // wait plus the wake trigger catch up on the other side.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .background,
            reason: "paperpaper wallpaper rotation schedule"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }

        while !Task.isCancelled {
            let rule = Store.shared.rule()
            guard rule.enabled else {
                // Rotation turned off — an owed rotation is moot.
                setOwed(nil)
                stop()
                return
            }

            // Two ways a rotation becomes due:
            //   • it's owed (a previous attempt was deferred, possibly in an
            //     earlier launch / before the Mac slept) → retry on backoff;
            //   • the schedule says so. Computed from the last ACTUAL rotation,
            //     which is what stops re-launching the app from triggering a
            //     fresh rotation and what makes a missed one fire immediately.
            let due: Date
            if owedSince != nil {
                // deferralCount is in-memory only, so after a relaunch it's 0 —
                // which is exactly the case where the rotation has been owed
                // since a previous run and should fire immediately rather than
                // serve a backoff it already sat out.
                due = .now.addingTimeInterval(deferralCount == 0 ? 0 : deferralBackoff())
            } else {
                due = Scheduler.nextFire(for: rule, after: lastRotationAt ?? .now)
            }
            nextFireAt = due

            await waitUntil(due)
            if Task.isCancelled { return }

            isRotating = true
            let outcome = await rotate()
            isRotating = false

            switch outcome {
            case .rotated:
                consecutiveFailures = 0
                deferralCount = 0
                setOwed(nil)
                lastRotationAt = .now
            case .failed:
                // A transient failure shouldn't cost a whole interval. Like the
                // deferral path, leave the baseline unadvanced and back off
                // briefly before retrying. Bound the fast retries: once
                // exhausted, treat the failure as persistent, advance the
                // baseline, and fall back to the normal schedule.
                if consecutiveFailures < Self.maxFailureRetries {
                    consecutiveFailures += 1
                    let retryAt = Date.now.addingTimeInterval(Self.failureRetrySeconds)
                    nextFireAt = retryAt
                    await waitUntil(retryAt)
                    if Task.isCancelled { return }
                } else {
                    consecutiveFailures = 0
                    setOwed(nil)
                    lastRotationAt = .now
                }
            case .skipped:
                // The rotation is still OWED — never dropped. Record when it
                // first came due (persisted, so quitting or sleeping keeps the
                // debt) and let the backoff + resume triggers retry it.
                if owedSince == nil { setOwed(.now) }
                deferralCount += 1
            }
        }
    }

    /// Backoff before retrying an owed rotation: 1m, 2m, 4m, 8m, capped at 15m.
    private func deferralBackoff() -> TimeInterval {
        let exponent = min(max(deferralCount - 1, 0), 8)
        return min(Self.deferralBaseSeconds * pow(2, Double(exponent)), Self.deferralMaxSeconds)
    }

    /// Wall-clock wait. Sleeps in bounded chunks and re-reads `Date.now` each
    /// time rather than trusting one long timer, so system sleep, a closed lid,
    /// timer coalescing or a clock change can each cost at most one chunk
    /// instead of a whole interval. Returns early when a resume is requested.
    private func waitUntil(_ date: Date) async {
        while !Task.isCancelled {
            if resumeRequested {
                resumeRequested = false
                return
            }
            let remaining = date.timeIntervalSinceNow
            if remaining <= 0 { return }
            // One cadence, owed or not. Reconnecting, plugging in and waking
            // all call `requestResume`, which cuts this wait short — so a
            // faster poll while owed would only wake the CPU more often during
            // the exact period the machine is most likely to be on battery.
            let chunk = min(remaining, Self.maxSleepChunk)
            try? await Task.sleep(for: .seconds(chunk))
        }
    }

    // MARK: - Query ladder

    /// One rung of the search ladder: the Unsplash query plus how strictly a
    /// result from it has to prove it's near the user.
    private struct QueryRung: Sendable {
        let query: String
        let strictness: PlaceVerifier.Strictness
        var isWorldwide: Bool { strictness == .off }
    }

    @discardableResult
    private func rotate(force: Bool = false) async -> RotateOutcome {
        // First-run gate: refuse to rotate without an Unsplash key. The
        // search call below would fail anyway, but it would do so on every
        // schedule tick — burning network and cluttering Console logs.
        // Surface a clear lastError instead so the menu bar status pill turns
        // red and the user knows where to go.
        guard let key = KeychainService.shared.get(.unsplashAccessKey), !key.isEmpty else {
            lastError = "Add an Unsplash Access Key in Settings → Connections."
            record(.failed, "No Unsplash access key")
            return .failed
        }

        // Rotation guards — automatic rotations only (manual "Rotate now"
        // passes force: true). Each sets a friendly lastError so the menu-bar
        // status explains the wait, then returns .skipped so the rotation stays
        // owed and runs the moment the condition clears.
        if !force {
            let guardRule = Store.shared.rule()
            if guardRule.pauseWhenOffline && !NetworkMonitor.shared.isConnected {
                lastError = "Waiting for internet — the rotation you're owed runs as soon as you're back online."
                record(.skipped, "Offline")
                return .skipped(reason: "offline")
            }
            if guardRule.pauseOnBattery && PowerService.isOnBattery {
                lastError = "Waiting for power — the rotation you're owed runs as soon as you plug in."
                record(.skipped, "On battery")
                return .skipped(reason: "battery")
            }
        }

        do {
            let rule = Store.shared.rule()
            let filters = Store.shared.filters()
            let baseTopic = filters.topics.randomElement() ?? "architecture"
            // Default 0: each rotation fetches exactly one fresh photo for the
            // current-location query rather than serving from a pre-warmed
            // pool. Pre-fetching is opt-in — a populated cache otherwise lets
            // stale, non-local photos win the pick.
            let prefetchCount = UserDefaults.standard.object(forKey: "cache.prefetchCount") as? Int ?? 0

            // How many candidates to pull per /photos/random call. The default
            // is ONE — which starves the dedup filter: if that single random
            // photo is in your cooldown window there's nothing else to pick, so
            // we fall through to re-showing a least-recently-seen duplicate.
            // When "no repeats" is on, pull a wider pool (~10) so an unseen
            // photo is overwhelmingly likely on the first call. When repeats are
            // allowed there's no reason to spend the extra Unsplash quota.
            let dedupPoolSize = 10
            let fetchCount = rule.allowRepeats ? (1 + prefetchCount) : max(1 + prefetchCount, dedupPoolSize)

            // Everything we must not pick, resolved once per rotation.
            let recentIDs = rule.allowRepeats ? [] : recentlyShownIDs(cooldownDays: rule.repeatCooldownDays)
            let hiddenIDs = hiddenPhotoIDs()
            let currentID = currentlyShownID()

            // Resolve the user's region ONCE. The old code took a live GPS fix
            // here and a second one inside pickBest; both are now served from
            // this single fix.
            let region = (rule.preferNearby || rule.matchDaylight)
                ? await LocationService.shared.currentRegion()
                : nil
            let rejectedIDs = region.map { rejectedPhotoIDs(forRegion: $0.displayName) } ?? []

            let ladder = buildQueryLadder(baseTopic: baseTopic, rule: rule, region: region)

            // Candidate pool, keyed by id: /photos/random samples WITH
            // replacement, so consecutive batches routinely repeat ids and an
            // array would just re-count the same photos.
            var pool: [String: UnsplashPhoto] = [:]
            /// Ids that came from the paged /search/photos endpoint, whose
            /// objects lack `location` / `exif` — re-fetched in full if picked.
            var searchSourced: Set<String> = []
            var matchedRung: QueryRung?
            var chosen: UnsplashPhoto?
            var chosenVerdict: PlaceVerifier.Verdict = .unknown
            /// Ids rejected as "not where we asked" — a set, not a counter,
            /// because the pool is re-evaluated after every batch.
            var rejectedElsewhere: Set<String> = []
            /// Paged-search rescues used this rotation. Each is an extra 1–2
            /// Unsplash calls, and a demo key only gets 50 an hour.
            var searchRescues = 0
            /// Candidates that cleared every filter and the locality gate, but
            /// may be inside the repeat cooldown — the only photos the
            /// last-resort fallback is allowed to re-show.
            var fallbackEligible: Set<String> = []

            func evaluate(_ rung: QueryRung) -> (UnsplashPhoto, PlaceVerifier.Verdict)? {
                var scored: [(photo: UnsplashPhoto, verdict: PlaceVerifier.Verdict)] = []
                for candidate in pool.values {
                    guard acceptCandidate(candidate, filters: filters) else { continue }
                    // A hidden photo is a photo the user explicitly told us to
                    // stop showing. It was never excluded here — so it could
                    // (and did) come straight back on the next rotation.
                    guard !hiddenIDs.contains(candidate.id) else { continue }
                    // Never re-apply the photo that's on screen right now.
                    guard candidate.id != currentID else { continue }
                    // Already screened and judged to be somewhere else while
                    // the user was here — don't pay for that check twice.
                    guard !rejectedIDs.contains(candidate.id) else { continue }

                    let verdict = PlaceVerifier.verify(
                        candidate: PlaceVerifier.Candidate(unsplash: candidate),
                        region: region,
                        radiusKm: Double(max(rule.nearbyRadiusKm, 1)),
                        strictness: rung.strictness
                    )
                    if verdict.isRejected {
                        rejectedElsewhere.insert(candidate.id)
                        continue
                    }
                    // Strict mode: a photo we cannot positively place near you
                    // doesn't count as a nearby photo. (The ladder has no
                    // worldwide rung at all in this mode, so there's no back
                    // door around it.) The `region != nil` guard matters: with
                    // location denied there is nothing to verify against, every
                    // verdict is `.unknown`, and without it strict mode would
                    // reject the entire world and never rotate again.
                    if rule.strictNearby, region != nil, verdict == .unknown { continue }

                    // Passed every gate except, possibly, the repeat cooldown.
                    // This is the set the last-resort fallback re-shows from —
                    // it must never include a photo we positively placed
                    // somewhere else, which is what made `markRejected` a lie.
                    fallbackEligible.insert(candidate.id)

                    guard !recentIDs.contains(candidate.id) else { continue }
                    scored.append((candidate, verdict))
                }
                guard !scored.isEmpty else { return nil }
                return pickBest(in: scored, rule: rule, region: region,
                                referenceTime: force ? .now : (nextFireAt ?? .now))
            }

            // Walk the ladder: each rung gets up to 3 random batches, then one
            // paged search (which reaches far deeper into Unsplash's catalogue
            // than /photos/random and is what rescues a starved dedup pool).
            outer: for rung in ladder {
                for _ in 0..<3 {
                    do {
                        let batch = try await UnsplashService.shared.random(query: rung.query, count: fetchCount)
                        for photo in batch where pool[photo.id] == nil { pool[photo.id] = photo }
                        if !batch.isEmpty { matchedRung = rung }
                        if let hit = evaluate(rung) {
                            chosen = hit.0
                            chosenVerdict = hit.1
                            matchedRung = rung
                            break outer
                        }
                        // Empty batch = the query has no (more) photos; retrying
                        // the same query only burns rate limit. Next rung.
                        if batch.isEmpty { break }
                    } catch UnsplashError.http(let status, _) where status == 404 {
                        // No matches for this query — try the next one.
                        break
                    }
                }

                // Paged search rescue. /photos/random keeps handing back the
                // same handful of photos for a narrow query, so with a 30-day
                // cooldown the dedup gate blocks everything and we used to fall
                // through to re-showing a photo. /search/photos is paged, so a
                // random page reaches photos random-sampling never surfaces.
                if !rule.allowRepeats, searchRescues < Self.maxSearchRescues {
                    searchRescues += 1
                    if let extra = await searchRescue(query: rung.query) {
                        for photo in extra where pool[photo.id] == nil {
                            pool[photo.id] = photo
                            searchSourced.insert(photo.id)
                        }
                        if !extra.isEmpty { matchedRung = rung }
                        if let hit = evaluate(rung) {
                            chosen = hit.0
                            chosenVerdict = hit.1
                            matchedRung = rung
                            break outer
                        }
                    }
                }
            }

            // Ask the model, before applying, whether the photo can be where we
            // searched — but only where it can actually help: a location-biased
            // pick whose own metadata couldn't confirm it. The answer opens the
            // enrichment conversation, so the caption pass below resumes it
            // rather than paying for the image twice.
            var enrichmentSession: ArchitectureAgent.Session?
            if let region, rule.preferNearby, matchedRung?.isWorldwide == false,
               WallpaperApplier.shared.isEnrichmentConfigured {
                var screened = 0
                while let candidate = chosen, chosenVerdict == .unknown, screened < Self.maxLocalityScreens {
                    screened += 1
                    guard let prepared = try? await WallpaperApplier.shared.prepare(candidate) else { break }
                    let outcome = await WallpaperApplier.shared.screenLocality(
                        prepared.photo,
                        file: prepared.file,
                        region: region,
                        searchQuery: matchedRung?.query,
                        searchWasLocationBiased: true
                    )
                    switch outcome {
                    case .match(let session):
                        enrichmentSession = session
                    case .unavailable:
                        // No model, or it didn't answer in the agreed shape.
                        // Never block a rotation on that.
                        break
                    case .mismatch(let reason, _):
                        // Remember the verdict so this photo isn't offered
                        // again while the user is in this region, then pick the
                        // next-best candidate and screen that one.
                        WallpaperApplier.shared.markRejected(prepared.photo, region: region, reason: reason)
                        rejectedElsewhere.insert(candidate.id)
                        pool.removeValue(forKey: candidate.id)
                        chosen = nil
                        chosenVerdict = .unknown
                        if let rung = matchedRung, let hit = evaluate(rung) {
                            chosen = hit.0
                            chosenVerdict = hit.1
                        }
                        continue
                    }
                    break
                }
            }

            // Last-resort: every fresh candidate was blocked by the cooldown.
            // Re-show the one seen longest ago rather than stalling — but never
            // one the user hid, and never the photo already on screen.
            var isRepeat = false
            if chosen == nil, !fallbackEligible.isEmpty {
                let fallbackPool = pool.values.filter { fallbackEligible.contains($0.id) }
                if let dup = pickLeastRecent(in: Array(fallbackPool), filters: filters) {
                    log.info("no unseen photo across \(ladder.count, privacy: .public) queries (\(pool.count, privacy: .public) candidates, \(rejectedElsewhere.count, privacy: .public) rejected as not-nearby) — re-showing least-recent \(dup.id, privacy: .public). Widen topics or lower cooldown to avoid.")
                    chosen = dup
                    isRepeat = true
                }
            }

            guard var first = chosen else {
                // Every query in the ladder returned empty / 404 / dedup-only.
                // Surface that explicitly so the menu bar status is honest
                // about why the rotation didn't happen.
                lastError = !rejectedElsewhere.isEmpty
                    ? "No photos near you matched — \(rejectedElsewhere.count) result(s) were somewhere else. Widen the nearby radius or add topics in Settings → Schedule."
                    : "No matching photos on Unsplash for the current topics. Try broader topics in Settings → Schedule."
                record(.failed, "No matching photos")
                return .failed
            }

            // Search-sourced objects are partial (no location / exif). Re-fetch
            // the winner in full so enrichment and the widget get real metadata.
            if searchSourced.contains(first.id), let full = try? await UnsplashService.shared.photo(id: first.id) {
                first = full
            }

            let chosenLoc = [first.location?.city, first.location?.country]
                .compactMap { $0 }.joined(separator: ", ")
            let hasCoord = first.location?.position?.latitude != nil
            log.info("rotation chose \(first.id, privacy: .public) via \(matchedRung?.query ?? "-", privacy: .public) location=\(chosenLoc.isEmpty ? "(none — Unsplash returned no location)" : chosenLoc, privacy: .public) coords=\(hasCoord ? "yes" : "no", privacy: .public) verdict=\(String(describing: chosenVerdict), privacy: .public)")

            lastPickProvenance = provenanceLabel(
                rung: matchedRung,
                verdict: chosenVerdict,
                region: region,
                isRepeat: isRepeat
            )

            let applied = try await WallpaperApplier.shared.apply(unsplash: first)
            lastError = nil
            // Record the photo outcome now. Whether AI text lands is tracked
            // separately (WallpaperApplier.lastEnrichmentStatus) since the
            // enrichment runs asynchronously below and may take 5–30s.
            let aiOn = WallpaperApplier.shared.isEnrichmentConfigured
            let aiNote = aiOn ? "AI text pending" : "AI text off"
            record(.rotated, "\(lastPickProvenance ?? "New photo") · \(aiNote)")

            // Provenance for the enrichment agent: was the chosen photo from a
            // location-biased rung, or the worldwide topic fallback?
            let searchWasLocationBiased = rule.preferNearby && (matchedRung?.isWorldwide == false)

            Task {
                await WallpaperApplier.shared.enrichIfNeeded(
                    applied,
                    searchQuery: matchedRung?.query,
                    searchWasLocationBiased: searchWasLocationBiased,
                    session: enrichmentSession
                )
            }

            if prefetchCount > 0 {
                let remaining = pool.values
                    .filter { $0.id != first.id && !hiddenIDs.contains($0.id) && !recentIDs.contains($0.id) }
                    .prefix(prefetchCount)
                for candidate in remaining {
                    await WallpaperApplier.shared.preCache(candidate)
                }
            }
            return .rotated
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            record(.failed, lastError ?? "Error")
            return .failed
        }
    }

    /// One paged `/search/photos` call on a random page. Used to widen a pool
    /// that `/photos/random` keeps repeating. Failures are swallowed — this is
    /// a bonus source, never the reason a rotation fails.
    private func searchRescue(query: String) async -> [UnsplashPhoto]? {
        do {
            // Page 1 of a narrow query is the same handful of photos every
            // time; sampling a page spreads picks across the catalogue.
            let first = try await UnsplashService.shared.search(query: query, page: 1, perPage: 30)
            guard first.total > 0 else { return nil }
            let maxPage = max(1, min(first.total_pages, 10))
            if maxPage == 1 { return first.results }
            let page = Int.random(in: 1...maxPage)
            if page == 1 { return first.results }
            let extra = try await UnsplashService.shared.search(query: query, page: page, perPage: 30)
            return first.results + extra.results
        } catch {
            log.info("search rescue failed for \(query, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Human-readable summary of where the chosen photo came from.
    private func provenanceLabel(
        rung: QueryRung?,
        verdict: PlaceVerifier.Verdict,
        region: LocationService.Region?,
        isRepeat: Bool
    ) -> String {
        let repeatNote = isRepeat ? " (repeat — pool exhausted)" : ""
        guard let rung else { return "New photo\(repeatNote)" }
        if rung.isWorldwide {
            return "Worldwide · \"\(rung.query)\"\(repeatNote)"
        }
        switch verdict {
        case .confirmed:
            return "Near you · \(region?.displayName ?? rung.query)\(repeatNote)"
        case .unknown:
            return "Matched \"\(rung.query)\" · location unconfirmed\(repeatNote)"
        case .rejected:
            return "Worldwide · \"\(rung.query)\"\(repeatNote)"
        }
    }

    /// Rank the candidate pool and return the highest-scoring photo.
    ///
    /// Two signals:
    ///   • locality — the verifier's verdict, which already folds in distance
    ///     (closer ⇒ higher confidence) and country evidence. A confirmed-local
    ///     photo always outranks one we couldn't place.
    ///   • brightness — photo average color vs. the sun's altitude at
    ///     `referenceTime` (matchDaylight only).
    /// Neither is a hard gate here; hard rejection already happened upstream.
    private func pickBest(
        in scored: [(photo: UnsplashPhoto, verdict: PlaceVerifier.Verdict)],
        rule: RotationRule,
        region: LocationService.Region?,
        referenceTime: Date
    ) -> (UnsplashPhoto, PlaceVerifier.Verdict)? {
        guard !scored.isEmpty else { return nil }
        let userCoord: CLLocationCoordinate2D? = {
            guard let lat = region?.latitude, let lon = region?.longitude else { return nil }
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }()
        let target = SolarMath.targetBrightness(at: referenceTime, coordinate: userCoord)

        var best: (photo: UnsplashPhoto, verdict: PlaceVerifier.Verdict, score: Double)?
        for entry in scored {
            let localityScore: Double? = rule.preferNearby ? entry.verdict.score : nil
            let brightnessScore: Double? = rule.matchDaylight
                ? SolarMath.brightness(fromHex: entry.photo.color).map { SolarMath.brightnessScore(candidate: $0, target: target) }
                : nil

            let combined: Double
            switch (localityScore, brightnessScore) {
            case let (l?, b?): combined = 0.6 * l + 0.4 * b
            case let (l?, nil): combined = l
            case let (nil, b?): combined = b
            case (nil, nil): combined = 0.5
            }

            // Tiny jitter so identical scores don't always pick the same photo.
            let total = combined + Double.random(in: 0...0.001)
            if best == nil || total > best!.score {
                best = (entry.photo, entry.verdict, total)
            }
        }
        guard let best else { return nil }
        return (best.photo, best.verdict)
    }

    /// Build the search-query ladder for one rotation.
    ///
    /// The key change over the old ladder is that the finest rung now carries
    /// the city's DISAMBIGUATING context — "architecture Berkeley CA", not
    /// "architecture Berkeley". Unsplash keyword search has no notion of which
    /// Berkeley you meant, and the bare-city rung is exactly what served a
    /// Berkeley, California user photos of Berkeley, Gloucestershire. The bare
    /// city is still tried (plenty of photos are tagged with just the city),
    /// but below the disambiguated form and behind the locality gate.
    ///
    ///   1. "<topic> <city> <admin>"  — local AND on-topic (ideal)
    ///   2. "<city> <admin>"          — local, topic dropped (keeps the
    ///                                  wallpaper nearby even when few local
    ///                                  photos carry the topic tag)
    ///   3. "<topic> <city>"          — looser city match, gate still applies
    ///   4. "<topic> <country>"       — broader region, back on-topic
    ///   5. "<topic>"                 — worldwide fallback, no geo claim
    private func buildQueryLadder(baseTopic: String, rule: RotationRule, region: LocationService.Region?) -> [QueryRung] {
        let trimmed = baseTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        let topic = trimmed.isEmpty ? "architecture" : trimmed
        guard rule.preferNearby else {
            log.info("query ladder: preferNearby OFF → [\(topic, privacy: .public)] (worldwide)")
            return [QueryRung(query: topic, strictness: .off)]
        }
        guard let region else {
            log.info("query ladder: preferNearby ON but region unresolved (denied / no fix) → [\(topic, privacy: .public)] (worldwide)")
            return [QueryRung(query: topic, strictness: .off)]
        }

        var ladder: [QueryRung] = []
        if let precise = region.disambiguatedCity {
            ladder.append(QueryRung(query: "\(topic) \(precise)", strictness: .local))
            ladder.append(QueryRung(query: precise, strictness: .local))
        }
        if let city = region.cityName?.trimmingCharacters(in: .whitespacesAndNewlines), !city.isEmpty,
           city.caseInsensitiveCompare(region.disambiguatedCity ?? "") != .orderedSame {
            ladder.append(QueryRung(query: "\(topic) \(city)", strictness: .local))
        }
        if let country = region.regionName?.trimmingCharacters(in: .whitespacesAndNewlines), !country.isEmpty {
            ladder.append(QueryRung(query: "\(topic) \(country)", strictness: .regional))
        }
        // The worldwide rung makes no geographic claim, so nothing it returns
        // can be verified. In "only confirmed near me" that rung would be a
        // back door around the whole setting — every candidate would verify as
        // `.unknown` at `.off` strictness and sail through. Better to rotate
        // less often, which is exactly what the mode promises.
        if !rule.strictNearby {
            ladder.append(QueryRung(query: topic, strictness: .off))
        }

        // Dedup preserving order (topic may equal a hint; hints may collide).
        var seen = Set<String>()
        ladder = ladder.filter { seen.insert($0.query.lowercased()).inserted }
        log.info("query ladder: preferNearby ON, region=\(region.displayName, privacy: .public) radius=\(rule.nearbyRadiusKm, privacy: .public)km → \(ladder.map(\.query).joined(separator: " | "), privacy: .public)")
        return ladder
    }

    /// Set of unsplash IDs shown within the cooldown window. Photos with
    /// `lastSeenAt == nil` are never blocked; that's how a fresh photo
    /// surfaces for the first time.
    private func recentlyShownIDs(cooldownDays: Int) -> Set<String> {
        guard cooldownDays > 0 else { return [] }
        let cutoff = Date.now.addingTimeInterval(-Double(cooldownDays) * 86400)
        let descriptor = FetchDescriptor<Photo>(predicate: #Predicate { $0.lastSeenAt != nil })
        guard let photos = try? Store.shared.context.fetch(descriptor) else { return [] }
        return Set(photos.compactMap { p -> String? in
            guard let seen = p.lastSeenAt, seen >= cutoff else { return nil }
            return p.unsplashID
        })
    }

    /// Photos the user explicitly hid. Never eligible, at any cooldown, and
    /// never eligible as the least-recent fallback either.
    private func hiddenPhotoIDs() -> Set<String> {
        let descriptor = FetchDescriptor<Photo>(predicate: #Predicate { $0.hiddenAt != nil })
        guard let photos = try? Store.shared.context.fetch(descriptor) else { return [] }
        return Set(photos.map(\.unsplashID))
    }

    /// Photos the model already judged to be somewhere other than `region`.
    /// Scoped to the region they were judged against — a photo rejected for
    /// Berkeley is a perfectly good photo once you're in London.
    private func rejectedPhotoIDs(forRegion region: String) -> Set<String> {
        let descriptor = FetchDescriptor<Photo>(predicate: #Predicate { $0.rejectedAt != nil })
        guard let photos = try? Store.shared.context.fetch(descriptor) else { return [] }
        return Set(photos.compactMap { $0.rejectedForRegion == region ? $0.unsplashID : nil })
    }

    /// The photo currently on the desktop — excluded from every pick so a
    /// rotation can never "rotate" to what's already showing.
    private func currentlyShownID() -> String? {
        var descriptor = FetchDescriptor<Photo>(
            predicate: #Predicate { $0.lastSeenAt != nil },
            sortBy: [SortDescriptor(\.lastSeenAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try? Store.shared.context.fetch(descriptor).first?.unsplashID
    }

    /// Pick the candidate whose stored `lastSeenAt` is oldest (or never seen).
    /// Used only when the dedup gate has blocked every fresh result.
    private func pickLeastRecent(in pool: [UnsplashPhoto], filters: FilterPrefs) -> UnsplashPhoto? {
        let acceptable = pool.filter { acceptCandidate($0, filters: filters) }
        let candidates = acceptable.isEmpty ? pool : acceptable
        return candidates.min { a, b in
            let lastA = Store.shared.photo(withUnsplashID: a.id)?.lastSeenAt ?? .distantPast
            let lastB = Store.shared.photo(withUnsplashID: b.id)?.lastSeenAt ?? .distantPast
            return lastA < lastB
        }
    }

    private func acceptCandidate(_ photo: UnsplashPhoto, filters: FilterPrefs) -> Bool {
        let aspect = Double(photo.width) / Double(max(photo.height, 1))
        if aspect < filters.minAspect || aspect > filters.maxAspect { return false }

        let tagTitles = (photo.tags ?? []).map(\.title.localizedLowercase)
        for excluded in filters.excludedTags where !excluded.isEmpty {
            if tagTitles.contains(excluded.localizedLowercase) { return false }
        }

        if let needle = filters.countryContains, !needle.isEmpty {
            let country = photo.location?.country?.localizedLowercase ?? ""
            if !country.contains(needle.localizedLowercase) { return false }
        }
        if let needle = filters.cameraContains, !needle.isEmpty {
            let camera = [photo.exif?.make, photo.exif?.model].compactMap { $0 }.joined(separator: " ").localizedLowercase
            if !camera.contains(needle.localizedLowercase) { return false }
        }
        return true
    }
}
