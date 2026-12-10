---
permalink: /privacy/
title: paperpaper — Privacy Policy
---

# paperpaper — Privacy Policy

_Last updated: 2026-12-09_

paperpaper is a macOS application that rotates wallpapers on your desktop and displays optional captions about the place in each photo. We have designed paperpaper to keep as much as possible on your own Mac.

## TL;DR

- paperpaper does not collect, store, or transmit any personal information.
- paperpaper has no analytics, advertising, or crash-reporting SDKs.
- By default, the only outbound network calls are to **Unsplash** (to download wallpapers and report attribution) and, optionally, to a **locally-installed Ollama** instance on your own machine.
- Two features send data further, and both are off until you turn them on: choosing a **cloud AI provider** in Connections, and setting an **Ollama API key** (which enables the agent's web-search lookups via ollama.com).
- Configuration may be synced between your own Macs via **Apple iCloud Key-Value Storage** if you are signed in to iCloud. Photos themselves are not synced.

## Data we collect

None. paperpaper does not have a user account, does not require a login, and does not transmit identifiers, usage telemetry, or device information to us or to any third party.

## Network calls paperpaper makes

### 1. Unsplash (api.unsplash.com)

paperpaper fetches photographs from Unsplash via the public Unsplash REST API. Specifically:

- Photo metadata and image URLs (anonymous GET requests).
- A `download_location` ping per photo, as required by the Unsplash API guidelines, when a photo is applied as a wallpaper.

These calls do not contain any account, device or tracking identifiers. When "nearby" photos are turned on (Settings → Schedule), the search text sent to Unsplash includes the name of your city and its state or country — for example "architecture Berkeley CA" — so that results come from near you. Your coordinates are never sent; they are only used on your Mac to check how far away each photo was taken. Choose "Anywhere in the world" to stop sending any location name. These calls are governed by [Unsplash's Privacy Policy](https://unsplash.com/privacy).

### 2. Ollama (optional, runs locally)

If you have [Ollama](https://ollama.com) installed and running on your own Mac, paperpaper sends the wallpaper image and a short prompt to Ollama on `127.0.0.1:11434` so a local model can identify the place and write a caption. **Nothing in this flow leaves your machine.** If Ollama is not installed, paperpaper simply skips the captioning step.

### 3. Cloud AI provider (optional, off by default)

paperpaper's captions run on a local Ollama model unless you change the provider in Settings → Connections. If you select a cloud API there (DeepSeek, OpenAI, OpenRouter, Groq, or any other OpenAI-compatible endpoint) and supply an API key, then for each wallpaper paperpaper sends **the photo itself and its metadata** (Unsplash description, tags, location string, EXIF including any GPS coordinates) to the endpoint you configured, and — when your rotation is location-aware — the name of your city or region so the model can check the photo is consistent with it. That data is then governed by that provider's privacy policy, not this one. paperpaper does not choose a provider for you and never sends anything to one you have not configured.

### 4. Ollama web search (optional, off by default)

If you enter an Ollama API key, the caption agent may call `ollama.com/api/web_search` to confirm a building name. Only the search query — typically a place or building name read from the photo — is sent. Leaving the API key blank disables this entirely.

### 5. iCloud (optional, Apple-managed)

If you are signed in to iCloud, paperpaper writes a small piece of configuration (rotation rule, current photo identifier, "primary device" marker) to iCloud Key-Value Storage so a second Mac signed in to the same iCloud account can mirror the rotation. Photos and AI captions are **not** synced via iCloud — only configuration. This data is stored by Apple and never reaches paperpaper's developer.

## Data stored locally on your Mac

- A SwiftData database of photos you have seen, the EXIF data extracted from them, and the captions Ollama produced.
- A bounded image cache (you control the size limit) of the photos themselves.
- Your Unsplash, Ollama and (if configured) cloud-provider API keys, stored in the macOS Keychain.

You can delete all local data by removing the app and its sandbox container at `~/Library/Containers/<bundle id>/`.

## Children's privacy

paperpaper is rated 4+ and does not collect personal data from anyone, including children.

## Changes to this policy

If we ever add functionality that changes the answers above, we will update this document and bump the "Last updated" date.

## Contact

For privacy questions, email pyy122759996@gmail.com.
