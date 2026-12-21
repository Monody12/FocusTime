#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/binary_messenger.h>
#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include <memory>
#include <string>

#include "win32_window.h"

// A window that hosts a Flutter view, plus the tray icon and the
// "close window" behavior shared with the Dart side through the
// com.focusmytime.desktop_shell method channel.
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
  // Registers the desktop_shell method channel with the Dart side.
  void SetupDesktopShellChannel();

  // Adds the tray icon; safe to call once after the window is created.
  void AddTrayIcon();

  // Rewrites the tray icon tooltip (remaining time or the app name).
  void UpdateTrayTooltip(const std::string& tooltip_utf8);

  // Removes the tray icon before the process exits.
  void RemoveTrayIcon();

  // Pops up the tray context menu and runs the chosen command.
  void ShowTrayMenu();

  // Forwards a command to Dart; the timer logic lives there.
  void InvokeDartMethod(const std::string& method);

  // Asks Dart to save the current focus session, then destroys the window.
  void QuitAfterSaving();

  // Handles a method call coming from Dart.
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Desktop shell channel shared with DesktopShellService on the Dart side.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      desktop_shell_channel_;

  // Tray icon state.
  NOTIFYICONDATAW tray_icon_data_ = {};
  bool tray_icon_added_ = false;
  // Tiny helper window that owns the tray popup menu (see ShowTrayMenu).
  HWND tray_menu_owner_ = nullptr;

  // Latest timer status pushed by Dart ("idle", "running", "paused",
  // "completed"); only used to label the tray menu's toggle entry.
  std::string timer_status_ = "idle";

  // Set once the quit flow has started, so a second close request just
  // destroys the window instead of asking Dart again.
  bool is_quitting_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
