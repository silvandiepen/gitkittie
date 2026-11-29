import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("..", import.meta.url));
const files = execFileSync("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "swift", "apps"], {
  cwd: root,
  encoding: "utf8",
}).split("\0");

const providerCall = /\b(?:api\.github\.com|uploads\.github\.com|[\w-]+\.githubusercontent\.com|api\.bitbucket\.org|application\/vnd\.github|x-github-api-version)\b|\b(?:api\/v[134]|login\/(?:device\/code|oauth\/access_token))\b|["/]user\/repos\b|\/repos\/|\.(?:appendingPathComponent|appending)\("(?:repos|graphql)"\)/i;

// Bud's legacy pull request service is still in use while its GitPont review API is pending.
// Count each existing line so new calls in the service also fail the check.
const legacyFile = "swift/GitKittieKit/Sources/GitKittieKit/GitHubPullRequestService.swift";
const legacyLines = new Map([
  ['apiBaseURL: URL = URL(string: "https://api.github.com")!,', 1],
  ['.appendingPathComponent("repos")', 9],
  ['request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")', 3],
  ['request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")', 3],
]);

for (const file of new Set(files)) {
  if (!file.endsWith(".swift") || /(?:^|\/)\w*Tests\//i.test(file)) continue;
  let source;
  try {
    source = readFileSync(join(root, file), "utf8");
  } catch (error) {
    if (error.code === "ENOENT") continue; // Tracked file deleted in the working tree.
    throw error;
  }
  for (const [index, line] of source.split("\n").entries()) {
    const code = line.trim();
    if (code.startsWith("//") || !providerCall.test(code)) continue;

    if (file === legacyFile && legacyLines.get(code) > 0) {
      legacyLines.set(code, legacyLines.get(code) - 1);
      continue;
    }
    console.error(`${file}:${index + 1}: use GitPont for git-host requests`);
    process.exitCode = 1;
  }
}
