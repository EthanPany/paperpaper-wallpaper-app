import Foundation
import CoreLocation

/// Decides whether a candidate photo is actually *where we asked for*.
///
/// Unsplash search is plain keyword matching over titles, tags and location
/// strings — it has no idea that the "Berkeley" you meant is the one in
/// California and not the one in Gloucestershire, or that "Cambridge" is
/// ambiguous, or that half the "Springfield" photos on Earth are the wrong
/// Springfield. That is the entire cause of "I'm in Berkeley and it gave me a
/// photo from the UK": the query was right, the *results* were not.
///
/// So we verify after the fetch rather than trusting the search. Everything
/// here is pure and deterministic — coordinates and country strings that
/// Unsplash already hands us — which makes it both far more accurate and far
/// cheaper than asking a vision model "is this Berkeley?". A model looking at
/// a photo of a Victorian high street genuinely cannot tell those two
/// Berkeleys apart; `location.country == "United Kingdom"` can.
enum PlaceVerifier {

    /// What we know about where a candidate photo was taken.
    struct Candidate: Sendable, Equatable {
        var city: String?
        var country: String?
        var placeName: String?
        var latitude: Double?
        var longitude: Double?
        /// Description + alt text + tags, joined. The weakest signal, used
        /// only when there's no structured location at all.
        var text: String?

        init(city: String? = nil, country: String? = nil, placeName: String? = nil,
             latitude: Double? = nil, longitude: Double? = nil, text: String? = nil) {
            self.city = city
            self.country = country
            self.placeName = placeName
            self.latitude = latitude
            self.longitude = longitude
            self.text = text
        }
    }

    /// How confident we are that a candidate is near the user.
    enum Verdict: Sendable, Equatable {
        /// Positively placed near the user. Payload is 0…1 confidence.
        case confirmed(Double)
        /// No usable location data — could be anywhere. Not a rejection:
        /// most Unsplash photos carry no location at all, so rejecting these
        /// would mean never rotating.
        case unknown
        /// Positively placed somewhere else. Payload explains where, for logs
        /// and the Schedule → Status panel.
        case rejected(String)

        var isRejected: Bool { if case .rejected = self { return true }; return false }

        /// Rank weight for `pickBest`. Confirmed photos always outrank
        /// unknown ones; rejected photos never reach ranking.
        var score: Double {
            switch self {
            case .confirmed(let c): return 0.5 + 0.5 * min(max(c, 0), 1)
            case .unknown: return 0.25
            case .rejected: return 0
            }
        }
    }

    /// How strictly to apply the gate for a given query rung.
    enum Strictness: Sendable {
        /// City-level rung — a country mismatch or an out-of-radius photo is
        /// a hard reject.
        case local
        /// Country-level rung — only a country mismatch rejects.
        case regional
        /// Worldwide topic fallback — no geographic claim, nothing to verify.
        case off
    }

    /// Core check. `radiusKm` only applies when BOTH the candidate and the
    /// user have coordinates.
    static func verify(
        candidate: Candidate,
        region: LocationService.Region?,
        radiusKm: Double,
        strictness: Strictness
    ) -> Verdict {
        guard strictness != .off else { return .unknown }
        guard let region else { return .unknown }

        // A radius this large means the user picked "anywhere in my country" —
        // distance stops being the gate and the country string takes over.
        let countryOnly = radiusKm >= countryModeRadiusKm

        // 1. Coordinates — the strongest signal, and the only one that can
        //    distinguish "same country, 3,000 km away" from "down the street".
        if let lat = candidate.latitude, let lon = candidate.longitude,
           let userLat = region.latitude, let userLon = region.longitude {
            let distance = CLLocation(latitude: lat, longitude: lon)
                .distance(from: CLLocation(latitude: userLat, longitude: userLon)) / 1000
            let sameCountry = countryMatches(candidate.country, region: region)

            if !countryOnly, distance <= radiusKm {
                // Closer ⇒ higher confidence, so `pickBest` prefers the photo
                // from your own neighbourhood over one two towns over.
                return .confirmed(1 - (distance / max(radiusKm, 1)) * 0.4)
            }
            // Out of radius (or country mode): the country decides whether the
            // photo is allowed — but distance still decides how it RANKS, so
            // country mode doesn't systematically hand you the farthest photo
            // in the pool.
            if countryOnly || strictness == .regional {
                let proximity = max(0, 1 - distance / 2000)
                if sameCountry == true { return .confirmed((countryOnly ? 0.6 : 0.45) + 0.3 * proximity) }
                if sameCountry == false { return .rejected("in \(candidate.country ?? "another country")") }
                guard countryOnly else { return .rejected(String(format: "%.0f km away", distance)) }
                // Country mode with coordinates but no country string: a photo
                // taken this close is in your country whatever the metadata
                // forgot to say.
                return distance <= Double(RotationRule.areaRadiusKm)
                    ? .confirmed(0.6 + 0.3 * proximity)
                    : .unknown
            }
            return .rejected(String(format: "%.0f km away", distance))
        }

        // 2. Country string — catches exactly the Berkeley CA / Berkeley UK
        //    case, where the city name matches and the country does not.
        if let match = countryMatches(candidate.country, region: region) {
            if !match {
                return .rejected("in \(candidate.country ?? "another country")")
            }
            // Same country. A city match on top of that is as good as it gets
            // without coordinates.
            if let userCity = region.cityName?.trimmedLower, !userCity.isEmpty {
                let candidateCity = candidate.city?.trimmedLower ?? ""
                let place = candidate.placeName?.trimmedLower ?? ""
                if candidateCity == userCity || place.contains(userCity) {
                    return .confirmed(0.95)
                }
            }
            return .confirmed(strictness == .local ? 0.55 : 0.7)
        }

        // 3. No structured location. Fall back to free text — a description or
        //    tag naming the user's city is weak but real evidence.
        if strictness == .local,
           let text = candidate.text?.trimmedLower, !text.isEmpty,
           let userCity = region.cityName?.trimmedLower, !userCity.isEmpty,
           text.contains(userCity) {
            return .confirmed(0.5)
        }

        return .unknown
    }

