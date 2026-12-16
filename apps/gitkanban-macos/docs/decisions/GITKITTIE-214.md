# TASKS-41: the waiting-reviews count and `gitkittie-tasks://reviews` for GitKittie Terminal

GitKittie Terminal lists "Reviews" under "Needs you" (GITKITTIE-214). Clicking it opens Tasks on the Reviews list.

## The link

`gitkittie-tasks://reviews` shows the Reviews list: on the Mac the sidebar's Reviews screen (`isShowingReviews`, as the
command bar's "Open Reviews" does); on iOS the sheet the home screen's Reviews row opens (`wantsReviews`). The Mac
delegate's `application(_:open:)` and iOS's `onOpenURL` both call `AppModel.openURL`, the path `gitkittie-tasks://new`
takes. On a cold launch the link waits for `restore()` (`reviewsAwaitingRestore`), which reopens the last board and
would otherwise replace the list. Tests: `TaskRequestTests`.

## The count

The number is `pendingReviewTotal`: items, questions and checks waiting in requests for you or for everyone. It is the
number on the Reviews row and in the Reviews screen. It is published whenever `reviewInbox` changes, after the inbox has
been looked at once (an empty list at launch is "not known yet", not "nothing"). The file is
`reviews-waiting.json`, `{"count": 3, "updated_at": 1766000000}`: the number and a time, nothing about boards, cards or
people. The count is as old as Tasks' last look at its boards; when Tasks is not running the file keeps its last value,
and `updated_at` says how old that is.

## Where it lives

- **Mac.** Tasks is sandboxed; Terminal's Mac app is not. Both get the App Group
  `38MGF83L2L.app.hakobs.gitkittie.shared` (team-prefixed, which macOS accepts without a provisioning profile). Tasks
  writes into the group's folder through `containerURL(forSecurityApplicationGroupIdentifier:)`; Terminal reads the same
  folder. Terminal being unsandboxed it could read the folder by path alone, but with the entitlement macOS treats it as
  a member and does not ask the person for access to another app's data. One shared group, no other channel.
- **iOS.** The group `group.app.hakobs.gitkittie.shared` is added to Tasks iOS. An App Group on iOS must be in the
  app's provisioning profile; a signed device build with automatic signing (`-allowProvisioningUpdates`, team
  38MGF83L2L) succeeded and the built app carries both its own group and the shared one. Terminal iOS cannot join yet:
  its own device build fails on the profile's groups with or without the new one (see Terminal's `docs/Decisions.md`),
  so on iOS Terminal's Reviews entry shows without a count until that is fixed. The link works.

## Not done

A push of the count while Tasks is closed (it would need the network or a background task). Terminal shows the last
published value.
