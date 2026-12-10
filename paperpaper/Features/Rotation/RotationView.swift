import SwiftUI
import SwiftData
import CoreLocation

struct RotationView: View {
    @Query private var rules: [RotationRule]
    @Query private var filterRows: [FilterPrefs]
    @State private var engine = RotationEngine.shared
    @State private var applier = WallpaperApplier.shared
    @State private var network = NetworkMonitor.shared
    /// Bumped on a timer so the live condition readouts (power, network) in the
    /// Status panel refresh even when nothing else in the view changes.
    @State private var conditionTick = 0
    @State private var newTopic: String = ""
    @State private var newExclusion: String = ""
    @State private var customIntervalValue: Int = 60
    @State private var customIntervalUnit: IntervalUnit = .minutes
    @State private var showingCustomInterval: Bool = false
    @State private var showAdvanced: Bool = false
    @State private var newTimeHour: Int = 9
    @State private var newTimeMinute: Int = 0

    private var rule: RotationRule { rules.first ?? Store.shared.rule() }
    private var filters: FilterPrefs { filterRows.first ?? Store.shared.filters() }
    @State private var locationStatus: CLAuthorizationStatus = LocationService.shared.authorizationStatus

    private let presetIntervals: [IntervalPreset] = [
        IntervalPreset(label: "15 min", seconds: 15 * 60),
        IntervalPreset(label: "30 min", seconds: 30 * 60),
        IntervalPreset(label: "1 h", seconds: 60 * 60),
        IntervalPreset(label: "2 h", seconds: 120 * 60),
        IntervalPreset(label: "4 h", seconds: 240 * 60),
        IntervalPreset(label: "12 h", seconds: 720 * 60),
        IntervalPreset(label: "24 h", seconds: 1440 * 60),
    ]

    var body: some View {
        // Four groups, in the order people actually think about them: when it
        // runs, what it picks, the rarely-touched knobs, and what it's doing
        // right now. (It used to be nine sections of equal visual weight.)
        Form {
            scheduleSection
            photosSection
            advancedSection
            statusSection
        }
        .formStyle(.grouped)
    }

    // MARK: - Sections

