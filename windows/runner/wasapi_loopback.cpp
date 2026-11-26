#include "wasapi_loopback.h"

#include <audioclient.h>
#include <ksmedia.h>
#include <mmdeviceapi.h>

#include <algorithm>
#include <cmath>
#include <cstring>

#include <flutter/event_stream_handler_functions.h>
#include <flutter/standard_method_codec.h>

namespace {

template <typename T>
void SafeRelease(T*& ptr) {
  if (ptr) {
    ptr->Release();
    ptr = nullptr;
  }
}

bool IsFloatFormat(const WAVEFORMATEX* wf) {
  if (wf->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) return true;
  if (wf->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
      wf->cbSize >= sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX)) {
    const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(wf);
    return IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) != 0;
  }
  return false;
}

bool IsPcm16Format(const WAVEFORMATEX* wf) {
  if (wf->wFormatTag == WAVE_FORMAT_PCM && wf->wBitsPerSample == 16) return true;
  if (wf->wFormatTag == WAVE_FORMAT_EXTENSIBLE && wf->wBitsPerSample == 16 &&
      wf->cbSize >= sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX)) {
    const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(wf);
    return IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_PCM) != 0;
  }
  return false;
}

}  // namespace

WasapiLoopbackPlugin::WasapiLoopbackPlugin(HWND hwnd,
                                           flutter::BinaryMessenger* messenger)
    : hwnd_(hwnd) {
  const auto& codec = flutter::StandardMethodCodec::GetInstance();

  method_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "lecture_assistant/loopback", &codec);

  method_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "isSupported") {
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "start") {
          int sample_rate = 16000;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = args->find(flutter::EncodableValue("sampleRate"));
            if (it != args->end()) {
              if (const auto* sr = std::get_if<int32_t>(&it->second)) {
                sample_rate = *sr;
              }
            }
          }
          std::string err;
          if (Start(sample_rate, &err)) {
            result->Success(flutter::EncodableValue(true));
          } else {
            result->Error("LOOPBACK_START_FAILED", err);
          }
        } else if (call.method_name() == "stop") {
          Stop();
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });

  event_channel_ =
      std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
          messenger, "lecture_assistant/loopback_audio", &codec);

  auto handler = std::make_unique<
      flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
      [this](const flutter::EncodableValue* arguments,
             std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&&
                 events)
          -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
        std::lock_guard<std::mutex> lock(sink_mutex_);
        event_sink_ = std::move(events);
        return nullptr;
      },
      [this](const flutter::EncodableValue* arguments)
          -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
        std::lock_guard<std::mutex> lock(sink_mutex_);
        event_sink_.reset();
        return nullptr;
      });
  event_channel_->SetStreamHandler(std::move(handler));
}

WasapiLoopbackPlugin::~WasapiLoopbackPlugin() {
  Stop();
}

bool WasapiLoopbackPlugin::Start(int target_sample_rate,
                                 std::string* error_out) {
  Stop();
  if (target_sample_rate <= 0) target_sample_rate = 16000;

  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    audio_queue_.clear();
    pending_error_.clear();
  }

  running_.store(true);
  capture_thread_ = std::thread(&WasapiLoopbackPlugin::CaptureLoop, this,
                                target_sample_rate);
  return true;
}

void WasapiLoopbackPlugin::Stop() {
  running_.store(false);
  if (capture_thread_.joinable()) {
    capture_thread_.join();
  }
  std::lock_guard<std::mutex> lock(queue_mutex_);
  audio_queue_.clear();
}

void WasapiLoopbackPlugin::PostError(const std::string& message) {
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    pending_error_ = message;
  }
  if (hwnd_) {
    PostMessage(hwnd_, kWasapiLoopbackMessage, 0, 0);
  }
}

void WasapiLoopbackPlugin::DrainQueueToDart() {
  std::deque<std::vector<uint8_t>> local_chunks;
  std::string local_error;
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    local_chunks.swap(audio_queue_);
    local_error.swap(pending_error_);
  }

  std::lock_guard<std::mutex> sink_lock(sink_mutex_);
  if (!event_sink_) return;
  if (!local_error.empty()) {
    event_sink_->Error("LOOPBACK_ERROR", local_error);
    return;
  }
  for (auto& chunk : local_chunks) {
    event_sink_->Success(flutter::EncodableValue(chunk));
  }
}

