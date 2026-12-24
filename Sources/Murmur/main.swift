import AppKit

// Development runs never touch the real API keys.
if CommandLine.arguments.contains("--snapshot") || CommandLine.arguments.contains("--check-navigation")
    || CommandLine.arguments.contains("--film") || CommandLine.arguments.contains("--product-shots") {
    SecretStore.disabled = true
}

// `Murmur --snapshot <dir>` draws the interface offscreen to PNGs and quits
// (a development aid: it needs no screen-recording permission).
// `--configured`: draw the app as someone who has set it up sees it, with
// placeholder keys and both permissions shown as granted.
if CommandLine.arguments.contains("--configured") || CommandLine.arguments.contains("--product-shots") {
    SecretStore.placeholders = ["doubao": "placeholder-key", "llm": "placeholder-key"]
    Permissions.assumeGranted = true
}

if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
    MainActor.assumeIsolated { Snapshots.run(into: dir) }
    exit(0)
}

// `Murmur --product-shots <dir>` draws the README's still pictures.
if let i = CommandLine.arguments.firstIndex(of: "--product-shots"), i + 1 < CommandLine.arguments.count {
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
    MainActor.assumeIsolated { ProductShots.run(into: dir) }
    exit(0)
}

// `Murmur --film <dir> [--only name]` records the README's demos as frames.
if let i = CommandLine.arguments.firstIndex(of: "--film"), i + 1 < CommandLine.arguments.count {
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
    let only = CommandLine.arguments.firstIndex(of: "--only").map { CommandLine.arguments[$0 + 1] }
    MainActor.assumeIsolated { Films.run(into: dir, only: only) }
    exit(0)
}

if CommandLine.arguments.contains("--check-navigation") {
    let ok = MainActor.assumeIsolated { Snapshots.checkNavigation() }
    exit(ok ? 0 : 1)
}

if CommandLine.arguments.contains("--self-test-audio") {
    SecretStore.disabled = true
    SecretStore.placeholders = ["doubao": "self-test-placeholder"]
    let ok = MainActor.assumeIsolated { runAudioSelfTest() }
    exit(ok ? 0 : 1)
}

