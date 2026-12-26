import SwiftUI

/// Keep the label outside the form's label/value columns so input starts at the left edge.
struct SettingsField: View {
    enum Kind { case text, secret, certificate }

    let title: String
    @Binding var text: String
    let prompt: String
    let kind: Kind
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, text: Binding<String>, prompt: String, kind: Kind = .text) {
        self.title = title
        _text = text
        self.prompt = prompt
        self.kind = kind
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.callout.weight(.medium))
                .accessibilityHidden(true)
            input
                .labelsHidden()
                .textFieldStyle(.plain)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .focused($focused)
                .accessibilityLabel(Text(title))
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(focused ? Color.accentColor : Color.primary.opacity(0.24),
                                      lineWidth: focused ? 2 : 1)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .onTapGesture { if enabled { focused = true } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
    }

    @ViewBuilder private var input: some View {
        switch kind {
        case .text:
            TextField(title, text: $text, prompt: Text(prompt))
        case .secret:
            SecureField(title, text: $text, prompt: Text(prompt))
        case .certificate:
            TextEditor(text: $text)
                .scrollContentBackground(.hidden)
                .frame(height: 100)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(prompt).foregroundStyle(.secondary).padding(.leading, 5)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .font(.system(.callout, design: .monospaced))
        }
    }
}
