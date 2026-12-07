#include "playback_window.h"

#include <algorithm>

namespace {

constexpr UINT kFrameFlags =
    SWP_FRAMECHANGED | SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER;

bool SetWindowStyle(HWND window, LONG_PTR style) {
  SetLastError(ERROR_SUCCESS);
  return SetWindowLongPtrW(window, GWL_STYLE, style) != 0 ||
         GetLastError() == ERROR_SUCCESS;
}

}  // namespace

bool PlaybackFullscreen::Set(HWND window, bool enabled) {
  if (enabled == original_.has_value()) {
    return true;
  }
  if (!IsWindow(window)) {
    return false;
  }

  if (enabled) {
    MONITORINFO monitor{};
    monitor.cbSize = sizeof(monitor);
    WindowState original{};
    original.placement.length = sizeof(original.placement);
    SetLastError(ERROR_SUCCESS);
    original.style = GetWindowLongPtrW(window, GWL_STYLE);
    if ((original.style == 0 && GetLastError() != ERROR_SUCCESS) ||
        !GetWindowPlacement(window, &original.placement) ||
        !GetMonitorInfo(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST),
                        &monitor)) {
      return false;
    }

    if (IsZoomed(window) || IsIconic(window)) {
      ShowWindow(window, SW_RESTORE);
    }
    const LONG_PTR borderless =
        original.style & ~(WS_OVERLAPPEDWINDOW | WS_MAXIMIZE | WS_MINIMIZE);
    const RECT& bounds = monitor.rcMonitor;
    if (!SetWindowStyle(window, borderless) ||
        !SetWindowPos(window, nullptr, bounds.left, bounds.top,
                      bounds.right - bounds.left, bounds.bottom - bounds.top,
                      kFrameFlags)) {
      SetWindowStyle(window, original.style);
      SetWindowPlacement(window, &original.placement);
      if ((original.style & WS_VISIBLE) == 0) ShowWindow(window, SW_HIDE);
      SetWindowPos(window, nullptr, 0, 0, 0, 0,
                   kFrameFlags | SWP_NOMOVE | SWP_NOSIZE);
      return false;
    }
    original_ = original;
    return true;
  }

  const auto& original = *original_;
  if (!SetWindowStyle(window, original.style & ~(WS_MAXIMIZE | WS_MINIMIZE)) ||
      !SetWindowPlacement(window, &original.placement) ||
      !SetWindowPos(window, nullptr, 0, 0, 0, 0,
                    kFrameFlags | SWP_NOMOVE | SWP_NOSIZE)) {
    return false;
  }
  if ((original.style & WS_VISIBLE) == 0) ShowWindow(window, SW_HIDE);
  original_.reset();
  return true;
}

bool RestorePlaybackWindowBounds(HWND window, int x, int y, int width,
                                 int height) {
  if (width <= 0 || height <= 0) {
    return false;
  }

  const RECT target{x, y, x + width, y + height};
  const HMONITOR monitor = MonitorFromRect(&target, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!GetMonitorInfo(monitor, &info)) {
    return false;
  }
  const RECT& work_area = info.rcWork;
  const int caption_width = std::min(width, 180);
  if (x < work_area.left || x + caption_width > work_area.right ||
      y < work_area.top || y + std::min(height, 32) > work_area.bottom) {
    width = std::min<int>(width, work_area.right - work_area.left);
    height = std::min<int>(height, work_area.bottom - work_area.top);
    x = std::clamp<int>(x, work_area.left, work_area.right - width);
    y = std::clamp<int>(y, work_area.top, work_area.bottom - height);
  }
  return SetWindowPos(window, nullptr, x, y, width, height,
                      SWP_NOZORDER | SWP_NOACTIVATE) != FALSE;
}
