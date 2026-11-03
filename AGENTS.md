# Repository guidance

This repository packages the `flutter-ui-automation` skill, independent Windows capture
tools, and a Flutter verification fixture. Keep the fixture under
`examples/capture_lab/`; do not turn the repository root into a Flutter project.

For Flutter GUI checks, read `SKILL.md` and prefer application-internal controls
and scoped capture. Do not default to Computer Use, global input, or foreground
activation. A prerequisite that cannot be obtained must be reported rather than
bypassed with desktop control. Respect the user's existing launch/build/capture
authorization.

Native tools must be compiled, never bypassed. If WGC or another native tool is
not compiled, it gets compiled, and the tool does not switch approach silently.
A failed build ends that capture with `native_tool_build_failed`; no other
backend or channel stands in, and a skipped channel is not success. Do not write
a hand-made capture in place of the tool, and check the tool's own lookup paths
before calling a native tool missing.

On Windows, start the workspace app with `automation_session` action `launch`. Do
not run `flutter run` or the executable yourself; that is how windows reach the
foreground. If the user reports a window coming to the foreground, or a launch
returns `foregroundTaken: true`, tell the user and report it as a bug in this tool,
with the launch result and the app runner's show call. Do not create test projects,
try other launch methods or keep relaunching to investigate.

Verify the app in the user's agent workspace. Do not go looking for other apps on
the machine to test with; if the workspace has no Flutter app, report that. The
fixture exists only for this tool's own validation.

Keep normal app behavior separate from the test binding. Preserve actual Windows
foreground observations and last platform events; simulated foreground status
must remain explicit and reversible. Do not commit generated build artifacts,
recordings, transient session URLs or lock files.

Background operation is a non-interference constraint on automation, not a ban
on user inspection. Windows foreground/focus changes and activation counts are
observations, not automatic capture failures or evidence of who activated the
window. Keep them in reports. When a background-only check loses its required
conditions, report it as not assessed without invalidating unrelated captures.

Android sessions require an explicit device ID and fixture instance identity.
Preserve real mobile lifecycle/focus and leave Windows simulation in its adapter.
Keep app content and system capture evidence separate, and do not label Android
screenrecord output as a lossless display master. Mobile runtime acceptance
requires authorized device execution and inspection of the retained artifacts.