    /// Everything about WHEN a rotation happens: on/off, how often, which
    /// days, and the two conditions that hold it back.
    private var scheduleSection: some View {
        Section("Rotation") {
            Toggle("Enabled", isOn: Binding(
                get: { rule.enabled },
                set: { newValue in
                    rule.enabled = newValue
                    try? Store.shared.context.save()
                    if newValue { engine.start() } else { engine.stop() }
                }
            ))

            Picker("Mode", selection: Binding(
                get: { rule.scheduleMode },
                set: { rule.scheduleMode = $0; try? Store.shared.context.save() }
            )) {
                Text("Every N minutes").tag(ScheduleMode.interval)
                Text("At specific times").tag(ScheduleMode.specificTimes)
            }

            modeSection
            daysSection

            Toggle("Don't rotate when offline", isOn: Binding(
                get: { rule.pauseWhenOffline },
                set: { rule.pauseWhenOffline = $0; try? Store.shared.context.save() }
            ))
            Toggle("Don't rotate on battery", isOn: Binding(
                get: { rule.pauseOnBattery },
                set: { rule.pauseOnBattery = $0; try? Store.shared.context.save() }
            ))
            Text("A rotation blocked by these is never dropped — it stays owed and runs within seconds of reconnecting, plugging in, or waking your Mac, even if you quit the app in between.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// What a rotation is allowed to PICK.
    private var photosSection: some View {
        Section("Photos") {
            nearbySection
            topicsSection
            repeatsSection
        }
    }

    /// Rarely touched. Collapsed by default so the two sections above are the
    /// whole screen for most people.
    private var advancedSection: some View {
        Section {
            DisclosureGroup(isExpanded: $showAdvanced) {
                spacesSection
                filtersSection
            } label: {
                Label("Advanced", systemImage: "ellipsis.circle")
            }
        }
    }

    @ViewBuilder
    private var modeSection: some View {
        if rule.scheduleMode == .interval {
            Group {
                let isPreset = presetIntervals.contains { $0.seconds == rule.intervalSeconds } && !showingCustomInterval
                HStack(spacing: 6) {
                    ForEach(0..<presetIntervals.count, id: \.self) { index in
                        let preset = presetIntervals[index]
                        let selected = isPreset && rule.intervalSeconds == preset.seconds
                        Button {
                            rule.intervalSeconds = preset.seconds
                            showingCustomInterval = false
                            try? Store.shared.context.save()
                        } label: {
                            Text(preset.label)
                                .font(.caption)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(selected ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
                        .controlSize(.small)
                    }
                    Button {
                        showingCustomInterval = true
                    } label: {
                        Text("Custom")
                            .font(.caption)
                    }
                    .buttonStyle(showingCustomInterval || !isPreset ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
                    .controlSize(.small)
                }

                if showingCustomInterval || !presetIntervals.contains(where: { $0.seconds == rule.intervalSeconds }) {
                    HStack {
                        TextField("Value", value: $customIntervalValue, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        Picker("", selection: $customIntervalUnit) {
                            Text("seconds").tag(IntervalUnit.seconds)
                            Text("minutes").tag(IntervalUnit.minutes)
                            Text("hours").tag(IntervalUnit.hours)
                        }
                        .labelsHidden()
                        .frame(width: 140)
                        Button("Apply") {
                            rule.intervalSeconds = max(5, customIntervalValue * customIntervalUnit.toSeconds)
                            try? Store.shared.context.save()
                        }
                        Spacer()
                    }
                    .onAppear {
                        let secs = rule.intervalSeconds
                        if secs % 3600 == 0 {
                            customIntervalValue = secs / 3600
                            customIntervalUnit = .hours
                        } else if secs % 60 == 0 {
                            customIntervalValue = secs / 60
                            customIntervalUnit = .minutes
                        } else {
                            customIntervalValue = secs
                            customIntervalUnit = .seconds
                        }
                    }
                }

                Toggle("Align to clock (e.g. every hour at :00)", isOn: Binding(
                    get: { rule.alignToClock },
                    set: { rule.alignToClock = $0; try? Store.shared.context.save() }
                ))
            }
        } else {
            Group {
                if rule.specificMinutesOfDay.isEmpty {
                    Text("No times set — add one below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                let sortedTimes = rule.specificMinutesOfDay.sorted()
            ForEach(0..<sortedTimes.count, id: \.self) { idx in
                let minuteOfDay = sortedTimes[idx]
                    HStack {
                        Text(formatMinuteOfDay(minuteOfDay))
                            .font(.callout.monospacedDigit())
                        Spacer()
                        Button(role: .destructive) {
                            rule.specificMinutesOfDay.removeAll { $0 == minuteOfDay }
                            try? Store.shared.context.save()
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }

                HStack(spacing: 8) {
                    Stepper(value: $newTimeHour, in: 0...23) {
                        Text(String(format: "%02d", newTimeHour)).monospacedDigit()
                    }
                    .fixedSize()
                    Text(":")
                    Stepper(value: $newTimeMinute, in: 0...59, step: 5) {
                        Text(String(format: "%02d", newTimeMinute)).monospacedDigit()
                    }
                    .fixedSize()
                    Button("Add") {
                        let value = newTimeHour * 60 + newTimeMinute
                        if !rule.specificMinutesOfDay.contains(value) {
                            rule.specificMinutesOfDay.append(value)
                            try? Store.shared.context.save()
                        }
                    }
                    .buttonStyle(.glass)
                    Spacer()
                }
            }
        }
    }

    private var daysSection: some View {
        LabeledContent("Days") {
            HStack(spacing: 6) {
                let days = Weekday.allCases
                ForEach(0..<days.count, id: \.self) { index in
                    let day = days[index]
                    let on = rule.daysOfWeekMask & day.bit != 0
                    Button {
                        if on { rule.daysOfWeekMask &= ~day.bit }
                        else { rule.daysOfWeekMask |= day.bit }
                        if rule.daysOfWeekMask == 0 { rule.daysOfWeekMask = 0b1111111 }
                        try? Store.shared.context.save()
                    } label: {
                        Text(day.shortLabel)
                            .font(.caption.monospaced())
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(on ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
                    .help(day.fullLabel)
                }
                Spacer()
                Button("All") {
                    rule.daysOfWeekMask = 0b1111111
                    try? Store.shared.context.save()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                Button("Weekdays") {
                    rule.daysOfWeekMask = 0b0111110
                    try? Store.shared.context.save()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
    }

    private var spacesSection: some View {
        Group {
            Picker("Spaces", selection: Binding(
                get: { rule.spaceMode },
                set: { rule.spaceMode = $0; try? Store.shared.context.save() }
            )) {
                Text("Unified").tag(SpaceMode.unified)
                Text("Per-Space").tag(SpaceMode.perSpace)
                Text("Active only").tag(SpaceMode.activeOnly)
            }
            .pickerStyle(.segmented)
            Text("Unified keeps one wallpaper across every Space and follows you as you switch Spaces. Per-Space and Active-only leave other Spaces untouched and only update the Space that's currently active (macOS API limitation).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var repeatsSection: some View {
        Group {
            Toggle("Allow photos to repeat", isOn: Binding(
                get: { rule.allowRepeats },
                set: { rule.allowRepeats = $0; try? Store.shared.context.save() }
            ))
            if !rule.allowRepeats {
                Stepper("Cooldown: \(rule.repeatCooldownDays) days", value: Binding(
                    get: { rule.repeatCooldownDays },
                    set: { rule.repeatCooldownDays = $0; try? Store.shared.context.save() }
                ), in: 1...365)
            }
        }
    }

    private var nearbySection: some View {
        Group {
            Picker("Photos from", selection: Binding(
                get: { rule.nearbyScope },
                set: { newValue in
                    rule.nearbyScope = newValue
                    try? Store.shared.context.save()
                    if newValue != .worldwide {
                        Task { locationStatus = await LocationService.shared.requestAuthorization() }
                    }
                }
            )) {
                ForEach(RotationRule.NearbyScope.allCases) { scope in
                    Text(scope.label).tag(scope)
                }
            }

            if rule.preferNearby, locationStatus == .denied || locationStatus == .restricted {
                Label("Location access denied — paperpaper is searching worldwide instead. Open System Settings → Privacy & Security → Location Services to fix.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text(rule.nearbyScope.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle("Match daylight", isOn: Binding(
                get: { rule.matchDaylight },
                set: { newValue in
                    rule.matchDaylight = newValue
                    try? Store.shared.context.save()
                    if newValue {
                        Task { locationStatus = await LocationService.shared.requestAuthorization() }
                    }
                }
            ))
            .help("Prefers brighter photos around solar noon and darker ones near night, based on the sun's position where you are.")
        }
    }

    private var topicsSection: some View {
        Group {
            HStack {
                TextField("Add a topic (e.g. brutalism)", text: $newTopic)
                    .onSubmit { addTopic() }
                Button("Add") { addTopic() }
                    .buttonStyle(.glass)
                    .disabled(newTopic.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if filters.topics.isEmpty {
                Text("No topics — rotation will fall back to 'architecture'.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filters.topics, id: \.self) { topic in
                    HStack {
                        Text(topic)
                        Spacer()
                        Button(role: .destructive) { removeTopic(topic) } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private var filtersSection: some View {
        Group {
            LabeledContent("Aspect ratio") {
                HStack(spacing: 12) {
                    Stepper(value: Binding(
                        get: { filters.minAspect },
                        set: { filters.minAspect = min($0, filters.maxAspect); try? Store.shared.context.save() }
                    ), in: 0.5...3.0, step: 0.1) {
                        Text(String(format: "min %.1f", filters.minAspect))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Stepper(value: Binding(
                        get: { filters.maxAspect },
                        set: { filters.maxAspect = max($0, filters.minAspect); try? Store.shared.context.save() }
                    ), in: 0.5...3.0, step: 0.1) {
                        Text(String(format: "max %.1f", filters.maxAspect))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }

            LabeledContent("Country contains") {
                TextField("any", text: Binding(
                    get: { filters.countryContains ?? "" },
                    set: { filters.countryContains = $0.isEmpty ? nil : $0; try? Store.shared.context.save() }
                ))
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
            }

            LabeledContent("Camera contains") {
                TextField("any", text: Binding(
                    get: { filters.cameraContains ?? "" },
                    set: { filters.cameraContains = $0.isEmpty ? nil : $0; try? Store.shared.context.save() }
                ))
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
            }

            LabeledContent("Excluded tags") {
                HStack(spacing: 8) {
                    TextField("e.g. portrait", text: $newExclusion)
                        .onSubmit { addExclusion() }
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 160)
                    Button("Add") { addExclusion() }
                        .buttonStyle(.glass)
                        .disabled(newExclusion.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            if !filters.excludedTags.isEmpty {
                ForEach(filters.excludedTags, id: \.self) { tag in
                    HStack {
                        Text(tag)
                        Spacer()
                        Button(role: .destructive) { removeExclusion(tag) } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    /// Four lines at most: what it's doing, what's holding it back, what
    /// happened last, and the button. Everything that used to be its own
    /// labelled row (Running / Next / Network / Power / Owed / Last photo /
    /// Last trigger / AI text) now collapses into whichever of those lines it
    /// belongs to, and lines with nothing to say don't appear.
    private var statusSection: some View {
        Section("Status") {
            let _ = conditionTick   // re-read the live conditions on each tick

            LabeledContent(engine.isRunning ? "Running" : "Paused") {
                if let owed = engine.owedSince {
                    HStack(spacing: 5) {
                        Image(systemName: "clock.badge.exclamationmark")
                            .foregroundStyle(.orange)
                        Text("Owed since \(owed.formatted(date: .omitted, time: .shortened)) — runs automatically")
                    }
                    .font(.callout)
                } else if let next = engine.nextFireAt {
                    Text(engine.isRunning ? formatNextFire(next) : "Would fire \(formatNextFire(next))")
                        .font(.callout)
                }
            }

            // Only worth a row when a guard is actually armed — otherwise the
            // network and power state are just noise.
            if rule.pauseWhenOffline || rule.pauseOnBattery {
                LabeledContent("Conditions") {
                    HStack(spacing: 12) {
                        if rule.pauseWhenOffline {
                            conditionBadge(ok: network.isConnected,
                                           okText: "Connected",
                                           offText: "Offline",
                                           muted: false)
                        }
                        if rule.pauseOnBattery {
                            conditionBadge(ok: !PowerService.isOnBattery,
                                           okText: "Plugged in",
                                           offText: "On battery",
                                           muted: false)
                        }
                    }
                }
            }

            // One "last run" line. The trigger detail already carries where the
            // photo came from ("Near you · Berkeley, CA"), so it isn't repeated
            // as a separate row, and the AI caption result — which lands 5–30s
            // later — sits underneath rather than in its own labelled row.
            if let trig = engine.lastTrigger {
                LabeledContent("Last run") {
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 5) {
                            Image(systemName: triggerSymbol(trig.kind))
                                .foregroundStyle(triggerColor(trig.kind))
                            Text(trig.label)
                                .multilineTextAlignment(.trailing)
                        }
                        .font(.callout)
                        HStack(spacing: 5) {
                            Text(trig.at.formatted(.relative(presentation: .named)))
                            if let ai = applier.lastEnrichmentStatus {
                                Text("· AI text: \(ai)")
                                    .foregroundStyle(ai.hasPrefix("Succeeded") ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.trailing)
                    }
                }
            }

            if let err = engine.lastError {
                Label(err, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Button {
                Task { await engine.rotateNow() }
            } label: {
                HStack(spacing: 6) {
                    if engine.isRotating {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                    }
                    Text(engine.isRotating ? "Finding a photo…" : "Rotate now")
                }
            }
            .buttonStyle(.glass)
            .disabled(engine.isRotating)
        }
        .task {
            // Refresh the live condition readouts every few seconds while the
            // Status panel is visible.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                conditionTick &+= 1
            }
        }
    }

    @ViewBuilder
    private func conditionBadge(ok: Bool, okText: String, offText: String, muted: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(muted ? Color.gray : (ok ? Color.green : Color.orange))
                .frame(width: 7, height: 7)
            Text(ok ? okText : offText)
                .foregroundStyle(muted ? .secondary : .primary)
            if muted {
                Text("(rule off)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.callout)
    }

    private func triggerSymbol(_ kind: RotationEngine.TriggerStatus.Kind) -> String {
        switch kind {
        case .rotated: return "checkmark.circle.fill"
        case .skipped: return "pause.circle.fill"
        case .failed:  return "xmark.circle.fill"
        }
    }

    private func triggerColor(_ kind: RotationEngine.TriggerStatus.Kind) -> Color {
        switch kind {
        case .rotated: return .green
        case .skipped: return .orange
        case .failed:  return .red
        }
    }

    // MARK: - Helpers

    private func formatMinuteOfDay(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    private func formatNextFire(_ date: Date) -> String {
        let seconds = date.timeIntervalSinceNow
        let formatter = DateFormatter()
        formatter.dateFormat = seconds > 86400 ? "EEE HH:mm" : "HH:mm:ss"
        return formatter.string(from: date)
    }

    private func addTopic() {
        let t = newTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if !filters.topics.contains(t) {
            filters.topics.append(t)
            try? Store.shared.context.save()
        }
        newTopic = ""
    }

    private func removeTopic(_ topic: String) {
        filters.topics.removeAll { $0 == topic }
        try? Store.shared.context.save()
    }

    private func addExclusion() {
        let t = newExclusion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if !filters.excludedTags.contains(t) {
            filters.excludedTags.append(t)
            try? Store.shared.context.save()
        }
        newExclusion = ""
    }

    private func removeExclusion(_ tag: String) {
        filters.excludedTags.removeAll { $0 == tag }
        try? Store.shared.context.save()
    }
}

enum IntervalUnit {
    case seconds, minutes, hours
    var toSeconds: Int {
        switch self {
        case .seconds: 1
        case .minutes: 60
        case .hours: 3600
        }
    }
}

struct IntervalPreset: Hashable, Identifiable {
    let label: String
    let seconds: Int
    var id: Int { seconds }
}

/// Type-erased primitive button style so conditional expressions stay well-typed.
struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let _makeBody: (Configuration) -> AnyView

    init<S: PrimitiveButtonStyle>(_ style: S) {
        self._makeBody = { configuration in
            AnyView(style.makeBody(configuration: configuration))
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        _makeBody(configuration)
    }
}

#Preview {
    RotationView()
        .modelContainer(Store.shared.container)
        .frame(width: 720, height: 600)
}
