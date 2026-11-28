---
id: TASKS-22
section: "§ 22"
title: "Quick Create and the Add button: images, a loader, dictation, suggestions you accept (GITKITTIE-140 … 143, 150, 152, 154)"
date: 2026-11-28
status: accepted
---

# § 22. Quick Create and the Add button (GITKITTIE-140, 141, 142, 143, 150, 152, 154)

**Context.** Quick Create (text → tickets) and the new-task form's Enhance both call the same
model path: `AppModel.generateTicketsFromInput` (the configured cloud provider through git-pont's
AI client, else Apple's on-device model; `ImageTaskDrafter.provider`). Images were already read for
the new-task sheet, the share sheet and board drops (PRs #47, #49, #75) by `ImageTaskDrafter`:
Vision reads the text out of each image, the on-device model (text only) gets that plus labels, and
a cloud provider is sent the image itself.

**Decisions.**

- **Quick Create takes images (143)** and reads them the way a new task does: the prompt is built
  once (`ImageTaskDrafter.prompt`) and asks for one ticket (new task) or as many as the input calls
  for (Quick Create, `ImageTaskDrafter.generate`). The images are attached to every task Quick Create
  writes (`createFromGeneratedTicket(_:in:images:)`, the same files as a task made from images). A
  screenshot behind three tickets is stored three times; that costs repo size but keeps each task
  self-contained, and an image shared between cards has no place in the board format.
- **"Create All" has a loader (141):** `AppModel.isCreatingGeneratedTickets` is true while the tickets
  are written; the toolbar shows a progress view instead of the button, the sheet cannot be dismissed
  and a second call does nothing (no doubled tasks).
- **Add button (142, 150):** both Add buttons offer *New Task* and *Quick Create with AI*
  (`swift/TasksUI/AddTaskMenu.swift`, one set of items for both apps). The toolbar/header "+" keeps
  tap = New Task and gets the choice on touch and hold (right-click on the Mac); the "Add task" row at
  the bottom of a lane is a menu, because a tap there should show the choice (card 150). Quick Create
  opens on the lane it was asked from (`openQuickCreate(in:)`).
- **Dictation (140):** the system's dictation already works in every field (the keyboard's mic on
  iPhone, Edit > Start Dictation on the Mac). On top of that a mic button (`SpeechDictation`,
  `DictationButton`) sits next to the title, the description and Quick Create's text. It uses
  `SFSpeechRecognizer`, on the device when the language supports it, and adds the words after what is
  typed. It asks for Speech Recognition and Microphone on first use; the strings are in both
  `project.yml` files, plus the Mac sandbox's `audio-input` entitlement. Voice does not create tasks
  by itself: speak into Quick Create, then Generate and Create All.
- **Suggestions are only written when accepted (152).** The Enhance result and the draft made from
  images are proposals (`DraftSuggestionSet`): title, description, priority and type each appear under
  *Suggestions* with Accept and Reject, and the form's fields are untouched until Accept. An accepted
  description is added under what the user wrote, never over it. The first mark's comment (used as a
  title when no model is available) is offered the same way. **Split** (new task sheet) asks the
  model for separate tasks from the text and images; each is a suggestion whose Accept creates that
  task in the chosen lane. The share sheet still writes its draft into its form (it has no room for a
  suggestion list and a card is made from it directly); that is a known gap.

- **A suggested ticket opens in full (154):** the Quick Create rows no longer cut the description
  at three lines, and tapping a row opens `GeneratedTicketEditor` (title, description, priority, type,
  epic) whose Save replaces that suggestion (`AppModel.updateGeneratedTicket`); what is created is the edit.

**Rationale.** One drafting path and one set of menu items for both apps keeps iPhone and Mac saying
the same thing; the suggestion set is a plain value type so "nothing is written until accepted" is
unit-tested (`DraftSuggestionTests`) rather than promised.

**Status.** Accepted. Dictation itself (permissions, recognition) needs a device or a Mac with a
microphone to verify; the join of dictated text is unit-tested (`DictationTextTests`).
