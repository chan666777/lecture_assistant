#ifndef RUNNER_LIVE_CAPTIONS_PLUGIN_H_
#define RUNNER_LIVE_CAPTIONS_PLUGIN_H_

#include <windows.h>

#include <atomic>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/method_channel.h>

// Custom Win32 message posted from the UI Automation polling thread to the UI
// thread whenever new Live Captions events are ready to forward to Dart.
constexpr UINT kLiveCaptionsMessage = WM_APP + 102;

class LiveCaptionsPlugin {
 public:
  LiveCaptionsPlugin(HWND hwnd, flutter::BinaryMessenger* messenger);
  ~LiveCaptionsPlugin();

  // Called from FlutterWindow::MessageHandler on the UI thread when
  // kLiveCaptionsMessage arrives.
  void DrainQueueToDart();

 private:
  void Start();
  void Stop();
  void PollLoop();
  void EnqueueEvent(const std::string& kind, const std::string& value);

  HWND hwnd_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> method_channel_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> event_channel_;

  std::mutex sink_mutex_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> event_sink_;

  std::mutex queue_mutex_;
  std::deque<std::pair<std::string, std::string>> event_queue_;

  std::atomic<bool> running_{false};
  std::thread poll_thread_;
};

#endif  // RUNNER_LIVE_CAPTIONS_PLUGIN_H_
