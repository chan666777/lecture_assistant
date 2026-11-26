#include "live_captions_plugin.h"

#include <oleauto.h>
#include <shellapi.h>
#include <tlhelp32.h>
#include <uiautomation.h>

#include <algorithm>
#include <chrono>
#include <vector>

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

std::string WideToUtf8(const wchar_t* wstr) {
  if (!wstr || !*wstr) return "";
  int len = WideCharToMultiByte(CP_UTF8, 0, wstr, -1, nullptr, 0, nullptr, nullptr);
  if (len <= 1) return "";
  std::string out(static_cast<size_t>(len - 1), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wstr, -1, out.data(), len - 1, nullptr, nullptr);
  return out;
}

std::vector<DWORD> FindLiveCaptionsPids() {
  std::vector<DWORD> pids;
  HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snap == INVALID_HANDLE_VALUE) return pids;

  PROCESSENTRY32W pe{};
  pe.dwSize = sizeof(pe);
  if (Process32FirstW(snap, &pe)) {
    do {
      if (_wcsicmp(pe.szExeFile, L"LiveCaptions.exe") == 0) {
        pids.push_back(pe.th32ProcessID);
      }
    } while (Process32NextW(snap, &pe));
  }
  CloseHandle(snap);
  return pids;
}

IUIAutomationElement* FindLiveCaptionsWindow(IUIAutomation* uia) {
  IUIAutomationElement* root = nullptr;
  if (FAILED(uia->GetRootElement(&root)) || !root) return nullptr;

  IUIAutomationElement* found = nullptr;
  const auto pids = FindLiveCaptionsPids();
  for (DWORD pid : pids) {
    VARIANT v_pid;
    VariantInit(&v_pid);
    v_pid.vt = VT_I4;
    v_pid.lVal = static_cast<LONG>(pid);

    VARIANT v_cls;
    VariantInit(&v_cls);
    v_cls.vt = VT_BSTR;
    v_cls.bstrVal = SysAllocString(L"LiveCaptionsDesktopWindow");

    IUIAutomationCondition* c_pid = nullptr;
    IUIAutomationCondition* c_cls = nullptr;
    IUIAutomationCondition* c_and = nullptr;

    if (SUCCEEDED(uia->CreatePropertyCondition(UIA_ProcessIdPropertyId, v_pid, &c_pid)) &&
        SUCCEEDED(uia->CreatePropertyCondition(UIA_ClassNamePropertyId, v_cls, &c_cls)) &&
        SUCCEEDED(uia->CreateAndCondition(c_pid, c_cls, &c_and))) {
      root->FindFirst(TreeScope_Children, c_and, &found);
    }

    SafeRelease(c_and);
    SafeRelease(c_cls);
    SafeRelease(c_pid);
    VariantClear(&v_cls);
    VariantClear(&v_pid);

    if (found) break;
  }

  SafeRelease(root);
  return found;
}

IUIAutomationElement* FindByAutomationId(IUIAutomation* uia,
                                         IUIAutomationElement* window,
                                         const wchar_t* automation_id) {
  VARIANT v_id;
  VariantInit(&v_id);
  v_id.vt = VT_BSTR;
  v_id.bstrVal = SysAllocString(automation_id);

  IUIAutomationCondition* cond = nullptr;
  IUIAutomationElement* elem = nullptr;
  if (SUCCEEDED(uia->CreatePropertyCondition(UIA_AutomationIdPropertyId, v_id, &cond)) &&
      cond) {
    window->FindFirst(TreeScope_Descendants, cond, &elem);
  }
  SafeRelease(cond);
  VariantClear(&v_id);
  return elem;
}

bool GetElementName(IUIAutomationElement* elem, std::string* out) {
  if (!elem) return false;
  BSTR name = nullptr;
  HRESULT hr = elem->get_CurrentName(&name);
  if (FAILED(hr)) return false;
  *out = name ? WideToUtf8(name) : "";
  if (name) SysFreeString(name);
  return true;
}

}  // namespace

LiveCaptionsPlugin::LiveCaptionsPlugin(HWND hwnd,
                                       flutter::BinaryMessenger* messenger)
    : hwnd_(hwnd) {
  const auto& codec = flutter::StandardMethodCodec::GetInstance();

  method_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "lecture_assistant/live_captions", &codec);

  method_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "isSupported") {
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "start") {
          Start();
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "stop") {
          Stop();
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });

  event_channel_ =
      std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
          messenger, "lecture_assistant/live_captions_events", &codec);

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

