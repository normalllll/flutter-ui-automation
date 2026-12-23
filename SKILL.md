---
name: flutter-ui-automation
description: Test and visually inspect Flutter UI on Windows, Android, Linux X11, macOS and iOS Simulator using application-internal controls and scoped capture, without taking over host desktop input. Check backend permissions and validation limits before claiming native presentation acceptance.
---

# Flutter UI Automation

Control Flutter through its test/Driver connection. Capture Flutter content and
system-presented pixels as separate channels. Inspect actual images before
claiming visual acceptance.

Use the resident Dart MCP for new runs. Read [references/mcp.md](references/mcp.md)
for one-time compilation, MCP registration, the persistent CLI and session
ownership. It embeds the official Flutter/Dart MCP in the same process and
requires no Python. Keep the app session alive while editing source; use hot
reload/restart and continue with affected checks. Native/SDK changes still need
rebuilds. Do not launch a new controller or app for each screenshot.

## Prepare the service

Do this before the first check, and again after updating this skill:

1. **Build it if it is missing.** When `tools/automation/build/automation.exe`
   (`automation` on Linux/macOS) does not exist, run
   `tools/automation/build.ps1 -FlutterRoot FLUTTER_SDK` on Windows, or
   `bash tools/automation/build.sh linux|macos|ios` on the target host. It needs
   an installed Flutter SDK and may download packages. Nothing builds the service
   for you; only the native capture helpers build themselves.
2. **Rebuild it if it is out of date.** Check `build.state` from
   `automation_environment`: `stale` or `unstamped` means rebuild with the same
   script and restart the service. No `build` field means the service predates this
   check, so rebuild it too. On Windows a running executable cannot be replaced. If
   other sessions use it, ask the user to close them; do not kill processes.
