#include "playback_window.h"

#include <cstdio>

namespace {

bool Check(bool condition, const char* message) {
  if (!condition) std::fprintf(stderr, "%s\n", message);
  return condition;
}

RECT Bounds(HWND window) {
  RECT rect{};
  GetWindowRect(window, &rect);
  return rect;
}

HWND TestWindow(int x, int y) {
  return CreateWindowExW(
      WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, L"STATIC", L"FlutterIPTV window test",
      WS_OVERLAPPEDWINDOW, x, y, 640, 480, nullptr, nullptr,
      GetModuleHandle(nullptr), nullptr);
}

BOOL CALLBACK FindOtherMonitor(HMONITOR monitor, HDC, LPRECT, LPARAM data) {
  auto* candidate = reinterpret_cast<HMONITOR*>(data);
  if (monitor == *candidate) return TRUE;
  *candidate = monitor;
  return FALSE;
}

}  // namespace

int main() {
  const POINT origin{0, 0};
  HMONITOR display = MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
  EnumDisplayMonitors(nullptr, nullptr, FindOtherMonitor,
                      reinterpret_cast<LPARAM>(&display));
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!Check(GetMonitorInfo(display, &info) != FALSE,
             "Could not read the monitor used by the test")) return 1;

  const HWND main = TestWindow(info.rcWork.left + 80, info.rcWork.top + 80);
  const HWND other = TestWindow(info.rcWork.left + 120, info.rcWork.top + 120);
  if (!Check(main != nullptr && other != nullptr,
             "Could not create the isolated test windows")) return 1;
  const RECT original = Bounds(main);
  const RECT other_original = Bounds(other);
  const LONG_PTR original_style = GetWindowLongPtrW(main, GWL_STYLE);
  PlaybackFullscreen fullscreen;

  bool passed = Check(!fullscreen.Set(nullptr, true) && !fullscreen.enabled(),
                      "Invalid windows must not change fullscreen state");
  passed &= Check(fullscreen.Set(main, true) && fullscreen.Set(main, true),
                  "Entering fullscreen twice must keep the original snapshot");
  RECT observed = Bounds(main);
  passed &= Check(EqualRect(&observed, &info.rcMonitor),
                  "Fullscreen must use the current monitor bounds");
  observed = Bounds(other);
  passed &= Check(EqualRect(&observed, &other_original),
                  "Fullscreen must leave other windows alone");
  passed &= Check(fullscreen.Set(main, false) && !fullscreen.enabled(),
                  "Fullscreen must release its snapshot after restoration");
  observed = Bounds(main);
  passed &= Check(EqualRect(&observed, &original) &&
                      GetWindowLongPtrW(main, GWL_STYLE) == original_style,
                  "Fullscreen must restore the original bounds and style");

  passed &= Check(RestorePlaybackWindowBounds(
                      main, GetSystemMetrics(SM_XVIRTUALSCREEN) - 590,
                      info.rcWork.top + 50, 640, 480),
                  "Restoring from a removed display must succeed");
  observed = Bounds(main);
  MONITORINFO restored_monitor{};
  restored_monitor.cbSize = sizeof(restored_monitor);
  GetMonitorInfo(MonitorFromWindow(main, MONITOR_DEFAULTTONEAREST),
                 &restored_monitor);
  const POINT caption{observed.left + 20, observed.top + 16};
  passed &= Check(PtInRect(&restored_monitor.rcWork, caption),
                  "The restored caption must be inside a live work area");

  DestroyWindow(other);
  DestroyWindow(main);
  if (passed) std::puts("Win32 playback window checks passed");
  return passed ? 0 : 1;
}