LiveCaptionsPlugin::~LiveCaptionsPlugin() {
  Stop();
}

void LiveCaptionsPlugin::Start() {
  Stop();
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    event_queue_.clear();
  }
  running_.store(true);
  poll_thread_ = std::thread(&LiveCaptionsPlugin::PollLoop, this);
}

void LiveCaptionsPlugin::Stop() {
  running_.store(false);
  if (poll_thread_.joinable()) {
    poll_thread_.join();
  }
  std::lock_guard<std::mutex> lock(queue_mutex_);
  event_queue_.clear();
}

void LiveCaptionsPlugin::EnqueueEvent(const std::string& kind,
                                      const std::string& value) {
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    if (event_queue_.size() < 200) {
      event_queue_.emplace_back(kind, value);
    }
  }
  if (hwnd_) {
    PostMessage(hwnd_, kLiveCaptionsMessage, 0, 0);
  }
}

void LiveCaptionsPlugin::DrainQueueToDart() {
  std::deque<std::pair<std::string, std::string>> local;
  {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    local.swap(event_queue_);
  }
  std::lock_guard<std::mutex> sink_lock(sink_mutex_);
  if (!event_sink_) return;
  for (const auto& item : local) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("type")] = flutter::EncodableValue(item.first);
    m[flutter::EncodableValue("value")] = flutter::EncodableValue(item.second);
    event_sink_->Success(flutter::EncodableValue(m));
  }
}

void LiveCaptionsPlugin::PollLoop() {
  HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  bool com_inited = SUCCEEDED(hr);

  IUIAutomation* uia = nullptr;
  IUIAutomationElement* window = nullptr;
  IUIAutomationElement* captions = nullptr;

  do {
    hr = CoCreateInstance(__uuidof(CUIAutomation), nullptr, CLSCTX_INPROC_SERVER,
                          __uuidof(IUIAutomation),
                          reinterpret_cast<void**>(&uia));
    if (FAILED(hr) || !uia) {
      EnqueueEvent("ERROR", "Failed to initialize Windows UI Automation.");
      break;
    }

    if (FindLiveCaptionsPids().empty()) {
      EnqueueEvent("STATUS", "LAUNCHING");
      ShellExecuteW(nullptr, L"open", L"LiveCaptions.exe", nullptr, nullptr,
                    SW_SHOWNORMAL);
    }

    const auto deadline =
        std::chrono::steady_clock::now() + std::chrono::seconds(60);
    while (running_.load() && std::chrono::steady_clock::now() < deadline &&
           !window) {
      window = FindLiveCaptionsWindow(uia);
      if (!window) Sleep(250);
    }

    if (!running_.load()) break;

    if (!window) {
      EnqueueEvent("ERROR", "WINDOW_NOT_FOUND");
      break;
    }

    captions = FindByAutomationId(uia, window, L"CaptionsTextBlock");
    std::string previous;
    if (captions) {
      GetElementName(captions, &previous);
    }

    std::string ready_label;
    IUIAutomationElement* ready_elem =
        FindByAutomationId(uia, window, L"ReadyToCaptionTextBlock");
    if (ready_elem) {
      GetElementName(ready_elem, &ready_label);
      SafeRelease(ready_elem);
    }

    EnqueueEvent("READY", ready_label);
    if (!previous.empty()) {
      EnqueueEvent("BASELINE", previous);
    }

    while (running_.load()) {
      if (!captions) {
        captions = FindByAutomationId(uia, window, L"CaptionsTextBlock");
        if (!captions) {
          // Verify the LiveCaptions window is still alive.
          IUIAutomationElement* check = FindLiveCaptionsWindow(uia);
          if (!check) {
            EnqueueEvent("ERROR", "WINDOW_CLOSED");
            break;
          }
          SafeRelease(check);
          Sleep(150);
          continue;
        }
      }

      std::string current;
      if (!GetElementName(captions, &current)) {
        SafeRelease(captions);
        SafeRelease(window);
        window = FindLiveCaptionsWindow(uia);
        if (!window) {
          EnqueueEvent("ERROR", "WINDOW_CLOSED");
          break;
        }
        continue;
      }

      if (current != previous) {
        EnqueueEvent("CAPTION", current);
        previous = current;
      }

      Sleep(150);
    }
  } while (false);

  SafeRelease(captions);
  SafeRelease(window);
  SafeRelease(uia);
  if (com_inited) CoUninitialize();
}
