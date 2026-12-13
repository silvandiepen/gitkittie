import GitKanbanKit
import GitKittieKit
import SwiftUI

/// All Tasks: Home (what needs you) or every board's tasks, narrowed by the filter bar. The filter
/// lives in `AllTasksFilterState` (TasksUI), so the smart lists in the sidebar and this screen share it.
struct AllTasksScreen: View {
    @Environment(AppModel.self) private var model
    private let state = AllTasksFilterState.shared
    /// Home (what needs you) or the filtered list of every board's tasks.
    @AppStorage("tasks.allTasks.mode") private var mode = "home"

    private var query: Binding<String> {
        Binding(get: { state.filter.query }, set: { text in state.change { $0.query = text } })
    }

    var body: some View {
        AllTasksContent(mode: mode)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.window)
            .navigationTitle("All Tasks")
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("View", selection: $mode) {
                        Text("Home").tag("home")
                        Text("By Board").tag("boards")
                    }
                    .pickerStyle(.segmented).frame(width: 190)
                    .accessibilityIdentifier("homeModePicker")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await model.loadAllTasks() } } label: {
                        if model.isLoadingAllTasks { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                    }
                    .help("Read every board again")
                    .disabled(model.isLoadingAllTasks)
                }
            }
            .searchable(text: query, placement: .toolbar, prompt: "Search tasks")
            .task(id: mode) { if mode != "home" { await model.loadAllTasks() } }
    }
}
