#ifndef RUNNER_AUDIO_METER_H_
#define RUNNER_AUDIO_METER_H_

#include <mmdeviceapi.h>
#include <wrl/client.h>

// Reads the real-time WASAPI audio peak level [0.0, 1.0] for the current
// process's active render session(s). Returns -1.0 when no active render
// session is available (e.g. paused, muted at session level, or no output device).
class ProcessAudioMeter {
 public:
  ProcessAudioMeter() = default;
  ~ProcessAudioMeter();

  // Returns the maximum peak value across active WASAPI sessions belonging
  // to this process, or -1.0 if unavailable.
  double GetPeakLevel();

  // Releases cached COM interfaces before COM teardown.
  void Reset();

 private:
  Microsoft::WRL::ComPtr<IMMDeviceEnumerator> enumerator_;
};

#endif  // RUNNER_AUDIO_METER_H_
