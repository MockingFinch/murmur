import AppKit
import MurmurCore
import SwiftUI

/// Draws every state of the interface to PNG files, offscreen.
@MainActor
enum Snapshots {
    static func run(into dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        UsageStore.shared.preview(sampleRecords())

        let hudStates: [(String, (HUDModel) -> Void)] = [
            ("listening", { m in m.startListening(); m.level = 0.7 }),
            ("listening-live", { m in
                m.startListening(); m.level = 0.45
                m.liveText = "我觉得这个方案其实还可以，就是时间上可能有点紧"
            }),
            ("listening-one-line", { m in
                m.startListening(); m.level = 0.5
                m.liveText = "Besides that, you can see."
            }),
            ("listening-two-lines", { m in
                m.startListening(); m.level = 0.5
                m.liveText = "Besides that, you can see that when the content only has one line, the capsule should hug it instead of leaving room."
            }),
            ("listening-long", { m in
                m.startListening(); m.level = 0.55
                m.liveText = "下周的安排是这样的：周三之前先把初版发出来，周四请设计团队一起过一遍，收集大家的意见，周五集中把新手引导的流程打磨好，然后交给测试同学做一轮完整的回归。"
            }),
            ("listening-long-en", { m in
                m.startListening(); m.level = 0.3
                m.liveText = "So the plan for next week is to ship the first draft on Wednesday, collect feedback from the design team on Thursday, and then spend Friday polishing the onboarding flow before we hand it over to QA for a full regression pass."
            }),
            ("listening-reconnecting", { m in m.startListening(); m.level = 0.5; m.link = .reconnecting }),
            ("listening-reconnecting-text", { m in
                m.startListening(translatingTo: "English"); m.level = 0.5; m.link = .reconnecting
                m.liveText = "我觉得这个方案其实还可以，就是时间上可能有点紧"
            }),
            ("listening-recording-only", { m in m.startListening(); m.level = 0.4; m.link = .recordingOnly }),
            ("listening-last-minute", { m in
                m.startListening(); m.level = 0.4
                m.startedAt = Date().addingTimeInterval(-(DictationEngine.maxRecording - 42))
            }),
            ("listening-escape-confirm", { m in
                m.startListening(); m.level = 0.45; m.escapeConfirm = true
                m.liveText = "So the plan for next week is to ship the first draft on Wednesday."
            }),
            ("listening-quiet-countdown", { m in
                m.startListening(); m.level = 0.1; m.quietCountdown = 12
                m.liveText = "Let's review this on Thursday."
            }),
            ("listening-switched-translate", { m in
                m.startListening(translatingTo: "English", polishEnabled: true); m.level = 0.45
                m.liveText = "其实我觉得这个方案还可以，只是时间稍微紧了一点"
                m.modeNotice = .init(tone: .translate, text: "Switched to English")
            }),
            ("listening-switched-polish", { m in
                m.startListening(polishEnabled: true); m.level = 0.45
                m.liveText = "So the plan for next week is to ship the first draft on Wednesday."
                m.modeNotice = .init(tone: .polish, text: "Switched to Polish")
            }),
            ("arming", { m in m.show(.arming) }),
            ("transcribing", { m in m.show(.transcribing(retry: 0)) }),
            ("reconnecting", { m in m.show(.transcribing(retry: 3)) }),
            ("polishing", { m in
                m.pipeline = HUDModel.Pipeline(stages: [.speech, .polish], active: .polish, completed: [.speech])
                m.preview = "嗯那个我觉得这个方案呢其实还可以"
                m.show(.model(.polish, retry: 0, thinking: false))
            }),
            ("polishing-long", { m in
                m.pipeline = HUDModel.Pipeline(stages: [.speech, .polish], active: .polish, completed: [.speech])
                m.show(.model(.polish, retry: 0, thinking: false))
                m.liveText = "下周安排：周三前发出初版；周四请设计团队评审并收集意见；周五打磨新手引导流程，之后交给测试做完整回归。"
                m.waitingSince = Date().addingTimeInterval(-9)
            }),
            ("thinking", { m in m.show(.model(.polish, retry: 0, thinking: true)) }),
            ("retrying", { m in m.show(.model(.polish, retry: 2, thinking: false)); m.waitingSince = Date().addingTimeInterval(-47) }),
            ("listening-translate", { m in m.startListening(translatingTo: "Simplified Chinese", polishEnabled: true); m.level = 0.6 }),
            ("translating", { m in
                m.pipeline = HUDModel.Pipeline(stages: [.speech, .polish, .translate], active: .translate,
                                               completed: [.speech, .polish], targetLanguage: "Japanese")
                m.preview = "So the plan for next week is to ship the first draft on Wednesday."
                m.show(.model(.translate("Japanese"), retry: 0, thinking: false))
                m.liveText = "来週の予定としては、水曜日に"
            }),
            ("translating-selection", { m in
                m.preview = "我觉得这个方案其实还可以，就是时间上可能有点紧。"
                m.show(.model(.translate("English"), retry: 0, thinking: false))
            }),
            ("done-translated", { m in m.show(.done("Translated and inserted", detail: "142 chars · 3.1× faster")) }),
            ("refining", { m in m.show(.model(.refine, retry: 0, thinking: false)) }),
            ("done", { m in m.show(.done("Inserted and copied", detail: "186 chars · 38s saved")) }),
            ("notice-warning", { m in m.show(.notice(.init(tone: .warning, title: "Inserted without polishing", detail: "No complete answer within 180 seconds."))) }),
            ("notice-error", { m in m.show(.notice(.init(tone: .error, title: "Couldn't transcribe", detail: "Doubao didn't accept the key."))) }),
            ("notice-info", { m in m.show(.notice(.init(tone: .info, title: "No speech detected", detail: nil))) }),
            ("notice-missing", { m in
                m.show(.notice(.init(tone: .warning, title: "Inserted, but the last 1:12 is missing",
                                     detail: "The recording is saved: Transcribe Again from the menu bar. Doubao: The network connection was lost.")))
            }),
            ("notice-recovered", { m in
                m.show(.notice(.init(tone: .warning, title: "A recording wasn't transcribed",
                                     detail: "Nothing is lost: transcribe it again from the Murmur menu bar.")))
            }),
            ("cancelled", { m in m.show(.cancelled) }),
        ]
        let only = CommandLine.arguments.firstIndex(of: "--only").map { CommandLine.arguments[$0 + 1] }
        for (name, setUp) in hudStates where only.map({ "hud-\(name)".contains($0) }) ?? true {
            let model = HUDModel()
            setUp(model)
            let view = ZStack {
                LinearGradient(colors: [Color(hex: 0x9FB6D6), Color(hex: 0xE8D9C9)], startPoint: .top, endPoint: .bottom)
                HUDView(model: model, snapshot: true)
            }
            render(view, size: HUDView.canvas, dark: true, to: dir.appendingPathComponent("hud-\(name).png"))
        }

        for page in Page.allCases where only.map({ "page-\(page.rawValue)".contains($0) }) ?? true {
            for dark in [false, true] {
                let navigator = Navigator()
                navigator.page = page
                let view = RootView().environment(navigator).background(Color(nsColor: .windowBackgroundColor))
                render(view, size: NSSize(width: 920, height: 1100), dark: dark,
                       to: dir.appendingPathComponent("page-\(page.rawValue)-\(dark ? "dark" : "light").png"))
            }
        }
        if only.map({ "page-translate-lookup".contains($0) }) ?? true {
            for dark in [false, true] {
                let navigator = Navigator()
                navigator.page = .translate
                navigator.translateSection = .lookup
                let view = RootView().environment(navigator).background(Color(nsColor: .windowBackgroundColor))
                render(view, size: NSSize(width: 920, height: 1100), dark: dark,
                       to: dir.appendingPathComponent("page-translate-lookup-\(dark ? "dark" : "light").png"))
            }
        }

        let lookupStates: [(String, NSSize, (LookupModel) -> Void)] = [
            ("dict-en", NSSize(width: 440, height: 540), { m in
                m.isVisible = true
                m.phase = .ready(query: "swim", entry: LookupEntry(
                    mode: .dictionary,
                    direction: .enToZh,
                    headword: "swim",
                    brief: "游泳",
                    phoneticUS: "/swɪm/",
                    phoneticUK: "/swɪm/",
                    definitions: [
                        .init(pos: "v.", meaning: "游泳；横渡；游（某一泳姿）；浸，泡；漂浮；眩晕"),
                        .init(pos: "n.", meaning: "游泳；（河流中）适合钓鱼的静止深水处，深潭；潮流"),
                        .init(pos: "adj.", meaning: "游泳时穿戴的"),
                    ],
                    forms: [
                        .init(label: "复数", word: "swims"),
                        .init(label: "第三人称单数", word: "swims"),
                        .init(label: "现在分词", word: "swimming"),
                        .init(label: "过去式", word: "swam"),
                        .init(label: "过去分词", word: "swum"),
                    ],
                    phrases: [
                        .init(term: "swim cap", gloss: "泳帽"),
                        .init(term: "teach fish to swim", gloss: "班门弄斧"),
                        .init(term: "in the swim", gloss: "了解情况；赶上潮流"),
                    ]
                ))
            }),
            ("dict-context", NSSize(width: 440, height: 480), { m in
                m.isVisible = true
                m.phase = .ready(query: "baked", entry: LookupEntry(
                    mode: .dictionary,
                    direction: .enToZh,
                    headword: "baked",
                    brief: "烘烤的；烘焙的",
                    phoneticUS: "/beɪkt/",
                    phoneticUK: "/beɪkt/",
                    tags: ["Graphics", "3D"],
                    contextSense: .init(
                        meaning: "烘焙的；预计算的",
                        note: "图形学中指将光照、阴影或法线信息提前计算并写入贴图，以降低实时渲染开销。"
                    ),
                    definitions: [
                        .init(pos: "adj.", meaning: "烘焙的；烤干的；烧制的"),
                        .init(pos: "v.", meaning: "烘烤；烘焙（bake 的过去式和过去分词）"),
                    ],
                    phrases: [
                        .init(term: "baked lighting", gloss: "烘焙光照"),
                        .init(term: "baked normal map", gloss: "烘焙法线贴图"),
                    ]
                ))
            }),
            ("dict-zh", NSSize(width: 440, height: 420), { m in
                m.isVisible = true
                m.pinned = true
                m.phase = .ready(query: "幂等性", entry: LookupEntry(
                    mode: .dictionary,
                    direction: .zhToEn,
                    headword: "幂等性",
                    brief: "idempotency / idempotence",
                    pinyin: "mì děng xìng",
                    tags: ["CS", "API"],
                    definitions: [
                        .init(pos: "n.", meaning: "The property of an operation that yields the same result whether applied once or multiple times."),
                        .init(pos: "API", meaning: "Safe to retry a request without causing duplicate side effects."),
                    ],
                    phrases: [
                        .init(term: "idempotent request", gloss: "幂等请求"),
                        .init(term: "ensure idempotency", gloss: "保证幂等性"),
                    ]
                ))
            }),
            ("sentence", NSSize(width: 470, height: 240), { m in
                m.isVisible = true
                m.phase = .ready(query: "我们一起去游泳", entry: LookupEntry(
                    mode: .sentence,
                    direction: .zhToEn,
                    translation: "Let's go swimming together."
                ))
            }),
            ("loading", NSSize(width: 440, height: 220), { m in
                m.isVisible = true
                m.phase = .loading(query: "RNM micro-normals", direction: .enToZh, thinking: false, retry: 0)
            }),
            ("scratchpad", NSSize(width: 440, height: 180), { m in
                m.isVisible = true
                m.phase = .scratchpad
                m.scratchpadText = "ephemeral"
            }),
        ]

        for (name, size, setUp) in lookupStates where only.map({ "lookup-\(name)".contains($0) }) ?? true {
            let model = LookupModel()
            setUp(model)
            let view = ZStack {
                LinearGradient(colors: [Color(hex: 0x9FB6D6), Color(hex: 0xE8D9C9)], startPoint: .top, endPoint: .bottom)
                LookupView(model: model, snapshot: true)
            }
            render(view, size: size, dark: true, to: dir.appendingPathComponent("lookup-\(name).png"))
        }
    }

