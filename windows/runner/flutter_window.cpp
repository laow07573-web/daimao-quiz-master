#include "flutter_window.h"

#include <shellapi.h>

#include <cmath>
#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"

namespace {

// 当前窗口实例，供视图子窗口的自定义窗口过程回调。
FlutterWindow* g_flutter_window = nullptr;

// Windows Ink 满量程：POINTER_PEN_INFO.pressure 是 10 bit（0~1023）。
constexpr double kPenPressureMax = 1023.0;

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {
  CleanupPenHook();
}

void FlutterWindow::CleanupPenHook() {
  if (view_hwnd_ && view_proc_) {
    if (IsWindow(view_hwnd_)) {
      SetWindowLongPtr(view_hwnd_, GWLP_WNDPROC,
                       reinterpret_cast<LONG_PTR>(view_proc_));
    }
  }
  view_hwnd_ = nullptr;
  view_proc_ = nullptr;
  if (g_flutter_window == this) {
    g_flutter_window = nullptr;
  }
  // Release channels before destroying flutter_controller_ to avoid dangling BinaryMessenger*.
  pen_channel_.reset();
  window_channel_.reset();
}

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

  pen_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "flashcard/pen",
      &flutter::StandardMethodCodec::GetInstance());

  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "flashcard/window",
          &flutter::StandardMethodCodec::GetInstance());
  SetupWindowChannel();

  // 笔的事件（WM_POINTER）只会送到落点所在的窗口，也就是 Flutter 的视图
  // 子窗口，而不是顶层窗口。这里把子窗口原来的窗口过程换成自己的，旁听笔压
  // 后再原样转回去，所以绘制行为完全不变。
  view_hwnd_ = flutter_controller_->view()->GetNativeWindow();
  if (view_hwnd_) {
    g_flutter_window = this;
    view_proc_ = reinterpret_cast<WNDPROC>(SetWindowLongPtr(
        view_hwnd_, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(ViewProc)));
    if (view_proc_ == nullptr) {
      view_hwnd_ = nullptr;
      g_flutter_window = nullptr;
    }
  }

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  CleanupPenHook();

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::SetupWindowChannel() {
  if (!window_channel_) {
    return;
  }
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "setTheme") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (!args) {
            result->Error("INVALID_ARGS", "Expected map arguments");
            return;
          }
          auto get_bool = [&](const char* key, bool fallback) {
            auto it = args->find(flutter::EncodableValue(key));
            if (it != args->end()) {
              if (const auto* v = std::get_if<bool>(&it->second)) {
                return *v;
              }
            }
            return fallback;
          };
          auto get_color = [&](const char* key, COLORREF fallback) -> COLORREF {
            auto it = args->find(flutter::EncodableValue(key));
            if (it != args->end()) {
              int rgb = 0;
              if (const auto* v32 = std::get_if<int32_t>(&it->second)) {
                rgb = *v32;
              } else if (const auto* v64 = std::get_if<int64_t>(&it->second)) {
                rgb = static_cast<int>(*v64);
              } else {
                return fallback;
              }
              return RGB((rgb >> 16) & 0xFF, (rgb >> 8) & 0xFF, rgb & 0xFF);
            }
            return fallback;
          };
          const bool is_dark = get_bool("isDark", false);
          const COLORREF caption = get_color("captionRgb", RGB(242, 239, 233));
          const COLORREF text = get_color("textRgb", RGB(17, 17, 17));
          const COLORREF border = get_color("borderRgb", RGB(214, 211, 204));
          const COLORREF bg = get_color("bgRgb", caption);
          ApplyWindowTheme(is_dark, caption, text, border, bg);
          result->Success();
          return;
        }
        if (call.method_name() == "openExternalUrl") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (!args) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          auto it = args->find(flutter::EncodableValue("url"));
          if (it == args->end()) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          const auto* url = std::get_if<std::string>(&it->second);
          if (!url || url->empty() || url->size() > 512 ||
              url->rfind("https://", 0) != 0) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          for (unsigned char c : *url) {
            if (c < 0x21 || c > 0x7E || c == '\\' || c == '"') {
              result->Success(flutter::EncodableValue(false));
              return;
            }
          }
          const size_t scheme_end = 8;  // strlen("https://")
          const size_t path_pos = url->find('/', scheme_end);
          const std::string authority =
              path_pos == std::string::npos
                  ? url->substr(scheme_end)
                  : url->substr(scheme_end, path_pos - scheme_end);
          if (authority.empty() || authority.find('@') != std::string::npos) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          std::string host = authority;
          const size_t port_pos = authority.find(':');
          if (port_pos != std::string::npos) {
            if (authority.substr(port_pos) != ":443") {
              result->Success(flutter::EncodableValue(false));
              return;
            }
            host = authority.substr(0, port_pos);
          }
          for (char& ch : host) {
            if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch + 32);
          }
          const std::string path =
              path_pos == std::string::npos ? "/" : url->substr(path_pos);
          const bool allowed =
              host == "maojuan.pages.dev" ||
              (host == "laow07573-web.github.io" &&
               path.rfind("/daimao-quiz-master/", 0) == 0) ||
              (host == "github.com" &&
               path.rfind("/laow07573-web/daimao-quiz-master/releases/", 0) ==
                   0);
          if (!allowed) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          const int needed = MultiByteToWideChar(
              CP_UTF8, MB_ERR_INVALID_CHARS, url->c_str(),
              static_cast<int>(url->size()), nullptr, 0);
          if (needed <= 0) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          std::wstring wurl(needed, L'\0');
          MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, url->c_str(),
                              static_cast<int>(url->size()), &wurl[0], needed);
          const HINSTANCE res = ShellExecuteW(nullptr, L"open", wurl.c_str(),
                                              nullptr, nullptr, SW_SHOWNORMAL);
          const bool ok = reinterpret_cast<INT_PTR>(res) > 32;
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        result->NotImplemented();
      });
}

