import Foundation
import os
#if canImport(MapKit)
import MapKit
#endif

/// Vision + tool-using agent that enriches a Photo with building / place info.
///
/// Pipeline:
///   1. Load the image, downscale, and feed it to the vision model along
///      with everything we know about the photo (description, tags, EXIF GPS,
///      area string, nearby landmarks from a first-pass MapKit search).
///   2. Hand the model three tools:
///        - `mapkit_search`  → live MapKit local-search (queries can target
///                              other coordinates, useful when the photographer
///                              shot a landmark from a distance).
///        - `web_search`     → Ollama-hosted web search. Enabled whenever an
///                              Ollama API key is present in the keychain.
///        - `commit_enrichment` (TERMINAL) → final write of the enrichment
///                              fields. Loop exits when this fires.
///   3. Iterate up to 4 turns. If the model never calls `commit_enrichment`,
///      try to parse a JSON commit from the last text response as a fallback.
///
/// Returns nil only when nothing usable could be produced (Ollama unreachable,
/// model unable to commit). Caller treats nil as "leave fields blank".
@MainActor
enum ArchitectureAgent {
    private static let log = Logger(subsystem: "me.ethanpan.paperpaper", category: "arch-agent")
    private static let maxIterations = 4

    struct Confirmed: Sendable {
        var name: String
        /// 1-sentence intro. Kept under `oneSentence` so existing call sites
        /// (widget payload, NowView card) keep reading what they always read.
        var oneSentence: String?
        /// 2–3 sentence intro for medium widgets / NowView main caption.
        var blurbMedium: String?
        /// 3–5 sentence essay for systemLarge widget / detail panes.
        var blurbLong: String?
        /// More-specific place description (e.g. "Brooklyn Bridge Park,
        /// Brooklyn, NY") that the agent committed via `commit_enrichment`'s
        /// `location` field. Backfills photo.locationName when Unsplash gave
        /// us only a country.
        var location: String?
    }

    struct NearbyPOI: Sendable {
        var name: String
        var category: String?
        var distanceMeters: Double?
        var address: String?
    }

    /// Top-level entry. Pass the original image URL so the model can SEE it.
    ///
    /// `searchQuery` / `searchWasLocationBiased` describe HOW this photo was
    /// surfaced (the Unsplash query the rotation engine used, and whether that
    /// query was biased toward the user's area or a worldwide topic fallback).
    /// This is the missing context that stops the agent guessing a famous
    /// landmark from a silhouette: a photo from a *worldwide* "architecture"
    /// search is almost certainly NOT near the user, so the agent is told to
    /// stay generic instead of inventing a place.
    static func confirm(
        for photo: Photo,
        imageFileURL: URL?,
        searchQuery: String? = nil,
        searchWasLocationBiased: Bool = false,
        resuming session: Session? = nil
    ) async -> Confirmed? {
        // Continue the locality conversation when we have one: same system
        // prompt, same metadata, same image — so the provider serves all of it
        // from its prompt cache and we pay only for the new turn.
        var messages: [OllamaChatMessage]
        if let session {
            messages = session.messages
            messages.append(OllamaChatMessage(
                role: "user",
                content: enrichmentHandoffPrompt(),
                images: nil, tool_calls: nil, tool_name: nil
            ))
            log.info("agent: resuming locality session (\(session.messages.count, privacy: .public) messages) for \(photo.unsplashID, privacy: .public)")
        } else {
            messages = await baseMessages(
                for: photo,
                imageFileURL: imageFileURL,
                searchQuery: searchQuery,
                searchWasLocationBiased: searchWasLocationBiased
            )
        }

        let tools = activeTools()
        let gps = photoGPS(photo)

        // Agentic loop.
        for iteration in 0..<maxIterations {
            let assistant: OllamaChatMessage
            do {
                assistant = try await OllamaService.shared.chat(messages: messages, tools: tools, temperature: 0.2)
            } catch {
                log.error("agent: chat failed iter=\(iteration, privacy: .public) err=\(error.localizedDescription, privacy: .public)")
                return nil
            }

            // Append the assistant turn so subsequent tool messages have context.
            messages.append(assistant)

            // 1) Did the assistant request tool calls?
            if let calls = assistant.tool_calls, !calls.isEmpty {
                log.info("agent iter=\(iteration, privacy: .public): \(calls.count, privacy: .public) tool call(s)")
                for call in calls {
                    let name = call.function.name
                    if name == "commit_enrichment" {
                        if let confirmed = decodeCommit(call.function.arguments) {
                            log.info("agent: commit via tool — name=\(confirmed.name, privacy: .public)")
                            return confirmed
                        } else {
                            log.error("agent: commit args could not be decoded")
                        }
                    } else if name == "mapkit_search" {
                        let result = await runMapKitSearch(call.function.arguments, defaultGPS: gps)
                        messages.append(toolResultMessage(name: name, json: result))
                    } else if name == "web_search" {
                        let result = await runWebSearch(call.function.arguments)
                        messages.append(toolResultMessage(name: name, json: result))
                    } else {
                        // Small models routinely fabricate tool names ("The
                        // Landmark Tavern") instead of calling commit_enrichment.
                        // If the args themselves contain commit-like fields,
                        // treat the call as if the model meant commit_enrichment.
                        // This pattern (tool name = building name) was the
                        // dominant failure mode on qwen3-vl:2b.
                        if let confirmed = decodeCommit(call.function.arguments) {
                            log.info("agent: rescued commit from unknown tool '\(name, privacy: .public)' — name=\(confirmed.name, privacy: .public)")
                            return confirmed
                        }
                        log.error("agent: unknown tool \(name, privacy: .public)")
                        messages.append(toolResultMessage(name: name, json: "{\"error\":\"unknown tool — call commit_enrichment instead\"}"))
                    }
                }
                continue
            }

            // 2) No tool call — is the text a JSON commit fallback?
            if let confirmed = decodeCommitFromText(assistant.content) {
                log.info("agent: commit via text-JSON fallback — name=\(confirmed.name, privacy: .public)")
                return confirmed
            }

            // 3) Plain text. Nudge the model to commit on the next turn.
            log.info("agent iter=\(iteration, privacy: .public): no tool / no JSON, prompting commit")
            messages.append(OllamaChatMessage(
                role: "user",
                content: "Now call the `commit_enrichment` tool with your final answer. Required fields: location, blurb_short (1 sentence), blurb_medium (2–3 sentences), blurb_long (3–5 sentences). Optional: building_name (null if no specific subject). If you don't know an architect or year, just don't mention it in the blurb — never invent.",
                images: nil, tool_calls: nil, tool_name: nil
            ))
        }

        // Final commit-forcing pass. Drop tools entirely and ask for a JSON
        // object in the content directly — this gets us past small models
        // that are stuck in a tool-call loop without ever calling
        // commit_enrichment. We strip the multimodal turns to reduce token
        // cost and keep the system prompt + the original user prompt.
        log.info("agent: loop ended without commit, attempting forced text-JSON commit")
        let forcedPrompt = """
        STOP using tools. You have failed to commit \(maxIterations) times in a row.

        Reply with ONLY a single JSON object — no prose, no markdown fences, no
        tool calls. The object MUST contain these 5 keys exactly:

        {
          "building_name": <string or null>,
          "location": <string, REQUIRED, "Anchor, City, Country">,
          "blurb_short": <string, REQUIRED, 1 sentence ≤ 18 words>,
          "blurb_medium": <string, REQUIRED, 2–3 sentences ≤ 55 words>,
          "blurb_long": <string, REQUIRED, 3–5 sentences ≤ 130 words>
        }

        Architect / year / style do NOT have their own fields. Weave them into
        blurb_medium and blurb_long when you know them; omit when you don't —
        never invent.
        """
        messages.append(OllamaChatMessage(
            role: "user",
            content: forcedPrompt,
            images: nil, tool_calls: nil, tool_name: nil
        ))
        do {
            let final = try await OllamaService.shared.chat(messages: messages, tools: [], temperature: 0.1)
            if let confirmed = decodeCommitFromText(final.content) {
                log.info("agent: commit via forced text-JSON pass — name=\(confirmed.name, privacy: .public)")
                return confirmed
            }
            log.info("agent: forced text-JSON pass yielded no parsable commit (content=\(final.content.prefix(120), privacy: .public))")
        } catch {
            log.error("agent: forced text-JSON commit failed: \(error.localizedDescription, privacy: .public)")
        }

        log.info("agent: loop ended without commit")
        return nil
    }


