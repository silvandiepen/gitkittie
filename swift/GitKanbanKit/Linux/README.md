# `tasks` on Linux

The same `tasks` command agents use on a Mac, for a Linux server (GITKITTIE-195). There is no
Tasks app on Linux, so the tool signs in to GitHub itself and runs the agent tools in its own
process (`AppModel+Headless.swift`, `Sources/TasksCLI/main.swift`).

    tasks setup --repo silvandiepen/tasks   # token from `gh auth token`, GH_TOKEN or GITHUB_TOKEN
    tasks boards                            # every command works as on the Mac
    tasks mcp                               # the tools over stdio, for Claude Code and Codex

Setup keeps the sign-in in `~/.config/git-pont/` and the boards in `~/.local/share/gitkittie-tasks/`,
both readable by the user only.

Wire an agent to it:

    claude mcp add --scope user tasks -- /usr/local/bin/tasks mcp
    # ~/.codex/config.toml
    [mcp_servers.tasks]
    command = "/usr/local/bin/tasks"
    args = ["mcp"]

Build with `build.sh <git-pont checkout>` (Docker). On Linux, images are attached as they are
(no resizing or drawn annotations: there is no Image I/O), there are no notifications, and a
folder server's live change stream is off.
