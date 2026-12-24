# Why Murmur exists

This document explains the problem Murmur was built to solve, the product and technical trade-offs behind it, what it deliberately leaves out, and how it has evolved.

## The problem

Most of a typical workday goes into writing: Slack messages, client emails, document comments, call notes, and increasingly, long, context-heavy prompts for AI coding and writing tools.

Speaking is much faster than typing, especially in Chinese where every phrase normally goes through a Pinyin IME and candidate selection. On top of that, a lot of daily work involves writing in English to colleagues abroad, which adds the friction of composing in a second language.

In practice, standard dictation tools still fell short in two ways:

1. **Raw transcripts take too long to clean up.** Normal speech is full of *ums*, restarts, and mid-sentence course corrections ("Tuesday, no, Wednesday"). You can't paste a raw transcript straight into an email, and editing it by hand often takes as long as typing would have.
2. **Everyday friction kills the habit.** If you have to switch windows, copy and paste manually, guess whether the mic is actually picking you up, or worry about a dropped connection eating a two-minute thought, you stop reaching for dictation.

## Requirements

Murmur was designed around a concrete checklist:

1. **Strong Mandarin, English, and mixed-language recognition:** especially Chinese sentences peppered with English product names, code terms, and phrases.
2. **Clean written output with an editable prompt:** remove fillers and false starts, resolve self-corrections, and fix punctuation and formatting without rewriting away your voice.
3. **One-shortcut insertion anywhere:** paste straight into whatever app you're in without changing focus.
4. **Speak in one language, paste in another:** clean up the spoken transcript first, then translate it into natural target-language prose.
5. **In-place rewriting and translation:** highlight existing text and use the same shortcuts to polish or translate it without touching the mic.
6. **Zero lost speech:** survive dropped Wi-Fi, app crashes, and flaky LLM APIs with graceful fallbacks.
7. **Bring your own keys and model:** no Murmur account, no subscription, and no middleman server.
8. **Small, native Mac utility:** lives quietly in the menu bar and only appears while active.

Existing dictation apps missed one or more of these (especially mixed Chinese/English accuracy, BYOK flexibility, or editable prompts), so I built Murmur.

## How it works

Press a global shortcut and start talking. Murmur streams audio to Doubao and displays live text in a small floating bar at the bottom of your screen. Press the shortcut again to finish: Murmur waits for Doubao's more accurate second pass, sends the transcript to your chosen LLM with your polish prompt, pastes the result at your cursor, and leaves a copy on the clipboard.

A second shortcut runs the same flow plus a translation step into your chosen target language. Started in the wrong mode halfway through a long thought? Pressing the other shortcut while speaking (or while polishing) switches cleanly between Polish and Translate without stopping the microphone or losing a word. If you already have text selected when you press either shortcut, Murmur skips the microphone and rewrites or translates the selection in place.

## Key design choices

**A chained three-stage pipeline instead of one combined prompt.** Many dictation tools run translation in a single prompt that skips polishing, which makes output harder to control and forces you to duplicate tone and formatting rules. Murmur keeps Speech (ASR), Polish (LLM), and Translate (LLM) as distinct, sequential stages. Because Translate consumes Polish's cleaned output, every improvement to your vocabulary or polish prompt improves translation too, and each stage can be inspected, tested, and tuned on its own.

**Doubao ASR 2.0 for speech recognition.** Accurate Mandarin and mixed Chinese/English recognition was the hardest constraint. Doubao's streaming WebSocket API handles code-switching well, gives immediate live feedback while you talk, and runs a higher-accuracy second pass over each completed sentence before final delivery.

**Any OpenAI-compatible model for polishing and translation.** Models improve and drop in price quickly, so hardcoding one provider would lock the app in time. Speaking standard Chat Completions lets you use OpenRouter (the default, giving one-key access to most models), OpenAI, DeepSeek, or a local server like Ollama or LM Studio when you want text to stay on your Mac.

**Exposed, editable prompts.** Writing style is personal. Murmur ships with careful defaults for polishing and translation, puts both prompts directly in Settings, and includes a built-in **Try it** panel so you can test tweaks on sample text before relying on them.

**Bring your own keys.** Skipping user accounts and a hosted backend keeps the app simple, free to run, and private: audio goes straight to Doubao, text goes straight to your chosen LLM endpoint, and you only pay those providers for actual usage.

