import MurmurCore
import SwiftUI

/// Speak in one language, insert in another. Translation is one more step
/// after polishing, with the model from Polish and a prompt of its own.
struct TranslatePage: View {
    @Bindable private var settings = AppSettings.shared
    @Environment(Navigator.self) private var navigator

    var body: some View {
        @Bindable var nav = navigator
        PageHeader(symbol: "translate", gradient: Brand.translate, title: "Translate",
                   subtitle: "In-place translation for speech and selections, plus a non-destructive Quick Lookup popup for Chinese ⇄ English reading.")

        Picker("", selection: $nav.translateSection) {
            Text("In-Place (\(settings.translateShortcut.display))").tag(Navigator.TranslateSection.inPlace)
            Text("Quick Lookup (\(settings.lookupShortcut.display))").tag(Navigator.TranslateSection.lookup)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 340, alignment: .leading)

        if !settings.polishReady {
            Card {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Brand.amber)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Translation uses the model from Polish").font(.system(size: 13, weight: .medium))
                        Text("Set up its endpoint, key and model there; nothing else is needed.")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    Button("Set Up Polish") { navigator.page = .polish }
                        .buttonStyle(.bordered)
                }
            }
        }

        if navigator.translateSection == .inPlace {
            StageBreadcrumb(current: .translate)

            PageSection(title: "Shortcut") {
                Card { ShortcutRecorder(hotkey: .translate) }
            }

            PageSection(title: "Translate into") {
                Card { LanguageChoice() }
            }

            PageSection(title: "Prompt", trailing: settings.translatePrompt == TranslatePrompt.defaultInstructions ? nil : AnyView(
                Button("Restore Default") {
                    withAnimation(Motion.gentle) { settings.translatePrompt = TranslatePrompt.defaultInstructions }
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
            )) {
                Card(padding: 0) {
                    TextEditor(text: $settings.translatePrompt)
                        .font(.system(size: 12.5))
                        .lineSpacing(2.5)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                        .frame(minHeight: 220, maxHeight: 340)
                }
                Text("\(TranslatePrompt.placeholder) stands for the language above. Murmur also names the language to the model on its own, so translations follow your choice even if the prompt leaves it out.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }

            PageSection(title: "Try it") {
                Card { TryIt(job: .translate) }
            }
        } else {
            PageSection(title: "Shortcut", trailing: AnyView(
                Badge(text: "Non-destructive popup", tint: Color(hex: 0x3DD6C0))
            )) {
                Card { ShortcutRecorder(hotkey: .lookup) }
                Text("Translates Chinese → English and English → Chinese in a floating popup anchored beside your selection, without replacing your text. Words and terms appear in dictionary layout with Youdao pronunciation; sentences translate cleanly.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }

            PageSection(title: "Behavior") {
                Card {
                    SettingRow(title: "Use surrounding context",
                               detail: "Quietly reads ~120 nearby characters when Accessibility exposes them, so technical or domain meanings rank first. Never saved.") {
                        Toggle("", isOn: $settings.lookupUseContext).toggleStyle(.switch).labelsHidden()
                    }
                    RowDivider()
                    SettingRow(title: "Preview popup",
                               detail: "Open Quick Lookup right now to test your model and standalone lookup prompt.") {
                        Button("Open Quick Lookup") { LookupEngine.shared.openScratchpad() }
                            .buttonStyle(.bordered)
                            .disabled(!settings.polishReady)
                    }
                }
            }

            PageSection(title: "Standalone prompt", trailing: settings.lookupPrompt == LookupPrompt.defaultInstructions ? nil : AnyView(
                Button("Restore Default") {
                    withAnimation(Motion.gentle) { settings.lookupPrompt = LookupPrompt.defaultInstructions }
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
            )) {
                Card(padding: 0) {
                    TextEditor(text: $settings.lookupPrompt)
                        .font(.system(size: 12.5))
                        .lineSpacing(2.5)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                        .frame(minHeight: 240, maxHeight: 360)
                }
                Text("Independent from Polish and In-Place Translate. The model uses its own judgment to choose dictionary vs. sentence layout, and Murmur attaches its structured display format automatically.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

/// A listed language, or one typed in: anything the model understands,
/// like "Cantonese" or "formal German".
private struct LanguageChoice: View {
    @Bindable private var settings = AppSettings.shared
    @State private var typing = false

    private static let other = "\u{0}other"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingRow(title: "Language", detail: "What your words go in as, whatever language you speak. Also switchable from the menu bar.") {
                Picker("", selection: choice) {
                    ForEach(TranslationLanguages.all) { l in
                        Text(l.native == l.name ? l.name : "\(l.name) — \(l.native)").tag(l.name)
                    }
                    Divider()
                    Text("Other…").tag(Self.other)
                }
                .labelsHidden()
                .fixedSize()
            }
            if custom {
                PlainField(placeholder: "Any language, e.g. Cantonese or formal German", text: $settings.translateLanguage)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(Motion.smooth, value: custom)
    }

    private var effective: String {
        settings.translateLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var custom: Bool {
        typing || (!effective.isEmpty && TranslationLanguages.entry(effective) == nil)
    }

    private var choice: Binding<String> {
        Binding(
            get: {
                if custom { return Self.other }
                return TranslationLanguages.entry(TranslatePrompt.language(settings.translateLanguage))?.name ?? Self.other
            },
            set: { picked in
                if picked == Self.other {
                    if TranslationLanguages.entry(settings.translateLanguage) != nil {
                        settings.translateLanguage = ""
                    }
                    typing = true
                } else {
                    typing = false
                    settings.translateLanguage = picked
                }
            }
        )
    }
}