void WasapiLoopbackPlugin::CaptureLoop(int target_sample_rate) {
  HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  bool com_inited = SUCCEEDED(hr);

  IMMDeviceEnumerator* enumerator = nullptr;
  IMMDevice* device = nullptr;
  IAudioClient* audio_client = nullptr;
  IAudioCaptureClient* capture_client = nullptr;
  WAVEFORMATEX* wf = nullptr;

  do {
    hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                          __uuidof(IMMDeviceEnumerator),
                          reinterpret_cast<void**>(&enumerator));
    if (FAILED(hr)) {
      PostError("Failed to create Windows MMDeviceEnumerator.");
      break;
    }

    hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device);
    if (FAILED(hr)) {
      PostError("No default audio output device found.");
      break;
    }

    hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                          reinterpret_cast<void**>(&audio_client));
    if (FAILED(hr)) {
      PostError("Failed to activate audio output device.");
      break;
    }

    hr = audio_client->GetMixFormat(&wf);
    if (FAILED(hr) || !wf) {
      PostError("Failed to query system audio mix format.");
      break;
    }

    const bool is_float = IsFloatFormat(wf);
    const bool is_pcm16 = IsPcm16Format(wf);
    if (!is_float && !is_pcm16) {
      PostError("Unsupported system audio output format.");
      break;
    }

    // 100ms buffer duration in 100-nanosecond units.
    const REFERENCE_TIME buffer_duration = 1000000;
    hr = audio_client->Initialize(AUDCLNT_SHAREMODE_SHARED,
                                  AUDCLNT_STREAMFLAGS_LOOPBACK,
                                  buffer_duration, 0, wf, nullptr);
    if (FAILED(hr)) {
      PostError("Failed to initialize WASAPI loopback capture.");
      break;
    }

    hr = audio_client->GetService(__uuidof(IAudioCaptureClient),
                                  reinterpret_cast<void**>(&capture_client));
    if (FAILED(hr)) {
      PostError("Failed to get IAudioCaptureClient service.");
      break;
    }

    hr = audio_client->Start();
    if (FAILED(hr)) {
      PostError("Failed to start WASAPI loopback capture.");
      break;
    }

    const int src_rate = static_cast<int>(wf->nSamplesPerSec);
    const int channels = std::max<int>(1, wf->nChannels);
    const double step = static_cast<double>(src_rate) /
                        static_cast<double>(target_sample_rate);
    const size_t flush_bytes =
        static_cast<size_t>(target_sample_rate * 2 / 20);  // 50ms chunks

    std::vector<float> mono_buf;
    mono_buf.reserve(4096);
    std::vector<uint8_t> pcm_out;
    pcm_out.reserve(flush_bytes * 2);
    double resample_pos = 0.0;

    while (running_.load()) {
      Sleep(10);

      UINT32 packet_len = 0;
      hr = capture_client->GetNextPacketSize(&packet_len);
      if (FAILED(hr)) {
        PostError("System audio output device changed or disconnected.");
        break;
      }

      while (packet_len > 0 && running_.load()) {
        BYTE* data = nullptr;
        UINT32 num_frames = 0;
        DWORD flags = 0;
        hr = capture_client->GetBuffer(&data, &num_frames, &flags, nullptr,
                                       nullptr);
        if (FAILED(hr)) break;

        if (num_frames > 0) {
          const bool silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0;
          if (silent || !data) {
            mono_buf.insert(mono_buf.end(), num_frames, 0.0f);
          } else if (is_float) {
            const auto* f = reinterpret_cast<const float*>(data);
            for (UINT32 i = 0; i < num_frames; ++i) {
              float sum = 0.0f;
              for (int c = 0; c < channels; ++c) {
                sum += f[i * channels + c];
              }
              mono_buf.push_back(sum / static_cast<float>(channels));
            }
          } else {
            const auto* s = reinterpret_cast<const int16_t*>(data);
            for (UINT32 i = 0; i < num_frames; ++i) {
              float sum = 0.0f;
              for (int c = 0; c < channels; ++c) {
                sum += static_cast<float>(s[i * channels + c]) / 32768.0f;
              }
              mono_buf.push_back(sum / static_cast<float>(channels));
            }
          }
        }

        capture_client->ReleaseBuffer(num_frames);

        // Linearly resample mono_buf to target_sample_rate -> int16 PCM.
        while (resample_pos + 1.0 < static_cast<double>(mono_buf.size())) {
          const size_t idx = static_cast<size_t>(resample_pos);
          const double frac = resample_pos - static_cast<double>(idx);
          const float sample = static_cast<float>(
              mono_buf[idx] * (1.0 - frac) + mono_buf[idx + 1] * frac);
          const float clamped = std::clamp(sample, -1.0f, 1.0f);
          const int16_t pcm16 = static_cast<int16_t>(std::lrintf(clamped * 32767.0f));
          pcm_out.push_back(static_cast<uint8_t>(pcm16 & 0xFF));
          pcm_out.push_back(static_cast<uint8_t>((pcm16 >> 8) & 0xFF));
          resample_pos += step;
        }
        const size_t consumed = static_cast<size_t>(resample_pos);
        if (consumed > 0 && consumed <= mono_buf.size()) {
          mono_buf.erase(mono_buf.begin(), mono_buf.begin() + consumed);
          resample_pos -= static_cast<double>(consumed);
        }

        if (pcm_out.size() >= flush_bytes) {
          {
            std::lock_guard<std::mutex> lock(queue_mutex_);
            if (audio_queue_.size() < 40) {
              audio_queue_.push_back(std::move(pcm_out));
            }
            pcm_out.clear();
            pcm_out.reserve(flush_bytes * 2);
          }
          if (hwnd_) {
            PostMessage(hwnd_, kWasapiLoopbackMessage, 0, 0);
          }
        }

        hr = capture_client->GetNextPacketSize(&packet_len);
        if (FAILED(hr)) break;
      }
    }

    audio_client->Stop();
  } while (false);

  if (wf) CoTaskMemFree(wf);
  SafeRelease(capture_client);
  SafeRelease(audio_client);
  SafeRelease(device);
  SafeRelease(enumerator);
  if (com_inited) CoUninitialize();
}
