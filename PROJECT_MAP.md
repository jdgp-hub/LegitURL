# Project Map

This document maps the current LegitURL codebase for future refactors. It is intentionally explicit and critical: the system is useful and coherent, but a lot of behavior is currently expressed through global mutable state, inline penalties, and analyzer-specific warning construction.

## High-Level Architecture

LegitURL is an iOS Swift app that analyzes a user-submitted URL in two phases:

1. Offline URL decomposition and heuristic analysis.
2. Online response capture and response-layer analysis.

The central runtime state is `URLQueue.shared` in `Sources/Models/URLModels/Core/URLQueue.swift`. It owns:

- `offlineQueue`: `URLInfo` values created from URL parsing and redirect/meta-refresh discoveries.
- `onlineQueue`: `OnlineURLInfo` values populated by the HTTP GET layer.
- `legitScore`: mutable score/completion model.
- `groupedWarnings`, `summary`, generated HTML, generated LLM JSON, internal errors, cookie redirect memory, and combined bit flags.

The core orchestration is:

- `Sources/AnalysisEngine.swift`: queue lifecycle and pipeline coordination.
- `Sources/Finalyzer.swift`: summary inference, final score, grouped warning output, HTML report generation, LLM JSON generation.
- `Sources/Models/WarningsAndPenalty/*`: shared warning shape, bit flags, score penalties, and combo-summary inference.

The app UI reads the singleton state through view models, especially `Sources/Views/Screens/URLAnalysis/URLAnalysisViewModel.swift`.

## Module Responsibilities

### App And Views

- `Sources/LegitURLApp.swift`: app entry point.
- `Sources/Views/Screens/URLInput/*`: URL input, paste, QR entry, and basic input validation.
- `Sources/Views/Screens/URLAnalysis/*`: starts `AnalysisEngine.analyze(urlString:)`, observes `URLQueue.shared`, and presents score/report navigation.
- `Sources/Views/Components/*`: score summary, destination summary, warning details, redirect chain, script/CSP/cookie/certificate views.
- `LegitURLShare/*`: share extension entry point.

### Core Runtime Models

- `URLInfo` (`Sources/Models/URLModels/Core/URLInfo.swift`): parsed URL plus per-URL warnings and processing flags.
- `URLComponentsInfo` (`Sources/Models/URLModels/Components/URLComponentsInfo.swift`): decomposed URL fields, domain/TLD extraction, raw query/fragment, Lamai decode trees.
- `OnlineURLInfo` (`Sources/Models/URLModels/Components/URLOnlineInfo.swift`): response code, headers, body, parsed TLS certificate, redirect target, cookies, CSP, script previews.
- `SecurityWarning` (`Sources/Models/WarningsAndPenalty/SecurityWarnings.swift`): normalized finding object used by UI, scoring, summary, reports, and LLM export.
- `PenaltySystem` (`Sources/Models/WarningsAndPenalty/PenaltySystem.swift`): central constants and some derived scoring functions.
- `WarningFlags` and `ComboAlert`: bit flags and cross-signal summary inference.

### Extraction Layer

- `URLComponentExtractor`: validates/splits the input URL, handles punycode/IDNA, derives domain/TLD through PSL, rejects non-HTTPS.
- `DomainAndTLDExtractor` and `PSLDataBase`: public suffix lookup.
- `KeyValuePairExtractor`: query/fragment key-value extraction.
- `HTTPResponseExtractor`: performs the clean GET, disables redirects, captures headers/body/cookies/TLS data.
- `TLSExtractor`: accepts the server trust challenge to retrieve and parse certificate data.
- `ScriptAndMetaExtractor`, `CommentsExtractor`, `ScriptHelperFunctions`: fast byte-oriented HTML script/meta extraction.
- `CSPExtractor`, `CSPMetaExtractor`, `RedirectMetaExtractor`: header/meta parsing for CSP and meta refresh.

### Analysis Layer

- URL component analysis:
  - `HostAnalyser`, `DomainAnalyzer`, `SubdomainAnalyzer`, `TLDAnalyzer`
  - `PathAnalyzer`, `CheckSuspiciousEndpoints`
  - `PQFAnalyzer`, `QueryAnalyzer`, `FragmentAnalyzer`, `KeyValuePairAnalyzer`
  - `Lamai/*`: recursive decoding and decoded-node analysis.

