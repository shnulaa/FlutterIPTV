#include "flutter_window.h"

#include <flutter_windows.h>

#include <algorithm>
#include <cstdint>
#include <optional>
#include <variant>

#include "flutter/generated_plugin_registrant.h"

namespace {

bool PlaceMiniWindow(HWND window) {
  const HMONITOR monitor = MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!GetMonitorInfo(monitor, &info)) {
    return false;
  }

  const RECT& work_area = info.rcWork;
  const int work_width = work_area.right - work_area.left;
  const int work_height = work_area.bottom - work_area.top;
  const int dpi = static_cast<int>(FlutterDesktopGetDpiForMonitor(monitor));
  const int width = std::min(work_width, MulDiv(400, dpi, 96));
  const int height = std::min(work_height, MulDiv(225, dpi, 96));
  const int margin = MulDiv(20, dpi, 96);
  const int x = std::max<int>(work_area.left, work_area.right - width - margin);
  const int y = std::max<int>(work_area.top, work_area.bottom - height - margin);
  return SetWindowPos(window, nullptr, x, y, width, height,
                      SWP_NOZORDER | SWP_NOACTIVATE) != FALSE;
}

flutter::EncodableValue ReadWindowBounds(HWND window) {
  if (IsZoomed(window)) {
    ShowWindow(window, SW_RESTORE);
  }
  RECT bounds{};
  if (!GetWindowRect(window, &bounds)) {
    return flutter::EncodableValue();
  }
  return flutter::EncodableValue(flutter::EncodableList{
      flutter::EncodableValue(static_cast<int32_t>(bounds.left)),
      flutter::EncodableValue(static_cast<int32_t>(bounds.top)),
      flutter::EncodableValue(static_cast<int32_t>(bounds.right - bounds.left)),
      flutter::EncodableValue(static_cast<int32_t>(bounds.bottom - bounds.top)),
  });
}

bool RestoreWindowBounds(HWND window, const flutter::EncodableValue* arguments) {
  const auto* bounds =
      arguments ? std::get_if<flutter::EncodableList>(arguments) : nullptr;
  if (!bounds || bounds->size() != 4) {
    return false;
  }
  int32_t values[4]{};
  for (size_t i = 0; i < bounds->size(); ++i) {
    const auto* value = std::get_if<int32_t>(&(*bounds)[i]);
    if (!value) {
      return false;
    }
    values[i] = *value;
  }
  return RestorePlaybackWindowBounds(window, values[0], values[1], values[2],
                                     values[3]);
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "com.flutteriptv/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        if (call.method_name() == "closeWindow") {
          result->Success(flutter::EncodableValue(
              PostMessageW(GetHandle(), WM_CLOSE, 0, 0) != FALSE));
        } else if (call.method_name() == "placeMiniWindow") {
          result->Success(flutter::EncodableValue(PlaceMiniWindow(GetHandle())));
        } else if (call.method_name() == "prepareMiniWindow") {
          result->Success(ReadWindowBounds(GetHandle()));
        } else if (call.method_name() == "restoreWindowBounds") {
          result->Success(flutter::EncodableValue(
              RestoreWindowBounds(GetHandle(), call.arguments())));
        } else if (call.method_name() == "isPlaybackFullscreen") {
          result->Success(
              flutter::EncodableValue(playback_fullscreen_.enabled()));
        } else if (call.method_name() == "setPlaybackFullscreen") {
          const auto* enabled = call.arguments()
                                    ? std::get_if<bool>(call.arguments())
                                    : nullptr;
          result->Success(flutter::EncodableValue(
              enabled && playback_fullscreen_.Set(GetHandle(), *enabled)));
        } else if (call.method_name() == "getProcessAudioPeak") {
          result->Success(flutter::EncodableValue(audio_meter_.GetPeakLevel()));
        } else {
          result->NotImplemented();
        }
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a googl event is googl_visible
  // if the first frame has already been rendered.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  audio_meter_.Reset();
  playback_fullscreen_.Reset();
  window_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_CLOSE ||
      (message == WM_SYSCOMMAND && (wparam & 0xFFF0) == SC_CLOSE)) {
    // Explicit Windows close actions own the native window's lifetime.
    DestroyWindow(hwnd);
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
