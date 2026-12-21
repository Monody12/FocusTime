#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {

// Message posted by the tray icon's mouse events.
constexpr UINT kTrayCallbackMessage = WM_APP + 1;
// Message posted to quit after Dart has saved the focus session.
constexpr UINT kQuitMessage = WM_APP + 2;

constexpr UINT kTrayCommandTogglePause = 1001;
constexpr UINT kTrayCommandStop = 1002;
constexpr UINT kTrayCommandShow = 1003;
constexpr UINT kTrayCommandQuit = 1004;
constexpr UINT kTrayIconId = 1;

constexpr char kDesktopShellChannelName[] = "com.focusmytime.desktop_shell";

// The tray tooltip is ASCII (app name + remaining time), so widening is a
// plain per-character copy.
std::wstring WideStringFromAscii(const std::string& ascii) {
  std::wstring widened;
  for (const char character : ascii) {
    widened.push_back(static_cast<wchar_t>(character));
  }
  return widened;
}

// Copies |text| into the fixed-size tray tooltip buffer (128 wchar_t).
void CopyToTrayTip(wchar_t* tip, const std::wstring& text) {
  size_t index = 0;
  while (index < text.size() && index < 127) {
    tip[index] = text[index];
    index++;
  }
  tip[index] = L'\0';
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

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

  SetupDesktopShellChannel();
  AddTrayIcon();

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
  RemoveTrayIcon();
  if (tray_menu_owner_ != nullptr) {
    DestroyWindow(tray_menu_owner_);
    tray_menu_owner_ = nullptr;
  }
  desktop_shell_channel_ = nullptr;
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
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;

    case WM_CLOSE: {
      if (is_quitting_ || !desktop_shell_channel_) {
        // Already saving/quit in progress (or no engine): let the default
        // handler destroy the window, which ends the message loop.
        break;
      }
      // Alt+F4 ends up as WM_CLOSE just like the title bar button, and the
      // keystroke itself may only reach the Flutter child window. While
      // Alt+F4 is being processed both keys are still physically down,
      // whereas clicking the close button does not involve them.
      const bool alt_f4_is_down =
          (GetAsyncKeyState(VK_MENU) & 0x8000) != 0 &&
          (GetAsyncKeyState(VK_F4) & 0x8000) != 0;
      if (alt_f4_is_down) {
        is_quitting_ = true;
        QuitAfterSaving();
        return 0;
      }
      // The title bar close button: Dart decides between hiding and quitting
      // based on the user's "windowCloseBehavior" preference.
      auto hide_or_quit = std::make_unique<
          flutter::MethodResultFunctions<flutter::EncodableValue>>(
          [this](const flutter::EncodableValue* reply) {
            const bool* should_hide =
                reply != nullptr ? std::get_if<bool>(reply) : nullptr;
            if (should_hide != nullptr && *should_hide) {
              ShowWindow(GetHandle(), SW_HIDE);
              return;
            }
            // Dart replied false (already saved): quit now.
            is_quitting_ = true;
            PostMessage(GetHandle(), kQuitMessage, 0, 0);
          },
          [this](const std::string& /*error_code*/,
                 const std::string& /*error_message*/,
                 const flutter::EncodableValue* /*error_details*/) {
            // Dart failed to answer: quit rather than leave a zombie process.
            is_quitting_ = true;
            PostMessage(GetHandle(), kQuitMessage, 0, 0);
          },
          [this]() {
            // No Dart handler registered: quit rather than leave a zombie.
            is_quitting_ = true;
            PostMessage(GetHandle(), kQuitMessage, 0, 0);
          });
      desktop_shell_channel_->InvokeMethod("handleWindowClose", nullptr,
                                            std::move(hide_or_quit));
      return 0;
    }

    case kQuitMessage:
      Destroy();
      return 0;

    case kTrayCallbackMessage: {
      const UINT mouse_message = LOWORD(lparam);
      if (mouse_message == WM_LBUTTONUP) {
        Show();
        SetForegroundWindow(GetHandle());
      } else if (mouse_message == WM_RBUTTONUP ||
                 mouse_message == WM_CONTEXTMENU) {
        ShowTrayMenu();
      }
      return 0;
    }

    case WM_DESTROY:
      RemoveTrayIcon();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

void FlutterWindow::SetupDesktopShellChannel() {
  desktop_shell_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          kDesktopShellChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  desktop_shell_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HandleMethodCall(call, std::move(result));
      });
}

void FlutterWindow::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() == "updateState") {
    const flutter::EncodableMap* arguments =
        call.arguments() ? std::get_if<flutter::EncodableMap>(call.arguments())
                         : nullptr;
    if (arguments != nullptr) {
      for (const auto& entry : *arguments) {
        const std::string* key = std::get_if<std::string>(&entry.first);
        if (key == nullptr) {
          continue;
        }
        if (*key == "trayTooltip") {
          const std::string* tooltip = std::get_if<std::string>(&entry.second);
          if (tooltip != nullptr) {
            UpdateTrayTooltip(*tooltip);
          }
        } else if (*key == "status") {
          const std::string* status = std::get_if<std::string>(&entry.second);
          if (status != nullptr) {
            timer_status_ = *status;
          }
        }
      }
    }
    result->Success();
    return;
  }
  if (call.method_name() == "showWindow") {
    Show();
    SetForegroundWindow(GetHandle());
    result->Success();
    return;
  }
  if (call.method_name() == "exitApp") {
    // Dart has already saved the focus session; quit outside of this
    // callback so the engine can finish replying.
    result->Success();
    is_quitting_ = true;
    PostMessage(GetHandle(), kQuitMessage, 0, 0);
    return;
  }
  result->NotImplemented();
}

