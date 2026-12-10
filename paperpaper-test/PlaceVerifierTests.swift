import Testing
import Foundation
@testable import paperpaper

@MainActor
struct RegionHintTests {
    /// The bug this whole gate exists for: a bare-city query can't tell
    /// Berkeley, California from Berkeley, Gloucestershire.
    @Test func disambiguatedCityCarriesItsContext() {
        let region = LocationService.Region(
            displayName: "Berkeley, CA",
            cityName: "Berkeley",
            regionName: "United States",
            countryCode: "US",
            latitude: 37.8715,
            longitude: -122.2730
        )
        #expect(region.adminContext == "CA")
        // The ladder's finest rung: city + its disambiguating context.
        #expect(region.disambiguatedCity == "Berkeley CA")
    }

    @Test func cityWithNoContextFallsBackToBareCity() {
        let region = LocationService.Region(
            displayName: "Barcelona",
            cityName: "Barcelona",
            regionName: "Spain",
            countryCode: "ES"
        )
        #expect(region.adminContext == nil)
        #expect(region.disambiguatedCity == "Barcelona")
    }
}

@MainActor
struct PlaceVerifierTests {
    private var berkeley: LocationService.Region {
        LocationService.Region(
            displayName: "Berkeley, CA",
            cityName: "Berkeley",
            regionName: "United States",
            countryCode: "US",
            latitude: 37.8715,
            longitude: -122.2730
        )
    }

    @Test func rejectsSameCityNameInAnotherCountry() {
        // Berkeley, Gloucestershire — exactly what the Unsplash keyword search
        // hands back for a "Berkeley" query.
        let candidate = PlaceVerifier.Candidate(
            city: "Berkeley",
            country: "United Kingdom",
            placeName: "Berkeley Castle"
        )
        let verdict = PlaceVerifier.verify(candidate: candidate, region: berkeley, radiusKm: 150, strictness: .local)
        #expect(verdict.isRejected)
    }

    @Test func confirmsSameCityInSameCountry() {
        let candidate = PlaceVerifier.Candidate(city: "Berkeley", country: "USA")
        let verdict = PlaceVerifier.verify(candidate: candidate, region: berkeley, radiusKm: 150, strictness: .local)
        if case .confirmed(let confidence) = verdict {
            #expect(confidence > 0.9)
        } else {
            Issue.record("expected confirmed, got \(verdict)")
        }
    }

    @Test func coordinatesInsideRadiusConfirm() {
        // Oakland — 8 km from Berkeley.
        let candidate = PlaceVerifier.Candidate(latitude: 37.8044, longitude: -122.2712)
        let verdict = PlaceVerifier.verify(candidate: candidate, region: berkeley, radiusKm: 150, strictness: .local)
        if case .confirmed(let confidence) = verdict {
            #expect(confidence > 0.9)
        } else {
            Issue.record("expected confirmed, got \(verdict)")
        }
    }

    @Test func coordinatesOutsideRadiusReject() {
        // London.
        let candidate = PlaceVerifier.Candidate(latitude: 51.5072, longitude: -0.1276)
        let verdict = PlaceVerifier.verify(candidate: candidate, region: berkeley, radiusKm: 150, strictness: .local)
        #expect(verdict.isRejected)
    }

    @Test func closerPhotosScoreHigherThanFartherOnes() {
        let oakland = PlaceVerifier.verify(
            candidate: .init(latitude: 37.8044, longitude: -122.2712),
            region: berkeley, radiusKm: 150, strictness: .local
        )
        let sacramento = PlaceVerifier.verify(
            candidate: .init(latitude: 38.5816, longitude: -121.4944),
            region: berkeley, radiusKm: 150, strictness: .local
        )
        #expect(oakland.score > sacramento.score)
        #expect(sacramento.score > PlaceVerifier.Verdict.unknown.score)
    }

    @Test func noLocationDataIsUnknownNotRejected() {
        // Most Unsplash photos look like this. Rejecting them would mean
        // never rotating.
        let verdict = PlaceVerifier.verify(
            candidate: .init(text: "a glass tower at dusk"),
            region: berkeley, radiusKm: 150, strictness: .local
        )
        #expect(verdict == .unknown)
    }

    @Test func descriptionMentioningTheCityCountsAsWeakEvidence() {
        let verdict = PlaceVerifier.verify(
            candidate: .init(text: "Sather Tower on the Berkeley campus"),
            region: berkeley, radiusKm: 150, strictness: .local
        )
        if case .confirmed = verdict {} else {
            Issue.record("expected confirmed, got \(verdict)")
        }
    }

    @Test func worldwideRungDoesNotVerifyAnything() {
        let candidate = PlaceVerifier.Candidate(city: "Kyoto", country: "Japan", latitude: 35.0116, longitude: 135.7681)
        let verdict = PlaceVerifier.verify(candidate: candidate, region: berkeley, radiusKm: 150, strictness: .off)
        #expect(verdict == .unknown)
    }

