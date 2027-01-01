import SwiftUI

// Preferences follow view order, including conditional fields and dynamic rows.
struct DialogTabStops: PreferenceKey, EnvironmentKey {
    struct Stop: Equatable {
        let id: UUID
        let focus: () -> Void

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    static var defaultValue: [Stop] { [] }
    static func reduce(value: inout [Stop], nextValue: () -> [Stop]) {
        value.append(contentsOf: nextValue())
    }
}

private extension EnvironmentValues {
    var dialogTabStops: [DialogTabStops.Stop] {
        get { self[DialogTabStops.self] }
        set { self[DialogTabStops.self] = newValue }
    }
}

private struct DialogTabStop<Value: Hashable>: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dialogTabStops) private var stops
    @ViewState private var id = UUID()
    let binding: FocusState<Value>.Binding
    let value: Value

    func body(content: Content) -> some View {
        content.focused(binding, equals: value)
            .preference(key: DialogTabStops.self, value: enabled ? [
                .init(id: id) { [binding, value] in binding.wrappedValue = value }
            ] : [])
            // The key event identifies the current stop even after a mouse click.
            .onKeyPress(keys: [.tab]) { key in
                guard key.modifiers.isEmpty || key.modifiers == .shift,
                      let current = stops.firstIndex(where: { $0.id == id }) else { return .ignored }
                let step = key.modifiers == .shift ? -1 : 1
                stops[(current + step + stops.count) % stops.count].focus()
                return .handled
            }
    }
}

private struct LocalTabStop: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.dialogTabStop($focused)
    }
}

private struct DialogTabOrder: ViewModifier {
    @ViewState private var stops: [DialogTabStops.Stop] = []

    func body(content: Content) -> some View {
        content
            .environment(\.dialogTabStops, stops)
            .onPreferenceChange(DialogTabStops.self) { stops = $0 }
            .transformPreference(DialogTabStops.self) { $0.removeAll() }
    }
}

extension View {
    func dialogTabStop() -> some View { modifier(LocalTabStop()) }

    func dialogTabStop(_ binding: FocusState<Bool>.Binding) -> some View {
        modifier(DialogTabStop(binding: binding, value: true))
    }

    func dialogTabStop<Value: Hashable>(_ binding: FocusState<Value?>.Binding, equals value: Value) -> some View {
        modifier(DialogTabStop(binding: binding, value: value))
    }

    func dialogTabOrder() -> some View { modifier(DialogTabOrder()) }
}