    /// One window, pages switched the way the sidebar rows switch them: each
    /// switch must redraw the detail side. Returns false if one doesn't.
    static func checkNavigation() -> Bool {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let navigator = Navigator()
        let size = NSSize(width: 920, height: 680)
        let host = NSHostingView(rootView: RootView().environment(navigator))
        host.frame = NSRect(origin: .zero, size: size)
        let window = KeyableWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        window.makeKey()

        func detailPixels() -> Data {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            host.layoutSubtreeIfNeeded()
            // The right-hand side only: the sidebar's highlight doesn't count.
            let detail = NSRect(x: 300, y: 0, width: size.width - 300, height: size.height)
            guard let rep = host.bitmapImageRepForCachingDisplay(in: detail) else { return Data() }
            host.cacheDisplay(in: detail, to: rep)
            return rep.tiffRepresentation ?? Data()
        }

        // Rows set the page directly; offscreen windows get no clicks, so
        // set it the same way and check the right side follows.
        var ok = true
        var previous = detailPixels()
        for page in [Page.speech, .polish, .translate, .general, .overview] {
            navigator.page = page
            let now = detailPixels()
            let changed = now != previous
            print("→ \(page.rawValue): detail \(changed ? "redrawn" : "UNCHANGED")")
            ok = ok && changed
            previous = now
        }
        window.orderOut(nil)
        return ok
    }

    private static func render(_ view: some View, size: NSSize, dark: Bool, to url: URL) {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: url) }
        window.orderOut(nil)
        print("wrote \(url.lastPathComponent)")
    }

    private static func sampleRecords() -> [UsageRecord] {
        var list: [UsageRecord] = []
        let cal = Calendar.current
        let pattern = [3, 0, 5, 8, 2, 6, 9, 4, 0, 7, 11, 6, 8, 5]
        for (back, uses) in pattern.reversed().enumerated() {
            guard let day = cal.date(byAdding: .day, value: -back, to: Date()) else { continue }
            for n in 0..<uses {
                let text = String(repeating: "我们下周三之前先出一个初版，", count: 2 + n % 4)
                list.append(UsageRecord(date: day.addingTimeInterval(Double(-n * 600)), kind: n % 5 == 0 ? .refine : .dictation,
                                        audioSeconds: n % 5 == 0 ? 0 : Double(8 + n * 3), text: text,
                                        polish: n % 9 == 4 ? .fallback : .polished, waitSeconds: 0.9 + Double(n % 3) * 0.4, attempts: 1))
            }
        }
        return list
    }
}

private final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