@MainActor
private func runAudioSelfTest() -> Bool {
    let _ = NSApplication.shared
    let auth = Permissions.microphone
    print("mic_auth=\(auth.rawValue) default_out=\(AudioDevices.defaultOutputDeviceUID() ?? "nil") sys_out=\(AudioDevices.defaultSystemOutputDeviceUID() ?? "nil") builtin_out=\(AudioDevices.builtInOutputDeviceUID() ?? "nil")")
    let inputs = AudioDevices.inputs()
    for d in inputs {
        print("input: id=\(d.deviceID) name=\"\(d.name)\" default=\(d.isDefault) builtIn=\(d.isBuiltIn) virtual=\(d.isVirtual) agg=\(d.isAggregate) alive=\(d.isAlive)")
    }

    // 1. Live AudioCapture + Cue timing test
    let capture = AudioCapture(preferredDeviceUID: AppSettings.shared.preferredMicUID)
    final class Stats: @unchecked Sendable {
        let lock = NSLock()
        var levelBatches = 0
        var peakLevel: Float = 0
        var lost = false
    }
    let stats = Stats()
    capture.onLevels = { levels in
        stats.lock.withLock {
            stats.levelBatches += 1
            if let m = levels.max(), m > stats.peakLevel { stats.peakLevel = m }
        }
    }
    capture.onLost = { stats.lock.withLock { stats.lost = true } }

    let tStart = Date()
    do {
        try capture.start()
    } catch {
        print("FAIL capture.start threw: \(error)")
        return false
    }
    let startMs = Int(Date().timeIntervalSince(tStart) * 1000)
    let activeMic = capture.activeDeviceName

    let tCue1 = Date()
    Cue.play(.start)
    let cue1MainMs = Int(Date().timeIntervalSince(tCue1) * 1000)
    let cue1Result = Cue.waitForPlaybackForSelfTest(timeout: 3.0)

    RunLoop.main.run(until: Date().addingTimeInterval(1.0))

    let tStop = Date()
    capture.stop()
    let stopMs = Int(Date().timeIntervalSince(tStop) * 1000)

    let tCue2 = Date()
    Cue.play(.stop)
    let cue2MainMs = Int(Date().timeIntervalSince(tCue2) * 1000)
    let cue2Result = Cue.waitForPlaybackForSelfTest(timeout: 3.0)

    let pcm = capture.tape.all
    var maxSample: Int16 = 0
    pcm.withUnsafeBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for s in samples {
            let a: Int16 = s == Int16.min ? Int16.max : abs(s)
            if a > maxSample { maxSample = a }
        }
    }
    let (levelBatches, peakLevel, lost) = stats.lock.withLock { (stats.levelBatches, stats.peakLevel, stats.lost) }

    print("capture_start_ms=\(startMs) capture_stop_ms=\(stopMs) active_mic=\"\(activeMic ?? "nil")\"")
    print("cue_start_main_ms=\(cue1MainMs) cue_start_bg=\(String(describing: cue1Result))")
    print("cue_stop_main_ms=\(cue2MainMs) cue_stop_bg=\(String(describing: cue2Result))")
    print("pcm_bytes=\(pcm.count) level_batches=\(levelBatches) peak_level=\(peakLevel) max_sample=\(maxSample) lost=\(lost)")

    // 2. Full DictationEngine + HUDController tap-to-listen lifecycle test
    // (simulates a 90 ms shortcut tap and verifies HUD enters & stays in .listening for 1.5 s)
    let engine = DictationEngine.shared
    let hudController = HUDController(model: engine.hud)
    _ = hudController

    let pressAt = Date()
    engine.press(.dictate, at: pressAt)
    let pressMainMs = Int(Date().timeIntervalSince(pressAt) * 1000)
    RunLoop.main.run(until: Date().addingTimeInterval(0.09))
    engine.release(.dictate, at: pressAt.addingTimeInterval(0.09))

    // Wait 1.5 s and verify engine is actively .listening (not stuck, not auto-closed)
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    let stateAfterWait = engine.state
    let hudModeAfterWait = engine.hud.mode
    let cancelStart = Date()
    engine.cancel()
    let cancelMs = Int(Date().timeIntervalSince(cancelStart) * 1000)
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))

    print("engine_press_ms=\(pressMainMs) state_at_1.5s=\(stateAfterWait) hud_mode=\(String(describing: hudModeAfterWait)) cancel_ms=\(cancelMs)")

    var passed = true
    if startMs > 1500 { print("FAIL startMs too slow: \(startMs)"); passed = false }
    if stopMs > 1000 { print("FAIL stopMs too slow: \(stopMs)"); passed = false }
    if cue1MainMs > 50 || cue2MainMs > 50 { print("FAIL Cue.play blocked main thread!"); passed = false }
    if pressMainMs > 1500 { print("FAIL engine.press blocked main thread: \(pressMainMs) ms"); passed = false }
    if cancelMs > 500 { print("FAIL engine.cancel blocked main thread: \(cancelMs) ms"); passed = false }
    if stateAfterWait != .listening { print("FAIL engine was not listening after 1.5s: \(stateAfterWait)"); passed = false }
    if case .listening = hudModeAfterWait { } else { print("FAIL HUD was not in .listening mode: \(String(describing: hudModeAfterWait))"); passed = false }
    if pcm.count < 16_000 { print("FAIL insufficient PCM bytes: \(pcm.count)"); passed = false }
    if levelBatches < 5 { print("FAIL insufficient level callbacks: \(levelBatches)"); passed = false }
    if lost { print("FAIL onLost fired unexpectedly"); passed = false }
    if AppSettings.shared.sounds {
        if let r = cue1Result, !r.ok { print("FAIL cue1 background playback failed: \(r)"); passed = false }
        if let r = cue2Result, !r.ok { print("FAIL cue2 background playback failed: \(r)"); passed = false }
    }
    print(passed ? "SELF_TEST_AUDIO: PASS" : "SELF_TEST_AUDIO: FAIL")
    return passed
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
