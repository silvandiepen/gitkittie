import GitKanbanKit
import GitKittieKit
import SwiftUI

/// The two ways to add a task, the same on the iPhone and the Mac (GITKITTIE-142, GITKITTIE-150):
/// New Task (the form) and Quick Create (say what is needed, in words or pictures, and AI
/// makes the tasks). Put inside a `Menu` or `contextMenu` next to any add button.
struct AddTaskMenuItems: View {
    @Environment(AppModel.self) private var model
    let lane: Lane

    var body: some View {
        Button { model.newTaskLane = lane } label: {
            Label("New Task", systemImage: "square.and.pencil")
        }
        .accessibilityIdentifier("addMenuNewTask")
        Button { model.openQuickCreate(in: lane) } label: {
            Label("Quick Create with AI", systemImage: "sparkles")
        }
        .accessibilityIdentifier("addMenuQuickCreate")
    }
}
