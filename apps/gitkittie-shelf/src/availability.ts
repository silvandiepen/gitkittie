import type { DevicePlatform, Platform } from "./types.js";

/**
 * What a signed-in device can do with a build, relative to the platform it is viewed on:
 * - `primary`: native here (Install on an iPhone or iPad, Download on a Mac), or the viewer is unknown.
 * - `secondary`: not for this device but installable elsewhere (an iOS build on a Mac: QR for a phone, or the .ipa).
 * - `unavailable`: cannot be installed from this device and there is nothing to offer (a Mac build on an iPhone).
 */
export type Availability = "primary" | "secondary" | "unavailable";

export function availability(viewer: DevicePlatform | null, build: Platform): Availability {
  if (viewer === null || viewer === "other") return "primary";
  if (viewer === build) return "primary";
  return viewer === "macos" ? "secondary" : "unavailable";
}
