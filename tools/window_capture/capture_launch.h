// Starts an app behind the user's windows without letting it take the foreground.
// Acts from outside the process only: no injection, no in-context hook and no
// system setting. SetForegroundWindow is called only to give the foreground back
// to the user's own previous window, never on the app's. A user who brings the
// app forward keeps it. Never calls SystemParametersInfo. Calls that act on the
// app's window are asynchronous, so a hung app cannot hold the lock past its bound.
#pragma once
#include <windows.h>
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <string>
#include <system_error>
#include <vector>

namespace launch {

constexpr wchar_t kStockClass[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr auto kSettle = std::chrono::milliseconds(1500);
constexpr auto kAfterUnlock = std::chrono::milliseconds(500);
constexpr auto kLockRetry = std::chrono::milliseconds(100);
constexpr auto kBackstopPoll = std::chrono::milliseconds(50);
constexpr int kMaxPlacements = 16;
constexpr int kMaxRestores = 5;
constexpr auto kRestoreRetry = std::chrono::milliseconds(100);
constexpr DWORD kUserCausedInputMs = 300;
constexpr wchar_t kTaskbarClass[] = L"Shell_TrayWnd";
constexpr wchar_t kSecondaryTaskbarClass[] = L"Shell_SecondaryTrayWnd";

using LaunchClock = std::chrono::steady_clock;

// CommandLineToArgvW quoting, so an argument reaches the app unchanged.
inline std::wstring QuoteArgument(const std::wstring& value) {
  if (!value.empty() && value.find_first_of(L" \t\n\v\"") == std::wstring::npos) return value;
  std::wstring out = L"\"";
  size_t backslashes = 0;
  for (const wchar_t c : value) {
    if (c == L'\\') { ++backslashes; continue; }
    out.append(c == L'"' ? backslashes * 2 + 1 : backslashes, L'\\');
    backslashes = 0;
    out.push_back(c);
  }
  out.append(backslashes * 2, L'\\');
  out.push_back(L'"');
  return out;
}

struct Request {
  std::wstring executable;
  std::vector<std::wstring> arguments;
  int window_timeout_seconds = 60;
};

// window_capture --launch EXE [--window-timeout-seconds N] [-- ARGS...]
inline Request ParseRequest(int argc, wchar_t** argv) {
  if (argc < 3) throw std::runtime_error("--launch requires an executable path");
  Request request;
  request.executable = argv[2];
  int i = 3;
  for (; i < argc; ++i) {
    const std::wstring arg = argv[i];
    if (arg == L"--") { ++i; break; }
    if (arg == L"--window-timeout-seconds" && i + 1 < argc) {
      request.window_timeout_seconds = std::stoi(argv[++i]);
      continue;
    }
    throw std::runtime_error("--launch accepts only --window-timeout-seconds; pass app arguments after --");
  }
  for (; i < argc; ++i) request.arguments.emplace_back(argv[i]);
  if (request.window_timeout_seconds < 1 || request.window_timeout_seconds > 300) {
    throw std::runtime_error("--window-timeout-seconds must be 1..300");
  }
  const std::filesystem::path path(request.executable);
  if (!path.is_absolute()) throw std::runtime_error("--launch requires an absolute executable path");
  std::error_code error;
  if (!std::filesystem::is_regular_file(path, error)) throw std::runtime_error("--launch executable does not exist");
  return request;
}

class Launch {
 public:
  explicit Launch(const Request& request) : request_(request) {}
  ~Launch() {
    Unlock();
    for (const HWINEVENTHOOK hook : hooks_) UnhookWinEvent(hook);
    current_ = nullptr;
    if (thread_) CloseHandle(thread_);
    if (process_) CloseHandle(process_);
  }

  int Run() {
    started_ = LaunchClock::now();
    start_tick_ = GetTickCount();
    before_ = GetForegroundWindow();
    last_other_ = before_;
    foreground_before_ = reinterpret_cast<intptr_t>(before_);
    // Discards press bits left over from before this launch.
    SampleInput();
    button_seen_ = alt_seen_ = false;
    TryLock(true);
    if (!Start()) return Emit(1);
    // Before the child runs: whoever reads this can clean up if this helper dies.
    {
      std::ostringstream started;
      started << "\n{\"windowCaptureLaunchStarted\":1,\"pid\":" << process_id_ << ",\"created\":" << created_ << "}\n";
      WriteOut(started.str());
    }
    // The child is still suspended, so the hooks cannot miss its first window.
    current_ = this;
    const HWINEVENTHOOK objects = SetWinEventHook(EVENT_OBJECT_CREATE, EVENT_OBJECT_SHOW, nullptr, OnEvent, process_id_, 0, WINEVENT_OUTOFCONTEXT);
    // Not filtered by process: it also tracks the user's own last window.
    const HWINEVENTHOOK foreground = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, nullptr, OnEvent, 0, 0, WINEVENT_OUTOFCONTEXT);
    hook_installed_ = objects != nullptr && foreground != nullptr;
    if (objects) hooks_.push_back(objects);
    if (foreground) hooks_.push_back(foreground);
    ResumeThread(thread_);
    CloseHandle(thread_);
    thread_ = nullptr;
    const auto deadline = started_ + std::chrono::seconds(request_.window_timeout_seconds);
    std::optional<LaunchClock::time_point> settled, finish;
    auto last_poll = started_, last_lock = started_;
    while (true) {
      const DWORD wait = MsgWaitForMultipleObjects(1, &process_, FALSE, 15, QS_ALLINPUT);
      MSG message{};
      while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
      }
      const auto now = LaunchClock::now();
      SampleInput();
      NoteForeground();
      if (wait == WAIT_OBJECT_0) {
        GetExitCodeProcess(process_, &child_exit_code_);
        child_exited_ = true;
        break;
      }
      if (now - last_poll >= kBackstopPoll) {  // Only for a missed event.
        last_poll = now;
        Evaluate(false);
      }
      // A user action cancels the lock without notice, so keep re-asserting it.
      if (!finish && now - last_lock >= kLockRetry) {
        last_lock = now;
        TryLock(true);
      }
      // Placed, or nothing more can be done: the user took it, or give-back ran out.
      if (target_ && !settled && (placed_ || user_cause_ || restore_attempts_ >= kMaxRestores)) settled = now + kSettle;
      if (settled && !finish && now >= *settled) {
        final_lock_confirmed_ = last_lock_ok_;
        Unlock();
        lock_released_ = true;
        finish = now + kAfterUnlock;
      }
      if (finish && now >= *finish) break;
      if (!settled && now >= deadline) {
        timed_out_ = !target_;
        break;
      }
    }
    if (!finish) final_lock_confirmed_ = last_lock_ok_;
    Unlock();
    lock_released_ = true;
    for (const HWINEVENTHOOK hook : hooks_) UnhookWinEvent(hook);
    hooks_.clear();
    current_ = nullptr;
    return Emit(child_exited_ ? 4 : timed_out_ ? 3 : 0);
  }