**A non-activating floating bar.** Dictation happens inside another task, so a regular window would steal focus and break your flow. The floating capsule never takes keyboard focus, shows live status and words while active, and only claims `Esc` globally while recording so you can discard a take without interfering with `Esc` in other apps the rest of the time.

**Context-sensitive shortcuts instead of modes.** With nothing selected, the shortcut dictates; with text selected, it rewrites. Translation has its own dedicated shortcut rather than a toggle hidden in settings, so you always know what you're going to get before you start speaking.

**Paste, and keep a clipboard copy.** Some fields reject synthetic paste events, and sometimes you start dictating without a text field focused. Keeping every result on the clipboard, and telling you in the bar whether it was pasted or only copied, means you never have to repeat yourself.

## Guardrails

- **Never discard what the user said.** Every failure mode degrades instead of failing empty: if translation fails, the polished text goes in; if polishing fails, the raw transcript goes in; if Doubao drops mid-sentence, Murmur keeps recording locally, reconnects, and catches up; if it can't reconnect, the audio stays on disk for **Transcribe Again**.
- **Be explicit about state.** The floating bar tells you plainly when it's reconnecting, recording locally, pasting, copying only, or missing tail audio, along with what to do next.
- **Stay single-purpose.** Every feature serves the same loop: turning what you mean into clean text right where you're working.
- **Keep data local.** API keys and temporary recordings live in user-only files on your Mac. Usage statistics store counts and timings only, never dictated text.
- **Stay native and lightweight.** Pure Swift/AppKit/SwiftUI with no Dock icon during normal use and minimal idle overhead.

## Out of scope

- **Meeting recording or long-form transcription:** Sessions cap at 15 minutes; Murmur is for interactive writing, not transcribing calls or audio files.
- **Fully offline speech recognition:** Doubao requires an internet connection. Murmur protects your recording when the network drops, but still needs connectivity to transcribe it.
- **Voice commands or desktop automation:** Spoken input always becomes text. Murmur doesn't run commands or control your Mac.
- **AI chat:** The LLM strictly cleans up or translates your words according to your prompt.
- **Cloud accounts, sync, or team billing:** Everything stays local to one Mac.
- **Cross-platform support:** Built specifically for modern macOS on Apple silicon.

## Release history