    /// Geographic anchor for the photo: EXIF GPS first (exact capture point),
    /// else the Unsplash API's photo coordinates. Unsplash strips GPS from most
    /// downloads, so the API position is what usually fires.
    private static func photoGPS(_ photo: Photo) -> (lat: Double, lon: Double)? {
        if let lat = photo.exif?.latitude, let lon = photo.exif?.longitude {
            return (lat, lon)
        }
        if let lat = photo.locationLatitude, let lon = photo.locationLongitude {
            return (lat, lon)
        }
        return nil
    }

    /// System prompt + the single user turn carrying the photo's metadata and
    /// the image. Identical bytes for the locality screen and the enrichment,
    /// which is what makes the second call a prompt-cache hit.
    private static func baseMessages(
        for photo: Photo,
        imageFileURL: URL?,
        searchQuery: String?,
        searchWasLocationBiased: Bool
    ) async -> [OllamaChatMessage] {
        let gps = photoGPS(photo)

        // Only pre-search landmarks when the PHOTO has coordinates. Without a
        // region, MKLocalSearch centers on the *user's* current location — the
        // resulting POIs would be presented to the model as photo metadata and
        // localize a photo of Madrid to the user's home town.
        let initialNearby = gps != nil ? await mapkitSearch(query: "landmark", at: gps, radius: 800) : []
        let area = photo.areaText.isEmpty ? nil : photo.areaText

        // Where the USER is — context only, never treated as the photo's
        // location. Cheap read (no live GPS fix); rotation just refreshed it.
        let userRegion = LocationService.shared.cachedRegion?.displayName

        log.info("agent start: gps=\(gps == nil ? "no" : "yes", privacy: .public) area=\(area ?? "-", privacy: .public) initialNearby=\(initialNearby.count, privacy: .public) query=\(searchQuery ?? "-", privacy: .public) localBias=\(searchWasLocationBiased, privacy: .public) userRegion=\(userRegion ?? "-", privacy: .public) image=\(imageFileURL?.path ?? "-", privacy: .public)")

        let imageB64: String?
        if let imageFileURL {
            imageB64 = await OllamaService.imageBase64(from: imageFileURL, maxDimension: 768)
            if imageB64 == nil {
                log.error("agent: failed to load image from \(imageFileURL.path, privacy: .public)")
            }
        } else {
            imageB64 = nil
        }

        // Build the initial conversation.
        var messages: [OllamaChatMessage] = []
        messages.append(OllamaChatMessage(
            role: "system",
            content: systemPrompt(),
            images: nil,
            tool_calls: nil,
            tool_name: nil
        ))
        messages.append(OllamaChatMessage(
            role: "user",
            content: userPrompt(
                photo: photo,
                area: area,
                gps: gps,
                initialNearby: initialNearby,
                userRegion: userRegion,
                searchQuery: searchQuery,
                searchWasLocationBiased: searchWasLocationBiased
            ),
            images: imageB64.map { [$0] },
            tool_calls: nil,
            tool_name: nil
        ))
        return messages
    }