void FlutterWindow::SendPenPressure(double pressure) {
  if (!pen_channel_) {
    return;
  }
  pen_channel_->InvokeMethod(
      "pressure", std::make_unique<flutter::EncodableValue>(pressure));
}

void FlutterWindow::SendPenUp() {
  if (!pen_channel_) {
    return;
  }
  pen_channel_->InvokeMethod("penUp", nullptr);
}

void FlutterWindow::SendPenEraser(bool active) {
  if (!pen_channel_) {
    return;
  }
  pen_channel_->InvokeMethod(
      "eraser", std::make_unique<flutter::EncodableValue>(active));
}

void FlutterWindow::OnPenMessage(UINT const message, WPARAM const wparam) {
  if (message == WM_POINTERUP || message == WM_POINTERLEAVE ||
      message == WM_POINTERCAPTURECHANGED) {
    const UINT32 pointer_id = GET_POINTERID_WPARAM(wparam);
    POINTER_INPUT_TYPE pointer_type = PT_POINTER;
    const bool is_pen =
        GetPointerType(pointer_id, &pointer_type) && pointer_type == PT_PEN;
    const bool had_active_pen =
        last_pen_pressure_ >= 0.0 || last_pen_eraser_;
    if (is_pen ||
        ((message == WM_POINTERCAPTURECHANGED || message == WM_POINTERLEAVE) &&
         had_active_pen)) {
      last_pen_pressure_ = -1.0;
      last_pen_eraser_ = false;
      SendPenUp();
    }
    return;
  }
  if (message != WM_POINTERDOWN && message != WM_POINTERUPDATE) {
    return;
  }
  const UINT32 pointer_id = GET_POINTERID_WPARAM(wparam);
  POINTER_INPUT_TYPE pointer_type = PT_POINTER;
  if (!GetPointerType(pointer_id, &pointer_type) || pointer_type != PT_PEN) {
    return;
  }
  POINTER_PEN_INFO pen_info = {};
  if (!GetPointerPenInfo(pointer_id, &pen_info)) {
    return;
  }
  // Report eraser/inverted flag transitions even before nib contacts surface.
  const bool is_eraser =
      (pen_info.penFlags & (PEN_FLAG_ERASER | PEN_FLAG_INVERTED)) != 0;
  if (is_eraser != last_pen_eraser_) {
    last_pen_eraser_ = is_eraser;
    SendPenEraser(is_eraser);
  }
  if ((pen_info.pointerInfo.pointerFlags & POINTER_FLAG_INCONTACT) == 0) {
    return;
  }
  if ((pen_info.penMask & PEN_MASK_PRESSURE) == 0) {
    return;
  }
  double pressure = static_cast<double>(pen_info.pressure) / kPenPressureMax;
  if (pressure < 0.0) {
    pressure = 0.0;
  } else if (pressure > 1.0) {
    pressure = 1.0;
  }
  // Delta-throttle unchanged pressure updates to reduce MethodChannel traffic.
  if (message == WM_POINTERUPDATE && last_pen_pressure_ >= 0.0 &&
      std::fabs(pressure - last_pen_pressure_) < 0.004) {
    return;
  }
  last_pen_pressure_ = pressure;
  SendPenPressure(pressure);
}

LRESULT CALLBACK FlutterWindow::ViewProc(HWND hwnd, UINT message,
                                         WPARAM wparam, LPARAM lparam) {
  FlutterWindow* self = g_flutter_window;
  if (self != nullptr) {
    self->OnPenMessage(message, wparam);
    if (self->view_proc_ != nullptr) {
      return CallWindowProc(self->view_proc_, hwnd, message, wparam, lparam);
    }
  }
  return DefWindowProc(hwnd, message, wparam, lparam);
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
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
    case WM_APPCOMMAND:
      if (GET_APPCOMMAND_LPARAM(lparam) == APPCOMMAND_BROWSER_BACKWARD &&
          window_channel_) {
        window_channel_->InvokeMethod("navigateBack", nullptr);
        return TRUE;
      }
      break;
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