    @Test func countryModeAllowsFarAwayPhotosInTheSameCountry() {
        // New York — 4,000 km from Berkeley, same country.
        let candidate = PlaceVerifier.Candidate(
            city: "New York", country: "United States",
            latitude: 40.7128, longitude: -74.0060
        )
        let verdict = PlaceVerifier.verify(
            candidate: candidate, region: berkeley,
            radiusKm: PlaceVerifier.countryModeRadiusKm, strictness: .local
        )
        if case .confirmed = verdict {} else {
            Issue.record("expected confirmed, got \(verdict)")
        }
    }

    @Test func countryModeStillRejectsAnotherCountry() {
        let candidate = PlaceVerifier.Candidate(
            city: "Kyoto", country: "Japan",
            latitude: 35.0116, longitude: 135.7681
        )
        let verdict = PlaceVerifier.verify(
            candidate: candidate, region: berkeley,
            radiusKm: PlaceVerifier.countryModeRadiusKm, strictness: .local
        )
        #expect(verdict.isRejected)
    }

    @Test func countryAliasesMatch() {
        for spelling in ["USA", "United States of America", "united states", "US", "America"] {
            #expect(PlaceVerifier.countryMatches(spelling, region: berkeley) == true, "\(spelling) should match")
        }
        for spelling in ["United Kingdom", "Japan", "Australia", "Austria"] {
            #expect(PlaceVerifier.countryMatches(spelling, region: berkeley) == false, "\(spelling) should not match")
        }
        #expect(PlaceVerifier.countryMatches(nil, region: berkeley) == nil)
    }

    /// Substring matching used to wave these through — every pair is two
    /// different countries whose names contain one another.
    @Test func neighbouringCountryNamesDoNotMatch() {
        func region(_ code: String, _ name: String) -> LocationService.Region {
            LocationService.Region(displayName: name, cityName: nil, regionName: name, countryCode: code)
        }
        #expect(PlaceVerifier.countryMatches("Nigeria", region: region("NE", "Niger")) == false)
        #expect(PlaceVerifier.countryMatches("South Sudan", region: region("SD", "Sudan")) == false)
        #expect(PlaceVerifier.countryMatches("Papua New Guinea", region: region("GN", "Guinea")) == false)
        #expect(PlaceVerifier.countryMatches("Equatorial Guinea", region: region("GN", "Guinea")) == false)
        #expect(PlaceVerifier.countryMatches("Dominican Republic", region: region("DM", "Dominica")) == false)
        #expect(PlaceVerifier.countryMatches("New South Wales", region: region("GB", "United Kingdom")) == false)
        // …while the messy-but-genuine spellings still match.
        #expect(PlaceVerifier.countryMatches("United States of America", region: berkeley) == true)
        #expect(PlaceVerifier.countryMatches("England, UK", region: region("GB", "United Kingdom")) == true)
    }

    /// Country mode allows the whole country, but must still rank the photo
    /// down the street above the one 4,000 km away.
    @Test func countryModeStillPrefersCloserPhotos() {
        let nearby = PlaceVerifier.verify(
            candidate: .init(city: "Oakland", country: "United States", latitude: 37.8044, longitude: -122.2712),
            region: berkeley, radiusKm: PlaceVerifier.countryModeRadiusKm, strictness: .local
        )
        let faraway = PlaceVerifier.verify(
            candidate: .init(city: "New York", country: "United States", latitude: 40.7128, longitude: -74.0060),
            region: berkeley, radiusKm: PlaceVerifier.countryModeRadiusKm, strictness: .local
        )
        #expect(nearby.score > faraway.score)
    }

    /// Coordinates close by are proof enough of the country even when the
    /// metadata never says which country it is.
    @Test func countryModeAcceptsCloseCoordinatesWithNoCountryString() {
        let verdict = PlaceVerifier.verify(
            candidate: .init(latitude: 37.8044, longitude: -122.2712),
            region: berkeley, radiusKm: PlaceVerifier.countryModeRadiusKm, strictness: .local
        )
        if case .confirmed = verdict {} else {
            Issue.record("expected confirmed, got \(verdict)")
        }
    }

    @Test func britishSubNationsCountAsTheUK() {
        let london = LocationService.Region(
            displayName: "London, England",
            cityName: "London",
            regionName: "United Kingdom",
            countryCode: "GB"
        )
        #expect(PlaceVerifier.countryMatches("England", region: london) == true)
        #expect(PlaceVerifier.countryMatches("Scotland", region: london) == true)
        #expect(PlaceVerifier.countryMatches("United States", region: london) == false)
    }
}
