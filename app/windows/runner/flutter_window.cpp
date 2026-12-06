#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

namespace {

constexpr const wchar_t kSettingsKey[] = L"Software\\LocalDrop";
constexpr const wchar_t kPlacementValue[] = L"WindowPlacement";
constexpr UINT_PTR kSavePlacementTimer = 0x4C44;  // 'LD'

// What is kept between runs: the restored (not maximized) frame, in workspace
// coordinates, and whether the window was maximized.
struct SavedPlacement {
  RECT normal;
  DWORD maximized;
};

}  // namespace

void FlutterWindow::RestorePlacement() {
  SavedPlacement saved{};
  DWORD size = sizeof(saved);
  if (::RegGetValueW(HKEY_CURRENT_USER, kSettingsKey, kPlacementValue,
                     RRF_RT_REG_BINARY, nullptr, &saved,
                     &size) != ERROR_SUCCESS ||
      size != sizeof(saved) || saved.normal.right - saved.normal.left < 200 ||
      saved.normal.bottom - saved.normal.top < 150) {
    return;
  }
  WINDOWPLACEMENT placement{sizeof(placement)};
  if (!::GetWindowPlacement(GetHandle(), &placement)) return;
  placement.flags = 0;
  // Still hidden: the window is shown after the first frame (or not at all with
  // --hidden). Windows moves a frame that would be off every screen back on one.
  placement.showCmd = SW_HIDE;
  placement.rcNormalPosition = saved.normal;
  ::SetWindowPlacement(GetHandle(), &placement);
  start_maximized_ = saved.maximized != 0;
}

void FlutterWindow::SavePlacement() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr || !::IsWindowVisible(hwnd) || ::IsIconic(hwnd)) return;
  WINDOWPLACEMENT placement{sizeof(placement)};
  if (!::GetWindowPlacement(hwnd, &placement)) return;
  SavedPlacement saved{placement.rcNormalPosition,
                       placement.showCmd == SW_SHOWMAXIMIZED ? 1u : 0u};
  ::RegSetKeyValueW(HKEY_CURRENT_USER, kSettingsKey, kPlacementValue, REG_BINARY,
                    &saved, sizeof(saved));
}

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RestorePlacement();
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
          flutter_controller_->engine()->messenger(), "localdrop/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "setCloseMode") {
          const auto* mode = std::get_if<int32_t>(call.arguments());
          close_mode_ = mode != nullptr ? *mode : 0;
          result->Success();
        } else {
          result->NotImplemented();
        }
      });

  // Started at login with --hidden: stay in the tray; the app shows the window
  // itself if this device hasn't joined a group yet.
  if (wcsstr(::GetCommandLineW(), L"--hidden") == nullptr) {
    flutter_controller_->engine()->SetNextFrameCallback([&]() {
      ::ShowWindow(GetHandle(),
                   start_maximized_ ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
    });
  }

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  window_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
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
    case WM_CLOSE:
      if (close_mode_ == 1) {
        ::ShowWindow(hwnd, SW_HIDE);
        if (window_channel_) {
          window_channel_->InvokeMethod("hiddenToTray", nullptr);
        }
        return 0;
      }
      if (close_mode_ == 2 && window_channel_) {
        // Dart asks (or quits) and hides the window itself.
        window_channel_->InvokeMethod("closeRequested", nullptr);
        return 0;
      }
      break;
    case WM_WINDOWPOSCHANGED:
      // Moves, resizes, snaps, maximize and restore all end here; saved once
      // they settle.
      ::SetTimer(hwnd, kSavePlacementTimer, 500, nullptr);
      break;
    case WM_TIMER:
      if (wparam == kSavePlacementTimer) {
        ::KillTimer(hwnd, kSavePlacementTimer);
        SavePlacement();
        return 0;
      }
      break;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
