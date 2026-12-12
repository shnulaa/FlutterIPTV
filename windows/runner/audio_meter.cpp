#include "audio_meter.h"

#include <audiopolicy.h>
#include <endpointvolume.h>
#include <windows.h>

#include <algorithm>

using Microsoft::WRL::ComPtr;

ProcessAudioMeter::~ProcessAudioMeter() {
  Reset();
}

void ProcessAudioMeter::Reset() {
  enumerator_.Reset();
}

double ProcessAudioMeter::GetPeakLevel() {
  if (!enumerator_) {
    const HRESULT hr = CoCreateInstance(
        __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
        IID_PPV_ARGS(&enumerator_));
    if (FAILED(hr) || !enumerator_) {
      return -1.0;
    }
  }

  ComPtr<IMMDevice> device;
  HRESULT hr =
      enumerator_->GetDefaultAudioEndpoint(eRender, eConsole, &device);
  if (FAILED(hr) || !device) {
    return -1.0;
  }

  ComPtr<IAudioSessionManager2> session_manager;
  hr = device->Activate(__uuidof(IAudioSessionManager2), CLSCTX_ALL, nullptr,
                        reinterpret_cast<void**>(session_manager.GetAddressOf()));
  if (FAILED(hr) || !session_manager) {
    return -1.0;
  }

  ComPtr<IAudioSessionEnumerator> session_enumerator;
  hr = session_manager->GetSessionEnumerator(&session_enumerator);
  if (FAILED(hr) || !session_enumerator) {
    return -1.0;
  }

  int session_count = 0;
  hr = session_enumerator->GetCount(&session_count);
  if (FAILED(hr) || session_count <= 0) {
    return -1.0;
  }

  const DWORD current_pid = GetCurrentProcessId();
  bool found_active = false;
  double max_peak = 0.0;

  for (int i = 0; i < session_count; ++i) {
    ComPtr<IAudioSessionControl> control;
    if (FAILED(session_enumerator->GetSession(i, &control)) || !control) {
      continue;
    }

    ComPtr<IAudioSessionControl2> control2;
    if (FAILED(control.As(&control2)) || !control2) {
      continue;
    }

    DWORD session_pid = 0;
    if (FAILED(control2->GetProcessId(&session_pid)) ||
        session_pid != current_pid) {
      continue;
    }

    AudioSessionState state = AudioSessionStateInactive;
    if (FAILED(control->GetState(&state)) || state != AudioSessionStateActive) {
      continue;
    }

    ComPtr<IAudioMeterInformation> meter;
    if (FAILED(control.As(&meter)) || !meter) {
      continue;
    }

    float peak = 0.0f;
    if (SUCCEEDED(meter->GetPeakValue(&peak))) {
      found_active = true;
      const double clamped =
          std::clamp(static_cast<double>(peak), 0.0, 1.0);
      if (clamped > max_peak) {
        max_peak = clamped;
      }
    }
  }

  return found_active ? max_peak : -1.0;
}