- HTTP response analysis:
  - `HTTPRespAnalyzer`: online analyzer coordinator for status, redirects, HTML, scripts, TLS, cookies, CSP, headers, body preview, CSP recommendation.
  - `HandleHTTPResponse`: response-code warning rules.
  - `RedirectAnalyzer`: compares original vs target domain/TLD/host.
  - `HTMLAnalyzerFast`: response body shape and script/meta handoff.
  - `ScriptSecurityAnalyzer`, `ScriptInlineAnalyzer`: script-origin, density, inline JS, risky APIs/accessors.
  - `TLSCertificateAnalyzer`, `TLSHeuristics`: SAN coverage, freshness, EV/OV/DV, key strength, SAN flood/reuse.
  - `CookiesAnalyzer`, `CookieAnalyzer`: cookie metadata, severity flags, redirect reuse, penalty mapping.
  - `CSPAnalyzer`, `ScriptAndDefaultDirective`, `AllConfigFlags`, `ExternalAndNonceCheck`: CSP presence, parsing, directive flags, nonce/source correlation.
  - `HeadersAnalyzer`, `HeadersUtils`: HSTS, content-type options, referrer policy, server leaks.

### Generation Layer

- `GenerateHTMLReport.swift`: human-readable HTML report.
- `GeneratePDFReport.swift`: WKWebView PDF export from generated HTML.
- `GenerateJSONReport.swift`: active LLM-oriented JSON export.
- `Models/LLMPriming/LLMPriming.swift`: prompt/context blocks embedded in generated JSON.
- `Generator/Report/JSON/*`: newer triage/building helpers. `GenerateJSONReport2.swift` appears to be an abandoned/commented replacement.

## Request / Analysis Flow

### 1. URL Input

`URLInputViewModel.analyzeURL()` calls `CommonTools.sanitizeInputURL(urlInput)`. If valid, UI can start analysis.

`URLAnalysisViewModel` calls:

```swift
await AnalysisEngine.analyze(urlString: urlInput)
```

### 2. State Reset And User Heuristics

`AnalysisEngine.analyze`:

- resets global queues via `AnalysisStateReset.reset()`;
- loads user presets with `UserHeuristicsCache.load()`;
- extracts URL components with `URLComponentExtractor.extract(url:)`;
- appends the result to `URLQueue.shared.offlineQueue`;
- immediately finalizes if the extraction produced a critical warning.

### 3. Offline Queue Processing

`AnalysisEngine.processQueue()` picks the first `URLInfo` where `processed == false`.

`processOfflineURL(at:)` runs:

1. `HostAnalyser.analyze`
2. `PQFAnalyzer.analyze`
3. marks the item processed unless critical/fetch warnings short-circuit.

Offline work can create warnings from host/domain/TLD/subdomain/path/query/fragment/Lamai decoding. The return value from `PQFAnalyzer` is currently ignored in `AnalysisEngine`, so decoded URL requeueing from query/fragment is not active there.

### 4. Online Queue Processing

When every offline item is processed, `processOnlineQueue()` picks the first item where `processedOnline == false && processingNow == false`.

It creates/updates a matching `OnlineURLInfo`, then calls:

```swift
let onlineInfo = try await HTTPGetCoordinator.extractAsync(urlInfo: currentURLInfo)
```

`HTTPGetCoordinator` wraps `HTTPResponseExtractor.extract` in async/await.

`HTTPResponseExtractor` constructs a request from:

```swift
"\(scheme.lowercased())://\(host.lowercased())\(path)"
```

That means query and fragment are intentionally not sent. Host and path are lowercased. Redirects are disabled by returning `nil` from `willPerformHTTPRedirection`, so 3xx responses are captured rather than followed automatically.

### 5. Online Response Analysis

`HTTPRespAnalyzer.analyze(urlInfo:)` retrieves the matching `OnlineURLInfo` from `URLQueue.shared.onlineQueue`, then coordinates:

1. redirect/header location checks;
2. response-code warnings through `HandleHTTPResponse.cases`;
3. HTML body analysis through `HTMLAnalyzerFast`;
4. script extraction and script security analysis;
5. TLS certificate analysis;
6. cookie analysis;
7. CSP analysis;
8. general header analysis;
9. CSP recommendation generation;
10. header rebuild for UI;
11. silent redirect warning;
12. synchronization of mutated `onlineInfo` back into `URLQueue.shared.onlineQueue`.

If a meta refresh URL or final redirect URL is found, `AnalysisEngine.handleFinalRedirect` sanitizes it, extracts a new `URLInfo`, appends it to the offline queue, and re-enters `processQueue()`. Redirect traversal is capped by `MAX_HOP = 7`.

### 6. Finalization

When no more online items remain, `Finalyzer.finalizeAnalysis()` runs:

1. If any critical/fetch warning exists, use the first one as `URLQueue.shared.summary`.
2. Otherwise, combine warning bit flags through `ComboAlert.computeBitFlagAndInfer`.
3. Compute final score by adding all warning penalties to current score and clamping 0...100.
4. Group warnings by domain/source for the UI.
5. Generate and store HTML.
6. Generate and store brief and full LLM JSON.
7. Set `analysisCompleted = true`.

## Where Heuristics Are Computed

Heuristics are distributed across analyzers rather than centralized.

URL heuristics:

- `URLComponentExtractor`: parse validity, delimiter sanity, host syntax, PSL extraction, HTTPS-only requirement.
- `DomainAnalyzer`: IDNA mismatch, Unicode script mismatch, brand exact/contains/similar, scam/phishing words, entropy, trusted-domain short-circuit.
- `SubdomainAnalyzer`: brand/scam checks, underscore normalization, real-word check, entropy.
- `TLDAnalyzer`: static suspicious TLD table.
- `PathAnalyzer`: endpoint-like paths, malformed path regex, double slash, non-alphanumeric segments, long segments, Lamai decoding.
- `QueryAnalyzer`, `FragmentAnalyzer`, `KeyValuePairAnalyzer`, `NodeWalker`: malformed key-value pairs, forbidden chars, decoded URLs, UUIDs, scam/phishing terms, entropy, IP/email/JSON/brand matches.

Response heuristics:

- `HandleHTTPResponse`: status-code severity.
- `RedirectAnalyzer` and redirect logic in `HTTPRespAnalyzer`: domain/TLD/subdomain transitions, relative redirects, query-only/silent redirects.
- `HTMLAnalyzerFast` and `ScriptAndMetaExtractor`: malformed HTML, missing tags, script tag pairing, meta refresh, meta CSP.
- `ScriptSecurityAnalyzer`: script-to-HTML ratio, script density, script origins, data URI/protocol-relative/http external scripts.
- `ScriptInlineAnalyzer`: risky inline JS calls/accessors, large inline blocks, cookie read/write, `document.write`, `atob`/`JSON.parse`, auto-submit hints.
- `TLSCertificateAnalyzer`: SAN coverage, self-signed/expired/fresh/short-lifespan certs, key strength, EKU, EV/OV/DV, SAN flood/reuse.
- `CookiesAnalyzer` and `CookieAnalyzer`: cookie size, entropy, SameSite/Secure/HttpOnly, lifespan, broad domain/path, non-200 setting, redirect reuse.
- `CSPAnalyzer` and CSP directive modules: missing/report-only/meta CSP, malformed directives, unsafe inline/eval, wildcard, nonce/external source matching.
- `HeadersAnalyzer` and `HeadersUtils`: HSTS, content-type options, content length, referrer policy, server leaks.

Scoring heuristics:

- Static point values live in `PenaltySystem.Penalty`.
- Cookie compound scoring lives in `PenaltySystem.penaltyForCookieBitFlags`.
- JS API severity/penalty mapping lives in `PenaltySystem.getPenaltyAndSeverity`.
- Some positive scoring exists as positive penalties, for example EV/OV certificate and all scripts nonced.

## Where Evidence Becomes Findings

The primary finding type is `SecurityWarning`.