void FlutterWindow::AddTrayIcon() {
  tray_icon_data_ = {};
  tray_icon_data_.cbSize = sizeof(NOTIFYICONDATAW);
  tray_icon_data_.hWnd = GetHandle();
  tray_icon_data_.uID = kTrayIconId;
  tray_icon_data_.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  tray_icon_data_.uCallbackMessage = kTrayCallbackMessage;
  tray_icon_data_.hIcon =
      LoadIcon(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON));
  CopyToTrayTip(tray_icon_data_.szTip, L"FocusMyTime");
  tray_icon_added_ =
      Shell_NotifyIcon(NIM_ADD, &tray_icon_data_) != FALSE;
}

void FlutterWindow::UpdateTrayTooltip(const std::string& tooltip_utf8) {
  if (!tray_icon_added_) {
    return;
  }
  std::wstring tooltip = L"FocusMyTime";
  if (!tooltip_utf8.empty()) {
    tooltip += L" ";
    tooltip += WideStringFromAscii(tooltip_utf8);
  }
  NOTIFYICONDATAW update = tray_icon_data_;
  update.uFlags = NIF_TIP;
  CopyToTrayTip(update.szTip, tooltip);
  Shell_NotifyIcon(NIM_MODIFY, &update);
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_icon_added_) {
    return;
  }
  Shell_NotifyIcon(NIM_DELETE, &tray_icon_data_);
  tray_icon_added_ = false;
}

void FlutterWindow::ShowTrayMenu() {
  // Chinese labels are written as universal character names so the labels do
  // not depend on the compiler's source code page.
  const bool is_paused = timer_status_ == "paused";
  const bool is_counting =
      timer_status_ == "running" || timer_status_ == "paused";
  const wchar_t* toggle_label = is_paused ? L"\u7EE7\u7EED"
                                          : L"\u6682\u505C";

  HMENU menu = CreatePopupMenu();
  if (menu == nullptr) {
    return;
  }
  AppendMenu(menu, MF_STRING | (is_counting ? 0 : MF_GRAYED),
             kTrayCommandTogglePause, toggle_label);
  AppendMenu(menu, MF_STRING | (is_counting ? 0 : MF_GRAYED),
             kTrayCommandStop, L"\u7ED3\u675F");
  AppendMenu(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenu(menu, MF_STRING, kTrayCommandShow,
             L"\u6253\u5F00\u4E3B\u7A97\u53E3");
  AppendMenu(menu, MF_STRING, kTrayCommandQuit, L"\u9000\u51FA");

  POINT cursor;
  GetCursorPos(&cursor);
  // A popup menu only closes on an outside click when its owner is the
  // foreground window. The main window may be hidden, so borrow a tiny
  // tool window as the menu owner.
  if (tray_menu_owner_ == nullptr) {
    tray_menu_owner_ = CreateWindowExW(
        WS_EX_TOOLWINDOW, L"STATIC", L"", WS_POPUP, 0, 0, 1, 1, nullptr,
        nullptr, GetModuleHandle(nullptr), nullptr);
  }
  const HWND menu_owner =
      tray_menu_owner_ != nullptr ? tray_menu_owner_ : GetHandle();
  ShowWindow(menu_owner, SW_SHOWNOACTIVATE);
  SetForegroundWindow(menu_owner);
  const UINT command = TrackPopupMenu(
      menu, TPM_BOTTOMALIGN | TPM_RIGHTBUTTON | TPM_RETURNCMD, cursor.x,
      cursor.y, 0, menu_owner, nullptr);
  PostMessage(menu_owner, WM_NULL, 0, 0);
  if (tray_menu_owner_ != nullptr) {
    ShowWindow(tray_menu_owner_, SW_HIDE);
  }
  DestroyMenu(menu);

  switch (command) {
    case kTrayCommandTogglePause:
      InvokeDartMethod(is_paused ? "resumeFocus" : "pauseFocus");
      break;
    case kTrayCommandStop:
      InvokeDartMethod("resetFocus");
      break;
    case kTrayCommandShow:
      Show();
      SetForegroundWindow(GetHandle());
      break;
    case kTrayCommandQuit:
      is_quitting_ = true;
      QuitAfterSaving();
      break;
    default:
      break;
  }
}

void FlutterWindow::InvokeDartMethod(const std::string& method) {
  if (desktop_shell_channel_) {
    desktop_shell_channel_->InvokeMethod(method, nullptr);
  }
}

void FlutterWindow::QuitAfterSaving() {
  if (!desktop_shell_channel_) {
    PostMessage(GetHandle(), kQuitMessage, 0, 0);
    return;
  }
  auto quit_result = std::make_unique<
      flutter::MethodResultFunctions<flutter::EncodableValue>>(
      [this](const flutter::EncodableValue* /*reply*/) {
        PostMessage(GetHandle(), kQuitMessage, 0, 0);
      },
      [this](const std::string& /*error_code*/,
             const std::string& /*error_message*/,
             const flutter::EncodableValue* /*error_details*/) {
        PostMessage(GetHandle(), kQuitMessage, 0, 0);
      },
      [this]() { PostMessage(GetHandle(), kQuitMessage, 0, 0); });
  desktop_shell_channel_->InvokeMethod("prepareForTerminate", nullptr,
                                       std::move(quit_result));
}
