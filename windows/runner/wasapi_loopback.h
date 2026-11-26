#ifndef RUNNER_WASAPI_LOOPBACK_H_
#define RUNNER_WASAPI_LOOPBACK_H_

#include <windows.h>

#include <atomic>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/method_channel.h>

// Custom Win32 message posted from the WASAPI capture thread to the UI thread
// whenever new 16-bit mono PCM audio chunks are ready to forward to Dart.
constexpr UINT kWasapiLoopbackMessage = WM_APP + 101;

class WasapiLoopbackPlugin {
 public:
  WasapiLoopbackPlugin(HWND hwnd, flutter::BinaryMessenger* messenger);
  ~WasapiLoopbackPlugin();

  // Called from FlutterWindow::MessageHandler on the UI thread when
  // kWasapiLoopbackMessage arrives.
  void DrainQueueToDart();

 private:
  bool Start(int target_sample_rate, std::string* error_out);
  void Stop();
  void CaptureLoop(int target_sample_rate);
  void PostError(const std::string& message);

  HWND hwnd_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> method_channel_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> event_channel_;

  std::mutex sink_mutex_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> event_sink_;

  std::mutex queue_mutex_;
  std::deque<std::vector<uint8_t>> audio_queue_;
  std::string pending_error_;

  std::atomic<bool> running_{false};
  std::thread capture_thread_;
};

#endif  // RUNNER_WASAPI_LOOPBACK_H_