Most analyzers append warnings directly, for example:

```swift
urlInfo.warnings.append(SecurityWarning(...))
```

or mutate a local `warnings` array returned to the coordinator. This means evidence collection, classification, user-facing text, machine text, bit flags, and scoring are often coupled in the same branch.

Important transformation points:

- Lamai decoded evidence becomes warnings in `NodeWalker.analyze`.
- Script scan targets become UI script previews via `ScriptToPreview.prepareScriptPreviews`.
- Per-script `findings4UI` are populated inside script analyzers, then transformed to `ScriptPreview`.
- Cookie metadata becomes `CookieAnalysisResult`, then warnings and UI cookie rows.
- CSP bytes become `ClassifiedCSPResult`, directive flags, warnings, and rebuilt UI headers.
- `SecurityWarningTriage` filters warnings into LLM JSON findings, dropping `.info`.
- `Finalyzer.groupWarningsByDomainAndSource` transforms warnings into UI grouping.

Critical note: there is no separate `Evidence -> Finding -> ScoreImpact` pipeline. The same `SecurityWarning` object does all three jobs.

## Where Scoring Happens

Scoring has three layers:

1. Rule-local penalty selection: most analyzers choose `penalty` when constructing `SecurityWarning`.
2. Specialized compound penalty functions:
   - `PenaltySystem.penaltyForCookieBitFlags`
   - `PenaltySystem.getPenaltyAndSeverity`
3. Final aggregation:
   - `Finalyzer.computeFinalScore(for:)` sums all warning penalties, adds them to the current `URLQueue.shared.legitScore.score`, and clamps between 0 and 100.

There is no deduplication before final scoring. If two rules emit overlapping warnings for the same underlying behavior, both penalties count. This is a major false-positive and score-volatility risk.

## Where Explanation Generation Happens

There are three explanation surfaces:

- In-app summary:
  - `Finalyzer.finalizeAnalysis` selects the first critical/fetch warning, or uses `ComboAlert.inferMessage`.
  - `DestinationInfoComponentModel` provides fallback summary wording when summary is empty.

- HTML/PDF report:
  - `generateHTML(from:)` renders score, URL components, warnings, decoded Lamai trees, headers/CSP/cookies/scripts/certificate details.
  - `PDFReportGenerator` converts the HTML to PDF.

- LLM JSON export:
  - `generateLLMJson(from:brief:)` serializes prompt priming, summary, URL reports, headers, TLS/cookies/scripts, and filtered findings.
  - `LLMPriming` embeds instructions for an external model to produce plain-language verdicts.

There is no local LLM or natural-language explanation generator in production code. The app creates structured JSON and prompt text for a user to copy into an external model.

## Risky Areas For False Positives

1. Missing CSP and HSTS are heavily penalized even for many legitimate sites. This may be valid as hygiene scoring, but it can look like maliciousness to users.

2. Modern frontend apps often have high script density, large inline script blocks, missing SRI on same-origin scripts, complex CSPs, protocol-relative legacy assets, or many external hosts. Current scoring can punish normal SaaS/CDN patterns.

3. Cookie tracking heuristics intentionally err on caution. High entropy, `SameSite=None`, broad path/domain, and non-`HttpOnly` often occur in analytics, auth, A/B testing, consent, or CDN infrastructure.

4. Fresh DV certificates are common for legitimate new deployments, automated renewals, preview environments, and short-lived infrastructure.

5. Static suspicious TLD penalties are broad and explicitly marked as needing normalization. `.xyz`, `.top`, `.shop`, `.site`, etc. can be legitimate.

6. Brand matching through substring, Levenshtein, and 2-gram similarity can punish benign words, subdomains, campaign paths, localization, and user-added keywords.

7. Host/domain analysis is skipped when the previous hop has the same domain/TLD. That reduces duplicate penalties, but may also suppress meaningful subdomain/host-specific checks in redirect chains.

8. `HTTPResponseExtractor` lowercases the path before fetching. Some servers treat paths case-sensitively, so the observed response may differ from the submitted URL.

9. The GET omits query and fragment. This is intentional and privacy-preserving, but the resulting score describes a clean core-path visit, not necessarily the full submitted URL behavior.