- **1.0 (Core dictation and selection rewrite):** Press-to-talk streaming via Doubao, LLM polishing with an editable prompt, cursor/pointer insertion with clipboard fallback, in-place selection rewriting, and basic usage stats.
- **1.1 (Translation and smoother setup):** Added the translate shortcut (`⌃⌘X`) for both speech and selections, multi-line capsule sizing, clearer Accessibility onboarding (including macOS 27's *Device Control and Data Access* naming), and a shared signing certificate so updates keep permissions.
- **1.2 (Resilience):** Live WebSocket reconnection with confirmed-utterance tracking so nothing is lost or billed twice, local disk recording during capture with **Transcribe Again** and crash/quit recovery, LLM retry and truncation guards, and menu bar Copy actions for the last result and raw transcript.
- **1.3 (Quiet auto-stop):** Automatic stop after 2 minutes without new words from Doubao (configurable, ignoring reconnect time) so an accidental shortcut never runs up a bill, plus stripping stray `~~` strikethrough wrappers from final output.
- **1.4 (Escape to cancel and anchored capsule motion):** Pressing `Esc` while recording cancels and discards the session immediately, and capsule resize transitions stay anchored around a fixed bottom-center point across all states.
- **1.5 (Daily ergonomics and safer interactions):** Double-`Esc` protection for long recordings, focused-display and top/bottom capsule placement, hybrid tap-to-toggle / hold-to-talk shortcuts, microphone selection with live testing, personal vocabulary hints for Doubao and polishing, menu bar language switching, truthful working/badge icon states and last-issue details, optional clipboard restoration, OpenRouter model browser and provider presets, and General settings reorganization.
- **1.6 (Chained pipeline visuals and gentle audio):** Connected `Speech → Polish → Translate` sidebar rail, interactive pipeline map on Overview, stage breadcrumbs, full-chain Polish-to-Translate playground in Try it, live capsule stepper with completion metrics and milestone tracking, and warm felt-damped midrange audio cues.
- **1.7 (Mid-session mode switching):** Press the other shortcut while speaking (or while transcribing/polishing) to switch seamlessly between Polish and Translate without interrupting the recording or losing words, with live capsule and audio confirmation plus updated recovery metadata.
- **1.8 (Quick Lookup popup):** Added non-destructive `⌃⌘E` Quick Lookup for bidirectional Chinese ⇄ English comprehension, powered by a standalone editable prompt separate from Polish and Translate. Lets the LLM decide between adaptive dictionary layout (core gloss, IPA/Pinyin with Youdao Dictionary pronunciation, context-aware sense ranking via nearby Accessibility text, aligned POS definitions, word forms, and collocations with in-card drill-down) and clean sentence translation, with selection-anchored dark Liquid Glass motion, drag-to-pin, in-memory repeat caching, quick-copy (`↩` or click), and an empty-selection scratchpad input.
- **1.8.1 (Quick Lookup scratchpad fix):** Fixed submitting from Quick Lookup's scratchpad (via Enter or the submit button) dismissing the panel instead of starting the lookup, tightened outside-click hit-testing around the card, and guarded Chinese/Japanese IME composition.
- **1.8.2 (Quick Lookup polish):** Enabled reliable non-activating hover highlighting, pointing-hand cursor, and press feedback across every control in the lookup popup (including Copy, scratchpad Submit, expandable source strips, and error actions), and removed the top-left language-direction badge so language detection is handled cleanly by the LLM alone.
- **1.8.3 (Quick Lookup header balance):** Anchored the `translate` mark in the top-left of the lookup header across all states so the scratchpad input aligns cleanly flush-left and loading states stay uncluttered.
- **1.8.4 (Single-target hover fix):** Replaced per-control `NSTrackingArea` views with a single card-level pointer hit-tester (`LookupHoverTracker`) so moving across rows and buttons highlights strictly one item at a time and never leaves previously hovered items stuck highlighted.
- **1.8.5 (Zero-shift Quick Lookup placement):** Pre-measures Quick Lookup's exact card size before showing a previously hidden panel, welds the card to top-leading/bottom-leading inside its shadow container so margin trims never shift visible pixels, and overrides `constrainFrameRect` so transparent shadow padding near screen edges never triggers AppKit nudges.
- **1.8.6 (Bottom-right pointer anchoring):** Anchors Quick Lookup's top-left corner just to the bottom-right of the mouse pointer (and flush with the left edge of selected text) with a matching `.topLeading` unfurl entrance.
- **1.8.7 (Bounded Quick Lookup dragging):** Clamps the visible Quick Lookup card inside active display visible bounds (below the menu bar, above the Dock, and within outer display edges) during dragging, streaming resizes, and display changes so the top drag header can never get stuck off-screen while preserving smooth multi-monitor dragging.
- **1.8.8 (Reliable insertion in Electron webviews and rich text editors):** Separated opaque web/container roles (`AXWebArea`, `AXWindow`, `AXScrollArea`, etc.) from non-text controls so dictation inserts cleanly into Electron/VS Code webviews, `contenteditable` editors, and GPU terminals; expanded editability detection across ancestor chains, `AXHighestEditableAncestor`, settable `AXSelectedText`, and `AXSelectedTextMarkerRange`; fixed `AccessibilityBooster` retry handling and hit-testing through Murmur's own floating HUD.
- **1.8.9 (Screen-mirroring & HDMI-proof microphone capture):** Replaced `AVAudioEngine` input capture (whose hidden input+output aggregate device failed with `1937010544` / `kAudioHardwareNotRunningError` whenever default output was an HDMI TV, AirPlay display, or screen-mirroring sink) with pure input-only CoreAudio `AUHAL`, preferring the Mac's built-in microphone over virtual/aggregate mirroring drivers and automatically falling back to the built-in mic if a primary device fails to start.
- **1.8.10 (Non-blocking sound cues & pronunciation output fallback):** Moved UI cue and pronunciation playback off the main thread onto dedicated serial audio queues with stalled-device cooldown (`AudioOutputRouter`), routing cues through macOS's Sound Effects output (`DefaultSystemOutput`) and automatically falling back to built-in speakers so a stalled HDMI/AirPlay output can never freeze dictation or the HUD.
