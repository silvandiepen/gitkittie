# Architecture proposal

## Host and client responsibilities

The host owns its sessions. A macOS session browser holds host configuration, selection and cached summaries. It uses the same project-scoped operations for local and remote hosts. SSH carries inventory, control and terminal attachment over the LAN or Tailscale. Verify the host key and use the configured user identity. Pairing a device records its address and trusted identity. A user-owned VPS is sufficient for Linux work. No GitKittie-hosted relay is required.

Use tmux as the first persistence backend. A host-side helper inventories accessible tmux servers, windows, panes and clients, snapshots on connect, and follows changes or refreshes at a bounded interval. Allow explicitly configured sockets for sessions outside the user's default tmux server. Use stable host and backend identifiers for actions. Names and titles are display metadata and may change or collide. Revalidate identity and generation before any input transfer or restart, especially after a backend restart.

An optional macOS adapter runs in the logged-in user's iTerm2 context with scripting permission. It inventories native sessions independently of tmux and reports supported operations. Deduplicate an iTerm2 view of a tmux pane when the association is known. A process listing alone cannot reconstruct terminal state or establish a right to input. A plain Linux shell must already be hosted by a supported backend to attach to it.

## Control and recovery

Track host reachability, process lifecycle, controller, and agent-reported activity independently. A managed host serializes takeover and restart for a specific session generation. Issue a controller lease to a participating client, reject stale input, and let another client explicitly reclaim control after disconnect. External tmux clients and the physical Mac keyboard can accept input outside this mechanism. Advertise exclusive control only for adapters that can enforce it.

Prefer a graceful stop on restart. If it times out, show the still-running attempt and let the user choose whether to force termination. A restart targets the selected pane or native session and proceeds after exit is observed. Persist the attempt identifier and launch outcome. Retrying an interrupted request first reconciles the host state. A lost acknowledgement must never start a second agent. Keep tokens, environment secrets and terminal transcripts out of synced metadata.

## Agent jobs

Expose a narrow CLI over the same host operations as the UI. A submission carries a request ID, parent session ID, destination host, project, job type, revision or snapshot ID, and an approved launch profile. Return a durable job ID. Support inspect, wait, and cancel. Report queued, running, succeeded, failed, or cancelled, along with exit status, artifact or patch references, and the host session ID. A parent can recover the result by job ID after reconnect. Record parent and child links on both sides.

Configure authorization on the target host per project, identity, and job profile. Agent jobs receive a dedicated workspace and the credentials needed for that job. Keep general SSH credentials and deployment keys outside the job. A child receives no onward delegation by default. Reserve interactive takeover and destructive restarts for identities explicitly granted those actions.

Prepare a clean checkout at the requested commit and verify its identity before starting. For unpublished work, transfer an explicit, reviewable patch or snapshot including selected untracked files, record its digest, and apply it to the matching base. If source material or required tools are unavailable, return a preparation error. Route macOS SDK jobs to Macs and Linux-compatible web jobs to the VPS. Product operations involving a git hosting provider go through GitPont per repository policy. Return edits as a patch or commit for review and keep concurrent jobs in separate worktrees.
