import Foundation

extension AppModel {
    /// A `gitkittie-tasks://new` URL opened in Tasks (GitKittie Mail's Make Task, GKM-033):
    /// starts a new task with its title and description the way ⌘N does — on the board that
    /// is open, in its first open lane; with none open, after asking which board. Nothing is
    /// saved until the person presses Create. Before the app has restored (the URL launched
    /// it) the request waits for `restore()`.
    ///
    /// False, with `errorMessage` set, for a URL that is not such a request.
    @discardableResult
    public func openTaskRequest(_ url: URL) -> Bool {
        guard let request = NewTaskRequest(url: url) else {
            errorMessage = "Tasks can't make a task from that link."
            return false
        }
        if isRestoring {
            requestAwaitingRestore = request
        } else {
            requestNewTask(images: [], request: request)
        }
        return true
    }

    /// `gitkittie-tasks://reviews`: show the Reviews list, the screen the sidebar's (Mac) or home's (iPhone) Reviews
    /// row opens. Before the app has restored (the link launched it) it waits for `restore()`, which would otherwise
    /// reopen the last board over it.
    public func openReviewsList() {
        if isRestoring {
            reviewsAwaitingRestore = true
        } else {
            showReviewsList()
        }
    }

    func showReviewsList() {
        #if os(iOS)
        // The home screen presents the list as a sheet when it sees this.
        wantsReviews = true
        #else
        isShowingAllTasks = false
        isShowingDocs = false
        isShowingAgentUpdates = false
        reviewsFocusBoard = nil
        isShowingReviews = true
        #endif
    }

    /// The request the new-task sheet starts with (or that arrived while it is up), handed
    /// over once.
    public func takeNewTaskRequest() -> NewTaskRequest? {
        defer { newTaskRequest = nil }
        return newTaskRequest
    }
}
