import Foundation
import SwiftData

@Model
final class RotationRule {
    var enabled: Bool = false
    var scheduleModeRaw: String = ScheduleMode.interval.rawValue
    var intervalSeconds: Int = 3600
    var alignToClock: Bool = true
    var specificMinutesOfDay: [Int] = [8 * 60, 12 * 60, 18 * 60]
    var daysOfWeekMask: Int = 0b1111111  // Sun..Sat — all days by default
    var nightIntervalSeconds: Int = 3600
    var dayNightModeRaw: String = DayNightMode.off.rawValue
    var dayStartHour: Int = 7
    var nightStartHour: Int = 20
    var spaceModeRaw: String = SpaceMode.unified.rawValue
    var allowRepeats: Bool = false
    var repeatCooldownDays: Int = 30
    /// Bias each rotation's Unsplash query toward the user's current city /
    /// country so the wallpaper reflects where you actually are. On by default
    /// — this is the core "based on your location" behavior. Falls back to the
    /// bare topic automatically when location is denied or unresolved, so it's
    /// safe to default on even before the user grants permission.
    var preferNearby: Bool = true
    var matchDaylight: Bool = false
    /// How far from you a photo may have been taken and still count as
    /// "nearby", in kilometres. Only applied when both the photo and you have
    /// coordinates. 150 km ≈ "my metro area and the region around it" — wide
    /// enough that a city with thin Unsplash coverage still finds something,
    /// tight enough that it never lands on another continent.
    var nearbyRadiusKm: Int = 150
    /// When on, a location-biased rotation refuses photos we could not
    /// positively place near you — rather than falling back to an unverified
    /// one. Off by default: most Unsplash photos carry no location metadata at
    /// all, so strict mode rotates much less often.
    var strictNearby: Bool = false
    /// Skip a scheduled rotation when there's no usable network path (fetching
    /// from Unsplash would just error). On by default — it's strictly better
    /// than burning a tick on a guaranteed failure. The engine retries shortly
    /// after instead of waiting a whole interval.
    var pauseWhenOffline: Bool = true
    /// Skip a scheduled rotation while running on battery (power adapter
    /// unplugged). Off by default — opt-in for users who want to conserve power
    /// or cellular-tethered bandwidth.
    var pauseOnBattery: Bool = false
    var updatedAt: Date = Date.distantPast

    init(
        enabled: Bool = false,
        scheduleMode: ScheduleMode = .interval,
        intervalSeconds: Int = 3600,
        alignToClock: Bool = true,
        specificMinutesOfDay: [Int] = [8 * 60, 12 * 60, 18 * 60],
        daysOfWeekMask: Int = 0b1111111,
        nightIntervalSeconds: Int = 3600,
        dayNightMode: DayNightMode = .off,
        dayStartHour: Int = 7,
        nightStartHour: Int = 20,
        spaceMode: SpaceMode = .unified,
        allowRepeats: Bool = false,
        repeatCooldownDays: Int = 30,
        preferNearby: Bool = true,
        matchDaylight: Bool = false,
        nearbyRadiusKm: Int = 150,
        strictNearby: Bool = false,
        pauseWhenOffline: Bool = true,
        pauseOnBattery: Bool = false
    ) {
        self.enabled = enabled
        self.scheduleModeRaw = scheduleMode.rawValue
        self.intervalSeconds = intervalSeconds
        self.alignToClock = alignToClock
        self.specificMinutesOfDay = specificMinutesOfDay
        self.daysOfWeekMask = daysOfWeekMask
        self.nightIntervalSeconds = nightIntervalSeconds
        self.dayNightModeRaw = dayNightMode.rawValue
        self.dayStartHour = dayStartHour
        self.nightStartHour = nightStartHour
        self.spaceModeRaw = spaceMode.rawValue
        self.allowRepeats = allowRepeats
        self.repeatCooldownDays = repeatCooldownDays
        self.preferNearby = preferNearby
        self.matchDaylight = matchDaylight
        self.nearbyRadiusKm = nearbyRadiusKm
        self.strictNearby = strictNearby
        self.pauseWhenOffline = pauseWhenOffline
        self.pauseOnBattery = pauseOnBattery
        self.updatedAt = .now
    }

    var scheduleMode: ScheduleMode {
        get { ScheduleMode(rawValue: scheduleModeRaw) ?? .interval }
        set { scheduleModeRaw = newValue.rawValue }
    }

    var dayNightMode: DayNightMode {
        get { DayNightMode(rawValue: dayNightModeRaw) ?? .off }
        set { dayNightModeRaw = newValue.rawValue }
    }

    var spaceMode: SpaceMode {
        get { SpaceMode(rawValue: spaceModeRaw) ?? .unified }
        set { spaceModeRaw = newValue.rawValue }
    }

    /// How close "nearby" has to be, as a single user-facing choice.
    ///
    /// `preferNearby`, `nearbyRadiusKm` and `strictNearby` are three knobs that
    /// only make sense in a handful of combinations, and asking someone to
    /// reason about all three separately is how a settings pane turns into a
    /// control panel. This projects them onto one list.
    enum NearbyScope: String, CaseIterable, Identifiable, Sendable {
        case worldwide
        case city
        case area
        case country
        case confirmedOnly

        var id: String { rawValue }

        var label: String {
            switch self {
            case .worldwide: return "Anywhere in the world"
            case .city: return "My city"
            case .area: return "My area"
            case .country: return "My country"
            case .confirmedOnly: return "Only confirmed near me"
            }
        }

        var detail: String {
            switch self {
            case .worldwide:
                return "Photos on your topics from anywhere. Your location is never used."
            case .city:
                return "Within about 25 km. Falls back to wider searches when your city has few photos."
            case .area:
                return "Within about 150 km — your city and the region around it."
            case .country:
                return "Anywhere in the same country as you."
            case .confirmedOnly:
                return "Within about 150 km, and only photos whose own location data proves it. Rotates less often, never surprises you."
            }
        }
    }

    static let cityRadiusKm = 25
    static let areaRadiusKm = 150

    var nearbyScope: NearbyScope {
        get {
            guard preferNearby else { return .worldwide }
            if strictNearby { return .confirmedOnly }
            if Double(nearbyRadiusKm) >= PlaceVerifier.countryModeRadiusKm { return .country }
            if nearbyRadiusKm <= Self.cityRadiusKm { return .city }
            return .area
        }
        set {
            switch newValue {
            case .worldwide:
                preferNearby = false
                strictNearby = false
            case .city:
                preferNearby = true
                strictNearby = false
                nearbyRadiusKm = Self.cityRadiusKm
            case .area:
                preferNearby = true
                strictNearby = false
                nearbyRadiusKm = Self.areaRadiusKm
            case .country:
                preferNearby = true
                strictNearby = false
                nearbyRadiusKm = Int(PlaceVerifier.countryModeRadiusKm)
            case .confirmedOnly:
                preferNearby = true
                strictNearby = true
                nearbyRadiusKm = Self.areaRadiusKm
            }
        }
    }
}