10. Redirect and body meta refresh handling can enqueue new URLs, but decoded URL requeueing from offline PQF is currently disabled/ignored in `AnalysisEngine`.

11. HTML/script parsing is byte-oriented and fast, but brittle against malformed, minified, framework-generated, streamed, or non-UTF8 pages.

12. Debug `print` calls remain in production-path analyzers unless stripped by build configuration, which can hide real timing/noise problems and makes tests noisy.

## Duplicated Logic / Technical Debt Candidates

- Warning construction is duplicated everywhere. There is no typed finding catalog or central builder for consistent severity, penalty, source, bit flag, and machine code.

- Score constants are centralized, but score application is not. Analyzers still decide when and how penalties apply.

- Query/fragment/path decoded-finding logic is split between `KeyValuePairAnalyzer`, `NodeWalker`, `PathAnalyzer`, and duplicated `checkMultipleURLs` helpers.

- JSON generation has active old code plus a commented newer builder. `GenerateJSONReport.swift` says it is a terrible JSON and `GenerateJSONReport2.swift` is commented out.

- Brief JSON export appears to use mismatched keys: `SecurityWarningTriage.generateWarningJson` returns `findingsByUrls`, but `GenerateJSONReport.swift` reads `findings_by_urls`.

- CSP logic is spread across extractor, analyzer, directive evaluators, config flags, nonce/external matching, merge utilities, header rebuild, and CSP recommendation. It needs a clearer intermediate representation.

- `HTTPRespAnalyzer` is doing orchestration plus redirect logic plus body preview generation plus persistence back to `URLQueue`. It is too large and has unrelated responsibilities.

- `ScriptInlineAnalyzer` is large and stateful. It mixes soup generation, byte filtering, API classification, UI marker mutation, warning construction, and scoring.

- `URLQueue.shared` is a global mutable bus used by analyzers, extractors, UI, scoring, reports, cookies, and TLS memory. This makes ordering, async safety, and tests fragile.

- `HTTPResponseExtractor.sharedInstance.sslCertificateDetails` is global delegate state. Concurrent requests or future parallelism would risk certificate data bleeding between analyses.

- `AnalysisStateReset.reset()` resets many fields but not all generated output fields (`summary`, HTML, JSON strings, token estimates, internal errors, `bitFlagInt`, `analysisCompleted`, `specialFlag`). This can leak previous-run UI/report state.

- Some comments and docs describe requeueing decoded URLs, no-query GET behavior, or TLS trust behavior differently from current implementation details. The docs should be reconciled after refactors.

## Files To Refactor First

1. `Sources/AnalysisEngine.swift`
   - Introduce an explicit `AnalysisContext` instead of relying on `URLQueue.shared` everywhere.
   - Clarify queue transitions and redirect/meta/decoded URL enqueue policy.
   - Make `MAX_HOP` finalization behavior call `Finalyzer` consistently.

2. `Sources/Finalyzer.swift`
   - Separate score aggregation, summary inference, grouping, HTML generation, and JSON generation.
   - Add deduplication/suppression before scoring.

3. `Sources/Models/WarningsAndPenalty/*`
   - Split `SecurityWarning` into evidence/finding/score impact or add a typed finding catalog.
   - Make machine-readable codes mandatory before LLM/export logic depends on them.

4. `Sources/Analyzer/HTTPResponse/Response/HTTPRespAnalyzer.swift`
   - Break into response-code, redirect, body, TLS, cookie, CSP, header, and UI-materialization stages.
   - Move body preview truncation and final `OnlineURLInfo` persistence out of the analyzer.

5. `Sources/Extractor/HTTPResponse/HTTPResponseExtractor.swift`
   - Preserve path case unless intentionally normalized elsewhere.
   - Make query omission explicit in a named URL-building function.
   - Remove global TLS delegate state before adding any parallel fetch support.

6. `Sources/Analyzer/HTTPResponse/HTML/Scripts/ScriptInlineAnalyzer.swift`
   - Extract a script evidence scanner that returns typed events.
   - Keep UI snippet positions separate from scoring decisions.

