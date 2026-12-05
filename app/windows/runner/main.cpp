#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {

// One LocalDrop per user: a second start (e.g. the Start menu while it sits in the
// tray) shows the running window instead. LOCALDROP_MULTI=1 allows more, for a
// second test instance with another LOCALDROP_HOME.
bool ActivateRunningInstance() {
  if (::GetEnvironmentVariableW(L"LOCALDROP_MULTI", nullptr, 0) > 0) {
    return false;
  }
  ::CreateMutexW(nullptr, TRUE, L"Local\\LocalDrop.SingleInstance");
  if (::GetLastError() != ERROR_ALREADY_EXISTS) {
    return false;
  }
  HWND other = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"LocalDrop");
  if (other != nullptr) {
    ::ShowWindow(other, ::IsIconic(other) ? SW_RESTORE : SW_SHOW);
    ::SetForegroundWindow(other);
  }
  return true;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  if (ActivateRunningInstance()) {
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"LocalDrop", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