    /// Lowercased word tokens, punctuation dropped. "England, U.K." →
    /// ["england", "u", "k"] — good enough, since the alias table carries the
    /// forms that actually appear.
    private static func tokenize(_ value: String) -> [String] {
        value.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// At or above this radius the gate switches from "within N km of you" to
    /// "anywhere in your country" — half the Earth's circumference, so no real
    /// distance can exceed it.
    static let countryModeRadiusKm: Double = 20_000

    /// `nil` when the candidate has no country string to compare.
    /// `true` / `false` when it does.
    static func countryMatches(_ candidateCountry: String?, region: LocationService.Region) -> Bool? {
        guard let raw = candidateCountry?.trimmedLower, !raw.isEmpty else { return nil }
        let accepted = acceptedCountryNames(for: region)
        guard !accepted.isEmpty else { return nil }
        if accepted.contains(raw) { return true }
        // Unsplash country strings are user-entered and messy ("USA",
        // "United States of America", "England, UK"), so an exact match isn't
        // enough — but a plain substring match is far too loose. "Niger" is
        // inside "Nigeria", "Sudan" inside "South Sudan", "Wales" inside "New
        // South Wales", "Dominica" inside "Dominican Republic": every one of
        // those is a different country, and waving them through is precisely
        // the cross-border mistake this gate exists to stop. Compare whole
        // words, and only accept when one name is a leading run of the other
        // ("United States" ⊂ "United States of America", "England" ⊂
        // "England, UK") — never a trailing one.
        let rawTokens = tokenize(raw)
        guard !rawTokens.isEmpty else { return false }
        for name in accepted {
            let nameTokens = tokenize(name)
            guard !nameTokens.isEmpty else { continue }
            if rawTokens == nameTokens { return true }
            let shorter = rawTokens.count < nameTokens.count ? rawTokens : nameTokens
            let longer = rawTokens.count < nameTokens.count ? nameTokens : rawTokens
            if Array(longer.prefix(shorter.count)) == shorter { return true }
        }
        return false
    }

    /// Every string we'd accept as "the user's country": the localized name,
    /// the ISO code, and the well-known informal names for the two countries
    /// whose sub-nations get written in instead ("England" for GB, "USA" for US).
    static func acceptedCountryNames(for region: LocationService.Region) -> Set<String> {
        var names = Set<String>()
        if let code = region.countryCode?.trimmedLower, !code.isEmpty {
            names.insert(code)
            if let localized = Locale.current.localizedString(forRegionCode: code.uppercased())?.trimmedLower {
                names.insert(localized)
            }
            names.formUnion(aliases[code.uppercased()] ?? [])
        }
        if let country = region.regionName?.trimmedLower, !country.isEmpty {
            names.insert(country)
        }
        return names
    }

    /// Informal / sub-national names that appear in Unsplash's free-text
    /// country field. Only the cases that actually bite: the UK's four
    /// nations, and the many ways people write the United States.
    private static let aliases: [String: Set<String>] = [
        "US": ["usa", "u.s.", "u.s.a.", "united states of america", "america"],
        "GB": ["uk", "u.k.", "great britain", "britain", "england", "scotland", "wales", "northern ireland"],
        "AE": ["uae", "emirates"],
        "KR": ["south korea", "republic of korea"],
        "CZ": ["czechia", "czech republic"],
        "NL": ["holland", "the netherlands"],
    ]
}

extension PlaceVerifier.Candidate {
    /// Build a candidate from the Unsplash API shape.
    init(unsplash: UnsplashPhoto) {
        let text = [
            unsplash.description,
            unsplash.alt_description,
            (unsplash.tags ?? []).map(\.title).joined(separator: " "),
        ].compactMap { $0 }.joined(separator: " ")
        self.init(
            city: unsplash.location?.city,
            country: unsplash.location?.country,
            placeName: unsplash.location?.name,
            latitude: unsplash.location?.position?.latitude,
            longitude: unsplash.location?.position?.longitude,
            text: text.isEmpty ? nil : text
        )
    }
}

private extension String {
    var trimmedLower: String {
        trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