7. `Sources/Analyzer/HTTPResponse/Headers/CSP/*`
   - Build one CSP intermediate representation and run analyzers over it.
   - Move nonce/source matching and directive quality checks behind explicit interfaces.

8. `Sources/Generator/Report/GenerateJSONReport.swift` and `Sources/Generator/Report/JSON/*`
   - Consolidate the active and abandoned JSON builders.
   - Fix brief key mismatch.
   - Version the schema.

9. `Sources/Analyzer/URLComponent/Host/DomainAnalyzer.swift`, `SubdomainAnalyzer.swift`, `PathAnalyzer.swift`, `NodeWalker.swift`
   - Centralize brand/scam/entropy checks and suppress duplicate findings before scoring.

10. `Sources/Utilities/AnalysisStateReset.swift`
    - Reset every mutable output field in `URLQueue.shared`, including summary, generated reports, JSON, internal errors, bit flags, completion state, and special flags.

## Request Flow Diagram

```mermaid
flowchart TD
    A["URLInputViewModel sanitizes input"] --> B["URLAnalysisViewModel starts AnalysisEngine.analyze"]
    B --> C["AnalysisStateReset + UserHeuristicsCache.load"]
    C --> D["URLComponentExtractor creates URLInfo"]
    D --> E{"critical parse warning?"}
    E -- yes --> Z["Finalyzer.finalizeAnalysis"]
    E -- no --> F["offlineQueue append"]
    F --> G["HostAnalyser"]
    G --> H["PQFAnalyzer: path/query/fragment/Lamai"]
    H --> I{"critical offline warning?"}
    I -- yes --> Z
    I -- no --> J["HTTPGetCoordinator / HTTPResponseExtractor"]
    J --> K["OnlineURLInfo: status, headers, body, cookies, TLS, location"]
    K --> L["HTTPRespAnalyzer"]
    L --> M["Response code + redirect analysis"]
    L --> N["HTML/script/meta analysis"]
    L --> O["TLS analysis"]
    L --> P["Cookie analysis"]
    L --> Q["CSP + headers analysis"]
    M --> R{"redirect or meta refresh found?"}
    N --> R
    R -- yes --> S["sanitize target + append new URLInfo"]
    S --> G
    R -- no --> T{"more queued URLs?"}
    T -- yes --> G
    T -- no --> Z
    Z --> U["score + grouped warnings + summary + HTML + LLM JSON"]
```

## Validation And Test Commands

This is an Xcode project, not a Swift Package. There is no `Package.swift`.

Useful commands from the repository root:

```sh
# List tracked/untracked changes
git status --short

# Search fast
rg "SecurityWarning|PenaltySystem|TODO" Sources

# Build/test from Xcode GUI
open LegitURL.xcodeproj

# CLI test, when full Xcode is selected
xcodebuild test -project LegitURL.xcodeproj -scheme LegitURLTests -destination 'platform=iOS Simulator,name=iPhone 16'

# If xcodebuild reports Command Line Tools are selected, switch to full Xcode first
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
```

Current local note: `xcodebuild -list -project LegitURL.xcodeproj` could not run in this environment because the active developer directory is `/Library/Developer/CommandLineTools`, not a full Xcode installation.

The only visible XCTest file is `LegitURLTests/LegitURLTests.swift`. It contains an async performance-style integration test that runs a real analysis against one live URL and asserts duration under 4 seconds. There are no obvious unit tests for individual analyzers, scoring, warning deduplication, JSON schema, CSP parsing, cookie scoring, or redirect queue behavior.

## Refactor Guardrails

- Keep production behavior stable while extracting structure. Many rules are heuristic and user-facing; changes need snapshot examples.
- Add analyzer-level fixtures before changing penalties. Good first targets: URL parsing, domain/subdomain brand matching, Lamai decoded URL detection, cookie bit flags, CSP presence/report-only/malformed cases, and score aggregation.
- Introduce machine-readable finding codes before rewriting reports or LLM export.
- Make query-stripping and clean-GET behavior explicit in naming and documentation so users understand what the verdict covers.
- Deduplicate findings before changing score weights; otherwise score changes will be hard to interpret.