3. **Without the MCP tools, use the CLI.** Run `automation serve` once in the
   background and send requests with `automation call`; see
   [sessions, recovery and CLI](references/mcp.md#sessions-recovery-and-cli).
   Do not fall back to desktop control or another capture method.
4. **Ask before changing the user's MCP configuration.** Registering the service
   makes its tools available in later sessions, usually after a client restart.

If a build fails, report its output instead of working around it.

## Hard rules

- **Native tools are compiled, never bypassed.** If WGC or another native tool is
  not compiled, it gets compiled, and the tool does not switch approach silently.
  A failed build ends that capture with `native_tool_build_failed`; no other
  backend or channel stands in. Do not write a hand-made capture in place of the
  tool, and check the tool's own lookup paths before calling a native tool missing.
- **Verify the app in the user's agent workspace.** Do not go looking for other
  apps on the machine to test with. If the workspace has no Flutter app, report
  that. The fixture exists only for this tool's own validation.
- **On Windows, `automation_session` action `launch` is the only way to start the
  workspace app.** Do not run `flutter run` or the executable yourself; that is how
  windows reach the foreground. No check or trial launch comes first. Hot reload
  and restart work on a launched session.
- **A window reaching the foreground is a bug report, not an experiment.** If the
  user reports one, or a launch returns `foregroundTaken: true`, tell the user and
  report a bug in this tool with the launch result (`lockTaken`, `foregroundTaken`,
  `foregroundRestored`, `userInputDuringLaunch`, `userInputBeforeForegroundMs`,
  `belowForeground`, `windowFoundMs`) and the app runner's show call. Do not create
  test projects, try other launch methods or keep relaunching to investigate.
  `foregroundTaken` stays an observation and does not fail captures.
- **Choose where output goes, then clean it up.** Pass `output`, an absolute
  directory, to `automation_build` and to session `start`, `attach` and `launch`.
  Follow the user's or project's convention for temporary files; without one, pick
  a location in or beside the project that Git ignores, and say where it is.
  Do not put another project's files, copies or scratch work in this skill's
  directory. When the work is done and you have confirmed the files are no longer
  needed, delete the ones you created. See
  [output and cleanup](references/mcp.md#output-and-cleanup).

## Select the platform

- **Windows:** read [references/windows.md](references/windows.md), then
  [references/usage.md](references/usage.md) for independent capture commands, native tool
  setup and integrations. WGC/PrintWindow, HWND/PID checks, non-activation,
  placement, and background foreground simulation belong to Windows only.
- **Android:** read [references/android.md](references/android.md) for mandatory
  device selection, owned/attached sessions, ADB capture and mobile acceptance.
  The Android binding preserves real lifecycle and focus.
- **Linux:** read [references/linux.md](references/linux.md). Native capture is
  X11-only; use a dedicated virtual display for unattended checks. WSLg evidence
  is distinct from a physical Linux desktop or Wayland compositor.
- **macOS / iOS Simulator:** read [references/apple.md](references/apple.md).
  Build and execute on a Mac. macOS independent capture needs Screen Recording
  permission; iOS requires an explicit booted Simulator UDID. No physical iOS
  device backend is implemented.
- **Remote hosts:** read [references/remote.md](references/remote.md). Run the same
  MCP on the target host through SSH stdio; keep paths and artifacts host-scoped.

Resolve this skill's own scripts and references from its directory; output paths
belong to the project under test. The working fixture stays under
`examples/capture_lab/`; it is not a universal protocol for arbitrary release apps.

## Shared workflow

1. Identify project, target platform, device/app instance and requested checks.
   Reuse existing Dart/Flutter MCP or Driver integration. A missing test extension
   is a prerequisite failure; a native capture backend that is not compiled gets
   compiled. Never substitute global desktop input or silently switch devices. Preserve the user's build/launch/capture
   permissions; installing a skill does not authorize a GUI run.
2. Inspect the actual widget/render tree. Use observed keys, text or semantic
   labels, and invoke Flutter's pointer/text-handling path rather than changing
   business state. Keep extensions and simulation in dedicated test entrypoints;
   preserve normal `lib/main.dart`.
3. Wait for the requested target and content. Continuous animations can prevent
   global idle; use bounded target waits or unsynchronized Driver operations.
   The fixture reports `settled`, `settleMs` and pending transient callbacks.
   `settled: false` is not proof of a stable screenshot.
4. Choose the image source deliberately:
   - App screenshots cover Flutter's Navigator, dialogs and overlays, excluding
     native keyboards, system windows and separately composited platform views.
   - Windows window or Android device capture observes system presentation. Match
     an exact per-request visual token in captured pixels when a hook exists;
     `endOfFrame` and API success alone do not establish fresh native presentation.
     Without a token, report `presentationVerified: false` and inspect content.
   - Record bounded intervals, finalize the encoder, decode the resulting video,
     check duration/pacing and changes in the relevant region. Exclude unrelated
     clocks and status markers when testing animation.
5. Inspect original PNGs and videos for the requested screen, text, clipping,
   overlays and rendering errors. Report behavior, app pixels, system pixels and
   real lifecycle evidence separately. Preserve physical-resolution source PNGs
   and any true lossless masters. Android's original screenrecord video is lossy;
   converting it to a lossless codec does not recover original display pixels.
   On Windows, the user may bring the target forward to inspect it. Keep real
   foreground/focus observations, activation counts and recording samples, but
   never reject captures solely because they are nonzero. Those observations
   do not identify who activated the window. Automation must still avoid raising
   or focusing it. Mark background-only checks not assessed when their required
   uninterrupted background interval was not established; restore the latest
   actual platform state, including a focused window.
6. Restore test modes and stop only sessions started for this work, unless the
   user asked to keep them. Retain diagnostic artifacts and failed attempts while
   the work or an open failure still relies on them, then delete what you created
   once you have confirmed it is no longer needed.
   Required missing capabilities fail acceptance; optional unsupported native UI
   actions remain explicit rather than being counted as tested.

## Implementation boundaries

Retry only the actually failed capture/channel. Retain successful images and
failed-attempt diagnostics; user inspection or one stale frame does not fail an
unrelated batch. Inspect per-item results as well as job completion. Run the
offline fixture verifier only on that fixture. For real networked apps, use
bounded task-relevant navigation and avoid repeated refresh or network stress
unless specifically requested.

- `tools/automation/`: resident Dart MCP, embedded official server, shared Driver
  connection, scoped capture/media, jobs and CLI broker. Current execution path;
  `build.ps1`/`build.sh` compile it and subsequent calls reuse the service.
- `references/mcp.md`: current API, editing loop, retries and ownership rules.

Python remains only for developer repository checks and the independent Windows
window-capture tool. The resident workflow never needs Python:

- `scripts/check_repository.py`: candidate source, metadata and Markdown links.
- `scripts/window_capture.py`, `scripts/media.py`, `tools/window_capture/`:
  standalone HWND/PID capture and verified native lossless media.
- `scripts/test_window_capture.py`: standalone wrapper regressions.
- `tools/automation/test/`: session/device identity, capture failure isolation,
  foreground policy, interruption and real FFmpeg media regressions for MCP.

Current Windows/Android measurements are in
[docs/mcp-validation.md](docs/mcp-validation.md), with scope and historical
boundaries in [docs/validation-status.md](docs/validation-status.md).
Do not treat fixture evidence as verification of another application.
