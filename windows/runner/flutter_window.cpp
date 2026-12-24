#include "flutter_window.h"

#include <optional>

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
  // 必须在销毁 flutter_controller_ 之前释放 pen_channel_，避免悬空 BinaryMessenger*。
  pen_channel_.reset();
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

void FlutterWindow::SendPenPressure(double pressure) {
  if (!pen_channel_) {
    return;
  }
  pen_channel_->InvokeMethod(
      "pressure", std::make_unique<flutter::EncodableValue>(pressure));
}

void FlutterWindow::OnPenMessage(UINT const message, WPARAM const wparam) {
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
  // 仅当笔尖真实接触板面且驱动报告有效压感时上报，避免悬停 120–240Hz 推送 0.0
  // 造成 MethodChannel 洪泛并覆盖 1 秒内的鼠标落笔压感。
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
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