 private:
  bool Start() {
    std::wstring command = QuoteArgument(request_.executable);
    for (const auto& argument : request_.arguments) command += L" " + QuoteArgument(argument);
    STARTUPINFOEXW extended{};
    STARTUPINFOW& info = extended.StartupInfo;
    info.cb = sizeof(extended);
    // The launch flag replaces the first SW_SHOWNORMAL and holds the window
    // back until it can be placed. The app's output reaches the launcher's caller.
    info.dwFlags = STARTF_USESHOWWINDOW | STARTF_USESTDHANDLES;
    info.wShowWindow = SW_SHOWMINNOACTIVE;
    SECURITY_ATTRIBUTES inherit{sizeof(inherit), nullptr, TRUE};
    const HANDLE input = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit, OPEN_EXISTING, 0, nullptr);
    info.hStdInput = input;
    info.hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE);
    info.hStdError = GetStdHandle(STD_ERROR_HANDLE);
    // Exactly the app's standard handles, and nothing else that is inheritable.
    std::vector<HANDLE> inherited;
    for (const HANDLE handle : {info.hStdInput, info.hStdOutput, info.hStdError}) {
      if (!handle || handle == INVALID_HANDLE_VALUE) continue;
      if (std::find(inherited.begin(), inherited.end(), handle) != inherited.end()) continue;
      if (SetHandleInformation(handle, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT)) inherited.push_back(handle);
    }
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &size);
    std::vector<char> storage(size);
    auto* attributes = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(storage.data());
    const bool listed = InitializeProcThreadAttributeList(attributes, 1, 0, &size) != FALSE;
    const bool restricted = listed && !inherited.empty() && UpdateProcThreadAttribute(attributes, 0,
      PROC_THREAD_ATTRIBUTE_HANDLE_LIST, inherited.data(), inherited.size() * sizeof(HANDLE), nullptr, nullptr) != FALSE;
    extended.lpAttributeList = restricted ? attributes : nullptr;
    const std::wstring directory = std::filesystem::path(request_.executable).parent_path().wstring();
    PROCESS_INFORMATION process{};
    // Without a list nothing is inherited at all, so no handle leaks either way.
    const BOOL created = CreateProcessW(request_.executable.c_str(), command.data(), nullptr, nullptr,
      restricted ? TRUE : FALSE, CREATE_SUSPENDED | EXTENDED_STARTUPINFO_PRESENT, nullptr, directory.c_str(), &info, &process);
    if (!created) start_error_ = GetLastError();
    if (listed) DeleteProcThreadAttributeList(attributes);
    if (input != INVALID_HANDLE_VALUE) CloseHandle(input);
    if (!created) return false;
    process_ = process.hProcess;
    thread_ = process.hThread;
    process_id_ = process.dwProcessId;
    FILETIME creation{}, exit{}, kernel{}, user{};
    if (GetProcessTimes(process_, &creation, &exit, &kernel, &user)) {
      created_ = (static_cast<uint64_t>(creation.dwHighDateTime) << 32) | creation.dwLowDateTime;
    }
    return true;
  }

  // While the lock stands, locking again is refused, and refusal also comes from
  // lost rights, so a refusal after the first success verifies nothing. A success
  // from the periodic re-assert means the lock had been cancelled.
  void TryLock(bool periodic) {
    ++lock_attempts_;
    last_lock_ok_ = LockSetForegroundWindow(LSFW_LOCK) != FALSE;
    if (last_lock_ok_) {
      if (lock_ever_held_ && periodic) ++lock_reacquired_;
      lock_ever_held_ = true;
      if (lock_first_held_ms_ < 0) lock_first_held_ms_ = Elapsed();
      return;
    }
    (lock_ever_held_ ? lock_refusal_error_ : lock_error_) = GetLastError();
    ++(lock_ever_held_ ? lock_refusals_ : lock_failures_);
  }

  void Unlock() {
    if (lock_ever_held_) LockSetForegroundWindow(LSFW_UNLOCK);
  }

  long long Elapsed() const {
    return std::chrono::duration_cast<std::chrono::milliseconds>(LaunchClock::now() - started_).count();
  }

  void NoteForeground() {
    const HWND foreground = GetForegroundWindow();
    if (!foreground) return;
    DWORD owner = 0;
    GetWindowThreadProcessId(foreground, &owner);
    if (owner != process_id_) {
      if (IsWindowVisible(foreground)) last_other_ = foreground;
      return;
    }
    if (!foreground_taken_) {
      foreground_taken_ = true;
      foreground_taken_ms_ = Elapsed();
      if (const auto age = InputAgeMs()) input_before_foreground_ms_ = static_cast<long long>(*age);
    }
    if (restoring_ || user_cause_) return;
    user_cause_ = UserCause();  // The user may bring the window forward.
    if (!user_cause_) RestoreForeground();
  }

  // The high bit is the state now; the low bit catches a press between samples.
  // No low-level hook is installed for this.
  void SampleInput() {
    const auto pressed = [](int key) { return (GetAsyncKeyState(key) & 0x8001) != 0; };
    const DWORD tick = GetTickCount();
    if (pressed(VK_LBUTTON) || pressed(VK_RBUTTON) || pressed(VK_MBUTTON)) {
      button_seen_ = true;
      button_tick_ = tick;
    }
    if (pressed(VK_MENU)) {
      alt_seen_ = true;
      alt_tick_ = tick;
    }
  }

  // Why the user, not the app, raised it: a real mouse press on the app's window
  // or the taskbar, or Alt, which Alt-Tab releases just before the switch. Typing
  // with the cursor over the app is none of these.
  const char* UserCause() {
    SampleInput();
    const DWORD tick = GetTickCount();
    if (alt_seen_ && tick - alt_tick_ <= kUserCausedInputMs) return "alt";
    if (!button_seen_ || tick - button_tick_ > kUserCausedInputMs) return nullptr;
    POINT cursor{};
    if (!GetCursorPos(&cursor)) return nullptr;
    const HWND under = WindowFromPoint(cursor);
    if (!under) return nullptr;
    DWORD owner = 0;
    GetWindowThreadProcessId(under, &owner);
    if (owner == process_id_) return "click";
    wchar_t name[64]{};
    GetClassNameW(GetAncestor(under, GA_ROOT), name, 64);
    const std::wstring root = name;
    return root == kTaskbarClass || root == kSecondaryTaskbarClass ? "taskbar" : nullptr;
  }

  std::optional<DWORD> InputAgeMs() const {
    LASTINPUTINFO last{};
    last.cbSize = sizeof(last);
    if (!GetLastInputInfo(&last)) return std::nullopt;
    return GetTickCount() - last.dwTime;
  }

  bool UserInputSinceStart() const {
    LASTINPUTINFO last{};
    last.cbSize = sizeof(last);
    return GetLastInputInfo(&last) && static_cast<LONG>(last.dwTime - start_tick_) >= 0;
  }

  bool Restorable(HWND hwnd) const {
    if (!hwnd || !IsWindow(hwnd) || !IsWindowVisible(hwnd)) return false;
    DWORD owner = 0;
    GetWindowThreadProcessId(hwnd, &owner);
    return owner != process_id_;
  }

  // Only ever the user's own previous window, never the app's.
  void RestoreForeground() {
    const auto now = LaunchClock::now();
    if (restore_attempts_ >= kMaxRestores || (restore_attempts_ > 0 && now - last_restore_ < kRestoreRetry)) return;
    const HWND previous = Restorable(last_other_) ? last_other_ : Restorable(before_) ? before_ : nullptr;
    ++restore_attempts_;
    last_restore_ = now;
    if (!previous) return;
    restoring_ = true;
    // The launcher's own lock would also refuse this call.
    if (lock_ever_held_) LockSetForegroundWindow(LSFW_UNLOCK);
    if (!SetForegroundWindow(previous)) restore_error_ = GetLastError();
    if (!lock_released_) TryLock(false);
    if (target_ && CanPlace()) {
      Place(target_);
      placed_ = target_;
    }
    restoring_ = false;
  }

  // Never push back a window that has the keyboard or that the user brought up.
  bool CanPlace() const { return !user_cause_ && !ChildIsForeground(); }

  bool ChildIsForeground() const {
    const HWND foreground = GetForegroundWindow();
    if (!foreground) return false;
    DWORD owner = 0;
    GetWindowThreadProcessId(foreground, &owner);
    return owner == process_id_;
  }

  bool TargetAboveForeground(HWND hwnd) const {
    const HWND foreground = GetForegroundWindow();
    for (HWND next = GetTopWindow(nullptr); next; next = GetWindow(next, GW_HWNDNEXT)) {
      if (next == hwnd) return next != foreground;
      if (next == foreground) return false;
    }
    return false;
  }

  // Stock class first; otherwise the largest visible captioned top-level window.
  HWND FindTarget() const {
    struct Search {
      DWORD pid;
      HWND stock_hidden = nullptr, stock = nullptr, largest = nullptr;
      long long area = -1;
    } search{process_id_};
    EnumWindows([](HWND hwnd, LPARAM data) -> BOOL {
      auto* s = reinterpret_cast<Search*>(data);
      DWORD owner = 0;
      GetWindowThreadProcessId(hwnd, &owner);
      if (owner != s->pid) return TRUE;
      wchar_t name[128]{};
      GetClassNameW(hwnd, name, 128);
      const bool visible = IsWindowVisible(hwnd) != FALSE;
      if (std::wstring(name) == kStockClass) {
        (visible ? s->stock : s->stock_hidden) = hwnd;
        return TRUE;
      }
      if (visible && (GetWindowLongW(hwnd, GWL_STYLE) & WS_CAPTION) == WS_CAPTION) {
        RECT r{};
        GetWindowRect(hwnd, &r);
        const long long area = static_cast<long long>(r.right - r.left) * (r.bottom - r.top);
        if (area > s->area) { s->area = area; s->largest = hwnd; }
      }
      return TRUE;
    }, reinterpret_cast<LPARAM>(&search));
    if (search.stock) return search.stock;
    // The stock runner shows its window after the first frame.
    return search.stock_hidden ? nullptr : search.largest;
  }

  void Place(HWND hwnd) {
    const bool nested = placing_;
    placing_ = true;
    ++placements_;
    // Queued in order on the window's thread, so the last one still decides.
    constexpr UINT flags = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS;
    SetWindowPos(hwnd, HWND_BOTTOM, 0, 0, 0, 0, flags);
    if (IsIconic(hwnd)) ShowWindowAsync(hwnd, SW_SHOWNOACTIVATE);
    SetWindowPos(hwnd, HWND_BOTTOM, 0, 0, 0, 0, flags);
    placing_ = nested;
  }

  void Evaluate(bool shown_again) {
    if (placing_) return;
    const HWND found = FindTarget();
    if (!found) return;
    if (found != target_) {
      if (!target_) {
        window_found_ms_ = Elapsed();
        above_at_placement_ = TargetAboveForeground(found);
        iconic_at_placement_ = IsIconic(found) != FALSE;
      }
      target_ = found;
    }
    if (!CanPlace()) return;
    if (placed_ != found || (shown_again && placements_ < kMaxPlacements)) {
      Place(found);
      placed_ = found;
    }
  }

  static void CALLBACK OnEvent(HWINEVENTHOOK, DWORD event, HWND hwnd, LONG object, LONG child, DWORD, DWORD) {
    Launch* self = current_;
    if (!self || !hwnd || object != OBJID_WINDOW || child != CHILDID_SELF) return;
    if (event == EVENT_SYSTEM_FOREGROUND) { self->NoteForeground(); return; }
    if (event == EVENT_OBJECT_DESTROY || GetAncestor(hwnd, GA_ROOT) != hwnd) return;
    self->Evaluate(event == EVENT_OBJECT_SHOW && hwnd == self->target_);
  }

  static const char* Boolean(bool value) { return value ? "true" : "false"; }

  template <typename T>
  static void Optional(std::ostringstream& out, bool present, T value) {
    if (present) out << value; else out << "null";
  }

  int Emit(int code) {
    std::ostringstream out;
    out << "\n{\"windowCaptureLaunch\":1,\"launched\":" << Boolean(process_ != nullptr);
    if (!process_) out << ",\"error\":\"create_process_failed\",\"win32Error\":" << start_error_;
    out << ",\"pid\":" << process_id_ << ",\"created\":" << created_ << ",\"hwnd\":";
    Optional(out, target_ != nullptr, reinterpret_cast<intptr_t>(target_));
    out << ",\"lockTaken\":" << (!lock_ever_held_ ? "false" : final_lock_confirmed_ ? "true" : "\"unverified\"")
      << ",\"lockEverHeld\":" << Boolean(lock_ever_held_)
      << ",\"lockAttempts\":" << lock_attempts_ << ",\"lockFailures\":" << lock_failures_
      << ",\"lockRefusals\":" << lock_refusals_ << ",\"lockRefusalError\":" << lock_refusal_error_
      << ",\"lockReacquired\":" << lock_reacquired_
      << ",\"lockError\":" << lock_error_ << ",\"lockFirstHeldMs\":";
    Optional(out, lock_first_held_ms_ >= 0, lock_first_held_ms_);
    out << ",\"eventHookInstalled\":" << Boolean(hook_installed_)
      << ",\"foregroundBefore\":" << foreground_before_
      << ",\"foregroundTaken\":" << Boolean(foreground_taken_) << ",\"foregroundTakenMs\":";
    Optional(out, foreground_taken_ms_ >= 0, foreground_taken_ms_);
    const bool restored = restore_attempts_ > 0 && !user_cause_ && !ChildIsForeground();
    out << ",\"foregroundRestored\":" << Boolean(restored)
      << ",\"foregroundRestoreFailed\":" << Boolean(restore_attempts_ > 0 && !restored)
      << ",\"foregroundRestoreAttempts\":" << restore_attempts_
      << ",\"foregroundRestoreError\":" << restore_error_
      << ",\"foregroundUserCaused\":" << Boolean(user_cause_ != nullptr) << ",\"foregroundUserCause\":";
    if (user_cause_) out << "\"" << user_cause_ << "\""; else out << "null";
    out
      << ",\"userInputDuringLaunch\":" << Boolean(UserInputSinceStart())
      << ",\"userInputBeforeForegroundMs\":";
    Optional(out, input_before_foreground_ms_ >= 0, input_before_foreground_ms_);
    out << ",\"aboveForegroundAtPlacement\":";
    if (target_) out << Boolean(above_at_placement_); else out << "null";
    out << ",\"iconicAtPlacement\":";
    if (target_) out << Boolean(iconic_at_placement_); else out << "null";
    out << ",\"windowFoundMs\":";
    Optional(out, window_found_ms_ >= 0, window_found_ms_);
    out << ",\"placements\":" << placements_ << ",\"timedOut\":" << Boolean(timed_out_)
      << ",\"childExited\":" << Boolean(child_exited_) << ",\"childExitCode\":";
    Optional(out, child_exited_, child_exit_code_);
    AppendPlacement(out);
    out << "}\n";
    WriteOut(out.str());
    return code;
  }

  static void WriteOut(const std::string& text) {
    DWORD written = 0;
    WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), text.data(), static_cast<DWORD>(text.size()), &written, nullptr);
  }

  // Observations at the end of the launch, from the real Z-order.
  void AppendPlacement(std::ostringstream& out) const {
    const HWND foreground = GetForegroundWindow();
    int above = 0;
    bool found = false, passed_foreground = false;
    if (target_ && IsWindow(target_)) {
      for (HWND next = GetTopWindow(nullptr); next; next = GetWindow(next, GW_HWNDNEXT)) {
        if (next == target_) { found = true; break; }
        if (next == foreground) passed_foreground = true;
        if (IsWindowVisible(next)) ++above;
      }
    }
    out << ",\"belowForeground\":";
    if (found && foreground) out << Boolean(passed_foreground); else out << "null";
    out << ",\"visibleWindowsAbove\":";
    Optional(out, found, above);
    out << ",\"foregroundAtEnd\":" << reinterpret_cast<intptr_t>(foreground);
    if (found) {
      out << ",\"iconic\":" << Boolean(IsIconic(target_) != FALSE)
        << ",\"maximized\":" << Boolean(IsZoomed(target_) != FALSE);
    }
  }

  inline static Launch* current_ = nullptr;
  const Request& request_;
  LaunchClock::time_point started_{};
  std::vector<HWINEVENTHOOK> hooks_;
  HANDLE process_ = nullptr, thread_ = nullptr;
  DWORD process_id_ = 0, start_error_ = 0, lock_error_ = 0, child_exit_code_ = 0;
  uint64_t created_ = 0;
  intptr_t foreground_before_ = 0;
  HWND target_ = nullptr, placed_ = nullptr, before_ = nullptr, last_other_ = nullptr;
  DWORD start_tick_ = 0, restore_error_ = 0, button_tick_ = 0, alt_tick_ = 0, lock_refusal_error_ = 0;
  bool button_seen_ = false, alt_seen_ = false, last_lock_ok_ = false, final_lock_confirmed_ = false;
  const char* user_cause_ = nullptr;
  int lock_refusals_ = 0;
  LaunchClock::time_point last_restore_{};
  bool restoring_ = false, lock_released_ = false;
  bool above_at_placement_ = false, iconic_at_placement_ = false;
  int restore_attempts_ = 0, lock_failures_ = 0, lock_reacquired_ = 0;
  long long input_before_foreground_ms_ = -1;
  bool lock_ever_held_ = false;
  bool hook_installed_ = false, foreground_taken_ = false, timed_out_ = false, child_exited_ = false, placing_ = false;
  int lock_attempts_ = 0, placements_ = 0;
  long long lock_first_held_ms_ = -1, foreground_taken_ms_ = -1, window_found_ms_ = -1;
};

// Writes one JSON result line and exits, leaving the app running. A timeout
// also leaves it running for the caller, who holds its pid and creation time.
inline int RunLaunch(int argc, wchar_t** argv) {
  const Request request = ParseRequest(argc, argv);
  Launch launch(request);
  return launch.Run();
}

}  // namespace launch
