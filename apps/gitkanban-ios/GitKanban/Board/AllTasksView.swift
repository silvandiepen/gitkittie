import GitKanbanKit
import GitKittieKit
import SwiftUI

/// All Tasks on the iPhone: Home (what needs you) or every board's tasks, narrowed by the filter
/// sheet. The filter lives in `AllTasksFilterState` (TasksUI) and survives a relaunch.
struct AllTasksView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var startSearching = false
    @State private var isSearching = false
    @State private var showFilter = false
    @AppStorage("tasks.allTasks.mode") private var mode = "home"
    private let state = AllTasksFilterState.shared

    private var query: Binding<String> {
        Binding(get: { state.filter.query }, set: { text in state.change { $0.query = text } })
    }

    var body: some View {
        AllTasksContent(mode: mode, forceList: startSearching, willOpen: { dismiss() })
            .background(Theme.window)
            .navigationTitle(mode == "home" && !startSearching ? "Home" : "All Tasks")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: query, isPresented: $isSearching, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search tasks")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Picker("View", selection: $mode) {
                        Text("Home").tag("home")
                        Text("By Board").tag("boards")
                    }
                    .pickerStyle(.segmented).frame(width: 170)
                    .accessibilityIdentifier("homeModePicker")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { showFilter = true } label: { Label("Filters…", systemImage: "line.3.horizontal.decrease.circle") }
                        if !state.saved.isEmpty {
                            Section("Smart Lists") {
                                ForEach(state.saved) { saved in
                                    Button { state.apply(saved); mode = "boards" } label: {
                                        Label(saved.name, systemImage: state.activeSaved?.id == saved.id ? "checkmark" : "line.3.horizontal.decrease")
                                    }
                                }
                            }
                            Menu("Delete Smart List") {
                                ForEach(state.saved) { saved in Button(saved.name, role: .destructive) { state.delete(saved.id) } }
                            }
                        }
                        if state.filter.isNarrowed { Button("Clear Filters") { state.change { $0 = $0.cleared() } } }
                    } label: {
                        Image(systemName: state.filter.isNarrowed ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("Filters and smart lists")
                    .accessibilityIdentifier("allTasksMenu")
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $showFilter) { TaskFilterSheet(state: state).environment(model) }
            .refreshable { await model.loadAllTasks() }
            .task(id: mode) {
                if startSearching { isSearching = true }
                if mode != "home" || startSearching { await model.loadAllTasks() }
            }
    }
}
