#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // "localdrop/window": setCloseMode tells what closing does: 0 close, 1 hide to
  // the tray (reported as hiddenToTray), 2 hand it to Dart (closeRequested), which
  // asks whether to stay in the tray or quit.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> window_channel_;
  int32_t close_mode_ = 0;

  // The last size and position, kept in HKCU\Software\LocalDrop: restored before the
  // first frame, saved shortly after every move, resize, maximize or restore (Quit
  // ends the process with exit(), so saving on close would be skipped).
  void RestorePlacement();
  void SavePlacement();
  bool start_maximized_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
