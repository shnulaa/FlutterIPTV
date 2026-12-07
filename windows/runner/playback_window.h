#ifndef RUNNER_PLAYBACK_WINDOW_H_
#define RUNNER_PLAYBACK_WINDOW_H_

#include <windows.h>

#include <optional>

class PlaybackFullscreen {
 public:
  bool enabled() const { return original_.has_value(); }
  bool Set(HWND window, bool enabled);
  void Reset() { original_.reset(); }

 private:
  struct WindowState {
    LONG_PTR style;
    WINDOWPLACEMENT placement;
  };
  std::optional<WindowState> original_;
};

bool RestorePlaybackWindowBounds(HWND window, int x, int y, int width,
                                 int height);

#endif  // RUNNER_PLAYBACK_WINDOW_H_