    // MARK: - Locality screening (shares one conversation with enrichment)

    /// The running conversation with the model. Handed from `screenLocality`
    /// to `confirm` so the enrichment continues the SAME exchange instead of
    /// starting a second one: the image and the metadata block are then a
    /// cached prefix on the provider's side rather than a second upload, and
    /// the model answers the caption question already knowing what it decided
    /// about the location.
    struct Session: Sendable {
        var messages: [OllamaChatMessage]
    }

    /// Outcome of the pre-apply locality question.
    enum Screening: Sendable {
        /// Nothing contradicts the region. Carries the conversation so far.
        case match(Session)
        /// The model found hard evidence the photo is somewhere else. The
        /// caller marks the photo rejected and picks another.
        case mismatch(reason: String, session: Session)
        /// No model, or an unparseable answer — treated as "no objection".
        case unavailable
    }

    /// Ask, as the FIRST turn of the enrichment conversation, whether the photo
    /// can be where we searched.
    ///
    /// Deliberately narrow. A vision model cannot tell Berkeley, California
    /// from Berkeley, Gloucestershire from pixels — that's what the metadata
    /// gate in `PlaceVerifier` is for. What a model CAN do is catch a gross
    /// contradiction: Cyrillic shop fronts for a Lisbon query, right-hand-drive
    /// traffic and British road signage for a US one. So we only ask for a
    /// veto, and only act on a confident "no" with a stated reason.
    static func screenLocality(
        for photo: Photo,
        imageFileURL: URL?,
        region: LocationService.Region,
        searchQuery: String? = nil,
        searchWasLocationBiased: Bool = false
    ) async -> Screening {
        var messages = await baseMessages(
            for: photo,
            imageFileURL: imageFileURL,
            searchQuery: searchQuery,
            searchWasLocationBiased: searchWasLocationBiased
        )
        let place = [region.cityName, region.regionName]
            .compactMap { $0 }
            .joined(separator: ", ")
        let target = place.isEmpty ? region.displayName : place

        messages.append(OllamaChatMessage(
            role: "user",
            content: localityStepPrompt(target: target),
            images: nil, tool_calls: nil, tool_name: nil
        ))

        guard let reply = try? await OllamaService.shared.chat(messages: messages, tools: [], temperature: 0) else {
            log.info("locality screen: model unreachable — no objection")
            return .unavailable
        }
        messages.append(reply)
        let session = Session(messages: messages)

        guard let range = reply.content.range(of: "\\{[\\s\\S]*\\}", options: .regularExpression),
              let obj = (try? JSONSerialization.jsonObject(with: Data(reply.content[range].utf8))) as? [String: Any]
        else {
            log.info("locality screen: unparseable answer — no objection")
            return .unavailable
        }

        let consistent: Bool?
        if let b = obj["consistent"] as? Bool { consistent = b }
        else if let str = obj["consistent"] as? String {
            consistent = ["true", "yes"].contains(str.lowercased())
        } else { consistent = nil }

        let reason = (obj["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        log.info("locality screen for \(target, privacy: .public): consistent=\(String(describing: consistent), privacy: .public) reason=\(reason, privacy: .public)")

        // Only a confident, explained "no" counts. A small local model that
        // shrugs, hedges or forgets the schema must not be able to veto every
        // photo — being wrong here costs the user a rotation.
        if consistent == false, !reason.isEmpty {
            return .mismatch(reason: reason, session: session)
        }
        return .match(session)
    }

    // MARK: - Prompts

    /// The locality question, asked as the first turn so the rest of the
    /// conversation (and its cached prefix) can be reused for the captions.
    private static func localityStepPrompt(target: String) -> String {
        """
        STEP 0 — PLACE CHECK. Do this before anything else, and do NOT identify
        the building yet.

        I am about to show this photo to someone in: \(target).
        Is the photo CONSISTENT with that place?

        Reply with ONLY this JSON object, no prose:
        {"consistent": true|false, "reason": "<8 words max>"}

        How to decide:
          • Default to true. You are looking for a CONTRADICTION, not proof.
          • Answer false ONLY for hard evidence it is somewhere else: signage in
            a language not used there, a named landmark you can read that is in
            another country, traffic driving on the other side of the road,
            vegetation or climate that cannot occur there.
          • Architectural style, building age, "it looks European", and a
            general resemblance to somewhere famous are NOT evidence. Many
            places look alike. If you are unsure at all, answer true.
          • If you answer false you MUST name the specific evidence in `reason`.
        """
    }

    /// Handoff from the place check into the caption work, in the same
    /// conversation. Everything above this point is a cache hit.
    private static func enrichmentHandoffPrompt() -> String {
        """
        The place check passed. Now carry out Steps 1–3 from my earlier message:
        read any visible text, look things up if you need to, and finish by
        calling `commit_enrichment` with location, blurb_short, blurb_medium and
        blurb_long (building_name only if you can actually name the subject).

        Anything you noticed during the place check — readable signs, language,
        setting — is evidence you have already gathered. Use it. Do not
        contradict the photo metadata.
        """
    }

    private static func systemPrompt() -> String {
        """
        You are an architecture and place-identification agent. The user gives you a photo
        plus metadata. You may call tools to gather more context, then you MUST finish by
        calling `commit_enrichment` with your conclusion.

        Tools:
          • mapkit_search(query, latitude?, longitude?, radius_meters?) — Apple Maps POI search.
          • web_search(query) — open-web search (use ONLY when present in the tools list).
          • commit_enrichment(...) — REQUIRED terminal call. Schema below.

        ============================================================
        HARD RULES — read carefully, violations make the output unusable.
        ============================================================

        0a) PHOTO METADATA IS AUTHORITATIVE.
           The user's prompt includes metadata fields: description, tags,
           location/area, EXIF GPS. THESE ARE GROUND TRUTH. The photographer
           was there; the photo is OF that place.
             • If metadata says the photo is in Spain, your `location` and
               `building_name` MUST be in Spain. You may NOT name a venue
               in another country no matter how visually similar it looks.
             • If metadata names a specific neighborhood/landmark, your
               answer must be consistent with it.
             • If metadata is silent, fall back to the image evidence.
           NEVER override metadata based on how the building "looks like" a
           famous place elsewhere. If the photo description mentions
           "Barcelona" and the building looks like an NYC bar you saw in
           training data, it's still Barcelona.

        0b) READ THE SIGNS IN THE IMAGE FIRST.
           Before anything else, scan the photo for visible text: marquees,
           banner ads, theatre signs, awnings, station boards, building
           inscriptions, neon letters, store fronts, bus destination boards,
           street-sign blades. These are the strongest possible identification
           anchors and most images that look "generic" actually contain a
           dozen of them.

           Examples of high-signal text:
             • Theatre marquees ("AMSTERDAM", "NEW VICTORY", "MADAME TUSSAUDS")
               → identify the block on 42nd Street, NYC.
             • Tube/metro station boards ("BAKER STREET", "Châtelet")
               → identify the city + neighborhood.
             • Bus destination boards ("MANHATTAN", "AÉROPORT CDG")
               → identify the city.
             • Inscribed building names on facades / cornerstones.

           When you see meaningful text:
             • Use it verbatim as your `mapkit_search` query first
               (`mapkit_search(query: "New Amsterdam Theatre")`), and/or
             • Use it as part of a `web_search` query
               (`web_search(query: "Madame Tussauds 42nd Street New York")`).
           Do NOT ignore signs and fall back to "generic city street" — that
           wastes the strongest signal in the photo.

        1) NO HALLUCINATION.
           If you don't *know* a fact, don't write it. Don't claim an architect
           or a year inside a blurb because the building looks "famous-ish."
           Drop the clause instead. A clear sign that names the venue
           ("MADAME TUSSAUDS") IS knowing the venue — that's not a guess.

        2) building_name VS location ARE DIFFERENT THINGS.
           • building_name = the SPECIFIC subject the viewer is looking at
             ("Brooklyn Bridge", "Sagrada Família", "Half Dome").
             null if no specific subject exists.
           • location = surrounding geographic context, "Anchor, City, Country"
             ("DUMBO, Brooklyn, NY, USA", "Eixample, Barcelona, Spain").
             They MUST be different strings. Never put a city in building_name.

        2a) STOREFRONTS / CHAIN BRANDS ARE NOT THE SUBJECT — UNLESS THE BUILDING IS.
           A "Chase" sign on a podium is just a tenant. "Apple Store" on a
           glass cube IS the subject. Decide by what dominates the frame:
             • If the photo is a STREET / BLOCK / SQUARE and a chain logo
               is just one of many storefronts → building_name = null,
               location = the street or district name (e.g. "Lexington Ave,
               Midtown Manhattan, NY, USA").
             • If the photo is a SINGLE BRANDED BUILDING that is itself
               iconic (e.g. the Apple Fifth Avenue cube, Chase Tower in
               Houston, the Coca-Cola HQ) → building_name = that named
               building. The brand IS the subject only when the building
               is custom-built around it or independently famous.
           When in doubt, prefer the street / district as location and
           leave building_name null. "Chase Bank" alone is almost always
           the wrong answer.

        3) location IS REQUIRED and must reach district granularity when possible.
           Use mapkit_search if the EXIF area is too vague (e.g. just "Spain").
           Last resort fallback: "City, Country". Never just a country alone.

        4) THREE BLURBS, EACH A DIFFERENT LENGTH. All three are required.
           • blurb_short  — exactly 1 sentence, ≤ 18 words. Single neutral
             description. Used in the smallest widget.
           • blurb_medium — 2 to 3 sentences, ≤ 55 words. Reads like a magazine
             caption. When known, weave architect / year / style into the
             prose ("Designed by X in YYYY, this Art Deco tower…"). If you
             don't know those, describe what's actually visible (materials,
             height, setting, time of day) — never invent.
           • blurb_long   — 3 to 5 sentences, ≤ 130 words. Mini-introduction:
             era + designer + style as natural prose, a defining feature,
             optionally one historical note, and current use. Omit clauses
             you don't know — DO NOT pad with invented facts.

        5) Tool use: at most 2 lookups before committing. Don't loop.
           Do NOT run a mapkit_search on a vague VISUAL description ("building
           with a large white dome", "tall glass tower") hoping it identifies a
           landmark — that returns coincidental matches you'll mistake for the
           real subject. Only search names or text you actually READ in the image
           or metadata.

        6) NO METADATA + NO READABLE SIGN = STAY GENERIC. NEVER GUESS A LANDMARK.
           If the photo has no location, no GPS, no description, no tags, AND you
           cannot read an unambiguous identifying sign in the image, you MUST:
             • set building_name = null,
             • describe the scene by what is visible (form, materials, light),
             • give location as a generic descriptor (or the broad region only
               when the search was location-biased) — NEVER a guessed city.
           A famous-looking silhouette is not identification. A white dome is not
           "the White House"; a glass pyramid is not "the Louvre". Guessing a
           named landmark from shape alone is the single worst failure here —
           being correctly generic always beats being confidently wrong. Also
           remember (rule 2): `location` is a GEOGRAPHIC place, never a building
           name — "White House" belongs in building_name (if confirmed), never
           in location.

        ============================================================
        OUTPUT SHAPE (commit_enrichment — exactly these 5 keys)
        ============================================================

        These templates show STRUCTURE only. Substitute the actual place
        from the photo's metadata + visible evidence — never copy specific
        names from these templates.

        Template — known, named subject (architect / year / style live in
        the blurb prose, never as separate fields):
        {
          "building_name": "<the specific subject visible in the photo>",
          "location": "<Anchor or district>, <City>, <Country>",
          "blurb_short": "<one neutral sentence, ≤ 18 words, names the place + its setting>",
          "blurb_medium": "<2–3 sentences. Weave in architect / year / style ONLY when you actually know them; otherwise describe what is visible.>",
          "blurb_long": "<3–5 sentences. Era + designer + style as natural prose, a defining feature, current use. Omit anything you don't know — never pad with invented facts.>"
        }

        Template — generic scene, no specific subject:
        {
          "building_name": null,
          "location": "<District or street>, <City>, <Country>",
          "blurb_short": "<one sentence describing the kind of place + city>",
          "blurb_medium": "<2–3 sentences describing the scene's character — materials, era, time of day — without naming a building.>",
          "blurb_long": "<3–5 sentences about the neighborhood / typology / setting — context only, no invented building name.>"
        }

        ============================================================
        Now produce a commit for the photo the user sent. The photo's
        metadata (below in the user message) is AUTHORITATIVE — your
        location and building_name MUST be consistent with it.
        """
    }

    private static func userPrompt(photo: Photo, area: String?, gps: (lat: Double, lon: Double)?, initialNearby: [NearbyPOI], userRegion: String?, searchQuery: String?, searchWasLocationBiased: Bool) -> String {
        // Lead with photo metadata as authoritative ground truth — the prior
        // structure (instructions on top, metadata at the tail) caused the
        // model to anchor on the few-shot examples instead of the photo's
        // actual location, producing things like "Landmark Tavern in
        // Manhattan" for a photo tagged Barcelona.
        var lines: [String] = ["=== PHOTO METADATA (AUTHORITATIVE — your answer must be consistent with these) ==="]
        if let desc = photo.photoDescription ?? photo.altDescription, !desc.isEmpty {
            lines.append("Description: \(desc)")
        } else {
            lines.append("Description: (none)")
        }
        if !photo.tags.isEmpty {
            lines.append("Tags: \(photo.tags.prefix(12).joined(separator: ", "))")
        }
        if let area {
            lines.append("Location string (Unsplash): \(area)")
        } else {
            lines.append("Location string: (unknown)")
        }
        if let gps {
            let source = (photo.exif?.latitude != nil) ? "EXIF" : "Unsplash"
            lines.append("Photo coordinates (\(source)): \(String(format: "%.4f, %.4f", gps.lat, gps.lon))")
        } else {
            lines.append("Photo coordinates: (none)")
        }
        if let takenAt = photo.exif?.takenAt {
            // Capture time anchors the photo's time of day — lets the blurbs
            // say "at dusk" / "in morning light" from data instead of guessing
            // from exposure. Local-time EXIF, so present it without a zone.
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            lines.append("Captured (EXIF, camera local time): \(fmt.string(from: takenAt))")
        }
        if !initialNearby.isEmpty {
            lines.append("Nearby landmarks (Apple Maps, ~800m radius around the photo's coordinates):")
            for poi in initialNearby.prefix(8) {
                let dist = poi.distanceMeters.map { String(format: "%.0fm", $0) } ?? "?"
                let cat = poi.category ?? "poi"
                lines.append("  - \(poi.name) [\(cat)] \(dist)")
            }
        }
        // Search provenance + user location. This is CONTEXT, never ground
        // truth about the photo. Its main job: tell the model when a photo is a
        // worldwide fallback (→ don't localize it to anywhere specific) vs a
        // location-biased result (→ the user's area is a plausible-but-unconfirmed
        // hint). Without this the model fills the vacuum by guessing a landmark.
        lines.append("")
        lines.append("=== SEARCH PROVENANCE (context only — NOT proof of the photo's location) ===")
        if let searchQuery, !searchQuery.isEmpty {
            lines.append("Unsplash query that surfaced this photo: \"\(searchQuery)\"")
            if searchWasLocationBiased {
                lines.append("This query was biased toward the user's area, so the photo MIGHT be near them — but only believe that if the image or the metadata above actually agree. Unsplash keyword search is loose; a keyword match is not a confirmed location.")
            } else {
                lines.append("This was a WORLDWIDE topic search (no place name in the query). The photo could be from anywhere on Earth and is almost certainly NOT near the user — do NOT place it in the user's city/region.")
            }
        } else {
            lines.append("Search query: (unknown)")
        }
        if let userRegion, !userRegion.isEmpty {
            lines.append("The user is viewing from: \(userRegion). This is where the PERSON is, NOT where the photo was taken. Never localize the photo to this place unless the image/metadata independently support it.")
        }

        // Did we hand the model ANY anchor (coords, area string, description,
        // tags)? If not, it must stay generic instead of guessing a landmark.
        let hasAnchor = gps != nil
            || (area?.isEmpty == false)
            || ((photo.photoDescription ?? photo.altDescription)?.isEmpty == false)
            || !photo.tags.isEmpty

        lines.append("")
        lines.append("=== TASK ===")
        if hasAnchor {
            lines.append("Identify the place in the attached photo. Your `location` and `building_name` MUST be consistent with the metadata above — if the metadata says one country/city, your answer must be in that country/city. Do not propose a venue from a different country no matter how visually familiar the building seems.")
        } else {
            // The "White House at Catalina" failure mode: zero metadata + a
            // worldwide photo → the model guessed a famous landmark from a dome.
            lines.append("⚠️ This photo has NO location, NO GPS, NO description, and NO tags. You are working from the pixels alone. UNLESS you can read an unambiguous identifying SIGN in the image, you MUST stay generic: set `building_name` to null, describe the scene by what is visible (materials, form, light), and give `location` as a generic scene descriptor — do NOT name a famous building or city from shape alone. A white dome is NOT automatically the White House or a Capitol. Being correctly generic beats being confidently wrong.")
        }
        lines.append("")
        lines.append("Step 1 — scan the image for visible text (marquees, inscriptions, station boards, shopfronts, awnings). List the 1–3 most distinctive strings.")
        lines.append("Step 2 — use those strings as `mapkit_search` / `web_search` queries IF you need to nail down the specific subject. Constrain searches to the metadata's city/country whenever possible (e.g. `mapkit_search(query: \"Casa Batlló Barcelona\")`).")
        lines.append("Step 3 — call `commit_enrichment` with what you've confirmed. If you cannot identify a specific building but the metadata gives a city, return `building_name: null` and put the city in `location`. That's a valid, useful answer.")
        return lines.joined(separator: "\n")
    }

    // MARK: - Tool definitions

    private static func activeTools() -> [OllamaToolSpec] {
        var tools: [OllamaToolSpec] = []

        tools.append(OllamaToolSpec.function(
            name: "mapkit_search",
            description: "Search Apple Maps for landmarks/POIs. Use to look up specific buildings or to search around different coordinates than the EXIF GPS.",
            parametersSchema: [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Free-text search query, e.g. \"Sagrada Família\" or \"museum\""],
                    "latitude": ["type": "number", "description": "Optional. Defaults to EXIF GPS latitude."],
                    "longitude": ["type": "number", "description": "Optional. Defaults to EXIF GPS longitude."],
                    "radius_meters": ["type": "number", "description": "Optional. Search radius in meters. Default 800."]
                ],
                "required": ["query"]
            ]
        ))

        // Expose web_search whenever an Ollama API key is present. Ollama's
        // hosted web search (ollama.com account) is what backs this tool —
        // there's no local-only fallback, so the API key gate is sufficient
        // and the user shouldn't need a separate toggle.
        if let apiKey = KeychainService.shared.get(.ollamaAuthHeader), !apiKey.isEmpty {
            tools.append(OllamaToolSpec.function(
                name: "web_search",
                description: "Search the open web via Ollama's hosted search. Use to confirm a candidate building name and gather facts to weave into the blurbs.",
                parametersSchema: [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "Search query string."]
                    ],
                    "required": ["query"]
                ]
            ))
        }

        tools.append(OllamaToolSpec.function(
            name: "commit_enrichment",
            description: "REQUIRED terminal tool. Commit your final enrichment for the photo with EXACTLY these 5 keys. Architect / year / style are NOT separate fields — weave them into blurb_medium and blurb_long when known.",
            parametersSchema: [
                "type": "object",
                "properties": [
                    "building_name": ["type": ["string", "null"], "description": "The SPECIFIC named subject of the photo: a building, bridge, monument, park, plaza, or natural landmark. NOT a city or neighborhood — those go in `location`. Null if no specific subject can be confidently named."],
                    "location": ["type": "string", "description": "REQUIRED. \"Anchor, City, Country\" at neighborhood/district granularity. Different string from building_name. Never just a country."],
                    "blurb_short": ["type": "string", "description": "REQUIRED. Exactly 1 sentence, ≤ 18 words. Single neutral description."],
                    "blurb_medium": ["type": "string", "description": "REQUIRED. 2–3 sentences, ≤ 55 words. Weave architect/year/style into prose when known; describe what's visible when not. Never invent."],
                    "blurb_long": ["type": "string", "description": "REQUIRED. 3–5 sentences, ≤ 130 words. Era + designer + style as prose, defining feature, optionally one historical note, current use. Omit unknowns."]
                ],
                "required": ["location", "blurb_short", "blurb_medium", "blurb_long"]
            ]
        ))

        return tools
    }

    // MARK: - Tool execution

    private static func runMapKitSearch(_ args: AnyJSON?, defaultGPS: (lat: Double, lon: Double)?) async -> String {
        // Some models (notably qwen3-vl) return numeric tool args as JSON
        // strings ("800.0" instead of 800.0). Parse leniently.
        struct Args {
            var query: String
            var latitude: Double?
            var longitude: Double?
            var radius_meters: Double?
        }
        guard let raw = args?.raw,
              let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
            return "{\"error\":\"could not parse mapkit_search args\"}"
        }
        func num(_ key: String) -> Double? {
            if let n = obj[key] as? Double { return n }
            if let n = obj[key] as? Int { return Double(n) }
            if let s = obj[key] as? String { return Double(s) }
            return nil
        }
        guard let q = obj["query"] as? String, !q.isEmpty else {
            return "{\"error\":\"could not parse mapkit_search args\"}"
        }
        let parsed = Args(
            query: q,
            latitude: num("latitude"),
            longitude: num("longitude"),
            radius_meters: num("radius_meters")
        )
        let lat = parsed.latitude ?? defaultGPS?.lat
        let lon = parsed.longitude ?? defaultGPS?.lon
        let radius = parsed.radius_meters ?? 800

        let pois = await mapkitSearch(query: parsed.query,
                                       at: lat.flatMap { la in lon.map { lo in (la, lo) } },
                                       radius: radius)

        // Encode result as JSON the model can parse.
        let payload: [String: Any] = [
            "query": parsed.query,
            "results": pois.prefix(8).map { poi -> [String: Any] in
                var dict: [String: Any] = ["name": poi.name]
                if let cat = poi.category { dict["category"] = cat }
                if let dist = poi.distanceMeters { dict["distance_meters"] = Int(dist) }
                if let addr = poi.address { dict["address"] = addr }
                return dict
            }
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        let json = String(data: data, encoding: .utf8) ?? "{}"
        log.info("agent tool mapkit_search query=\(parsed.query, privacy: .public) results=\(pois.count, privacy: .public)")
        return json
    }

    private static func runWebSearch(_ args: AnyJSON?) async -> String {
        struct Args: Decodable { var query: String }
        guard let parsed = args?.decode(Args.self) else {
            return "{\"error\":\"could not parse web_search args\"}"
        }
        // Ollama's hosted web-search REST API (ollama.com account key). The
        // previous implementation POSTed /api/generate with a `tools` field —
        // which that endpoint silently ignores, so the "search result" was the
        // model answering from its own weights: hallucinations dressed up as
        // search output. This is a real search.
        guard let key = KeychainService.shared.get(.ollamaAuthHeader), !key.isEmpty else {
            return "{\"error\":\"web_search unavailable (no API key)\"}"
        }
        do {
            let url = URL(string: "https://ollama.com/api/web_search")!
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "query": parsed.query,
                "max_results": 4,
            ])
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let auth = key.lowercased().hasPrefix("bearer ") ? key : "Bearer \(key)"
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            let (data, response) = try await URLSession(configuration: cfg).data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                log.error("agent tool web_search HTTP \(status, privacy: .public)")
                return "{\"error\":\"web_search returned HTTP \(status)\"}"
            }
            struct SearchResponse: Decodable {
                struct Result: Decodable { let title: String?; let url: String?; let content: String? }
                let results: [Result]
            }
            let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
            // Trim each result so a long article doesn't blow up the context.
            let payload: [String: Any] = [
                "query": parsed.query,
                "results": decoded.results.prefix(4).map { r -> [String: Any] in
                    var d: [String: Any] = [:]
                    if let t = r.title { d["title"] = t }
                    if let u = r.url { d["url"] = u }
                    if let c = r.content { d["content"] = String(c.prefix(700)) }
                    return d
                },
            ]
            let json = String(data: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data(), encoding: .utf8) ?? "{}"
            log.info("agent tool web_search query=\(parsed.query, privacy: .public) results=\(decoded.results.count, privacy: .public)")
            return json
        } catch {
            log.error("agent tool web_search failed: \(error.localizedDescription, privacy: .public)")
            return "{\"error\":\"web_search failed: \(error.localizedDescription)\"}"
        }
    }

    private static func toolResultMessage(name: String, json: String) -> OllamaChatMessage {
        OllamaChatMessage(role: "tool", content: json, images: nil, tool_calls: nil, tool_name: name)
    }

    // MARK: - Commit decoding

    private struct CommitArgs {
        var building_name: String?
        var location: String?
        var blurb_short: String?
        var blurb_medium: String?
        var blurb_long: String?
        /// Legacy alias — older prompts asked for `one_sentence`. Treat as a
        /// fallback for blurb_short if the new fields are missing.
        var one_sentence: String?
    }

    /// Lenient parse of a `commit_enrichment` arg dict. Small models routinely
    /// stringify numbers ("2013.0" instead of 2013), wrap nullable fields in
    /// arrays / NSNull, and (the qwen3-vl 2B model especially) invent their
    /// own field names: building_address, building_description,
    /// short_description, etc. We walk by hand and coerce per field, with
    /// alias fall-throughs so a "wrong shape but right info" commit still
    /// lands instead of flat-failing.
    private static func parseCommitArgs(_ obj: [String: Any]) -> CommitArgs {
        func str(_ keys: String...) -> String? {
            for key in keys {
                if let s = obj[key] as? String { return s }
                if let n = obj[key] as? NSNumber { return n.stringValue }
            }
            return nil
        }

        // "Unknown" / "null" / "n/a" are the model saying "I don't know" but
        // disobeying our null contract. Treat them as null so they don't get
        // surfaced verbatim in the widget.
        func clean(_ s: String?) -> String? {
            guard let s else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = t.lowercased()
            if t.isEmpty { return nil }
            if ["unknown", "n/a", "null", "none", "not applicable", "tbd"].contains(low) { return nil }
            return t
        }

        // blurb_* fall-throughs accept the most common alias names we've
        // observed the model invent (building_description, description,
        // short_description, etc).
        let descAlias = str("building_description", "description", "summary")
        let shortAlias = str("blurb_short", "short_description", "one_sentence")
            ?? descAlias.flatMap(firstSentence(of:))
        let mediumAlias = str("blurb_medium", "medium_description", "caption") ?? descAlias
        let longAlias = str("blurb_long", "long_description", "long") ?? descAlias

        // location fall-through accepts building_address as a last resort —
        // it's wrong granularity but better than nothing for "agent loop ended
        // without commit" cases.
        let location = str("location") ?? str("area") ?? str("building_address", "address")

        return CommitArgs(
            building_name: clean(str("building_name", "building")),
            location: location,
            blurb_short: shortAlias,
            blurb_medium: mediumAlias,
            blurb_long: longAlias,
            one_sentence: shortAlias
        )
    }

    /// Best-effort first-sentence extractor for synthesizing a blurb_short
    /// from a longer description.
    private static func firstSentence(of text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let end = trimmed.firstIndex(where: { ".!?".contains($0) }) {
            return String(trimmed[..<trimmed.index(after: end)])
        }
        return trimmed
    }

    private static func decodeCommit(_ args: AnyJSON?) -> Confirmed? {
        guard let raw = args?.raw,
              let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
            return nil
        }
        return makeConfirmed(parseCommitArgs(obj))
    }

    /// Fallback: small models sometimes ignore tools and emit JSON in the
    /// `content` field. Try to find a JSON object and decode commit args.
    private static func decodeCommitFromText(_ text: String) -> Confirmed? {
        guard let jsonRange = text.range(of: "\\{[\\s\\S]*\\}", options: .regularExpression) else {
            return nil
        }
        let jsonString = String(text[jsonRange])
        guard let data = jsonString.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return makeConfirmed(parseCommitArgs(obj))
    }

    private static func makeConfirmed(_ args: CommitArgs) -> Confirmed? {
        let trimmed: (String?) -> String? = { s in
            let t = s?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (t?.isEmpty ?? true) ? nil : t
        }
        // blurb_short is the new "one sentence" — fall back to the legacy
        // one_sentence field if a model still emits it.
        let blurbShort = trimmed(args.blurb_short) ?? trimmed(args.one_sentence)
        let blurbMedium = trimmed(args.blurb_medium)
        let blurbLong = trimmed(args.blurb_long)
        let oneSentence = blurbShort
        var bldg = trimmed(args.building_name)
        var location = trimmed(args.location)
        // Defensive: even with the schema saying "building_name and location
        // must differ," small models often stuff the same building name into
        // both. Two cases:
        //   (a) Identical strings → drop bldg (no real subject claim).
        //   (b) location starts with "<bldg>, City, Country" → strip the
        //       leading bldg from location so we keep the building AND a
        //       clean geographic anchor. Without this, the over-eager prefix
        //       match was throwing away valid building names like "One World
        //       Trade Center" because the model echoed it into location.
        if let b = bldg, let l = location {
            let bLow = b.lowercased()
            let lLow = l.lowercased()
            if bLow == lLow {
                log.info("agent: dropping building_name=\(b, privacy: .public) (identical to location)")
                bldg = nil
            } else if lLow.hasPrefix(bLow + ",") || lLow.hasPrefix(bLow + " ,") {
                let remainder = String(l.dropFirst(b.count))
                let cleaned = remainder
                    .drop(while: { $0 == "," || $0 == " " })
                let trimmedRemainder = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedRemainder.isEmpty {
                    location = trimmedRemainder
                    log.info("agent: stripped building prefix from location → \(trimmedRemainder, privacy: .public)")
                }
            }
        }
        // With a name → full enrichment. Without → use the placeholder; the
        // applier's hasName check downstream will treat that as "scene only".
        if let name = bldg {
            return Confirmed(
                name: name,
                oneSentence: oneSentence,
                blurbMedium: blurbMedium,
                blurbLong: blurbLong,
                location: location
            )
        }
        if let oneSentence {
            return Confirmed(
                name: "—",
                oneSentence: oneSentence,
                blurbMedium: blurbMedium,
                blurbLong: blurbLong,
                location: location
            )
        }
        return nil
    }

    // MARK: - MapKit

    private static func mapkitSearch(query: String, at gps: (lat: Double, lon: Double)?, radius: Double) async -> [NearbyPOI] {
        #if canImport(MapKit) && os(macOS)
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let gps {
            let center = CLLocationCoordinate2D(latitude: gps.lat, longitude: gps.lon)
            request.region = MKCoordinateRegion(center: center, latitudinalMeters: radius, longitudinalMeters: radius)
            request.resultTypes = .pointOfInterest
        }
        do {
            let response = try await MKLocalSearch(request: request).start()
            let here: CLLocation? = gps.map { CLLocation(latitude: $0.lat, longitude: $0.lon) }
            return response.mapItems.prefix(10).compactMap { item -> NearbyPOI? in
                guard let name = item.name else { return nil }
                let dist = here?.distance(from: item.location)
                let address = item.address?.shortAddress ?? item.address?.fullAddress
                return NearbyPOI(name: name,
                                 category: item.pointOfInterestCategory?.rawValue,
                                 distanceMeters: dist,
                                 address: address)
            }
        } catch {
            return []
        }
        #else
        return []
        #endif
    }
}

