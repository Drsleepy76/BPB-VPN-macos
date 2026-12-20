#include "tray_icon.h"

#include <shellapi.h>

#include <cstdlib>
#include <string>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_call.h>
#include <flutter/method_channel.h>
#include <flutter/method_result.h>
#include <flutter/standard_method_codec.h>

#include "resource.h"

namespace {

constexpr const wchar_t kTrayWindowClass[] = L"BPB_TRAY_ICON_MESSAGE_WINDOW";
constexpr UINT kTrayCallbackMessage = WM_APP + 1;
constexpr UINT kTrayIconId = 1;

enum MenuCommand : UINT {
  kMenuToggle = 1,
  kMenuVpn,
  kMenuProxy,
  kMenuSystemProxy,
  kMenuExit,
};

// Win32 popup menus are light-themed by default: the app has to opt into dark
// mode before TrackPopupMenu will render them with the system's dark theme.
// These uxtheme.dll exports have no public header and are addressed by ordinal.
enum PreferredAppMode {
  kAppModeDefault = 0,
  kAppModeAllowDark = 1,
  kAppModeForceDark = 2,
  kAppModeForceLight = 3,
};
using SetPreferredAppModeFn = PreferredAppMode(WINAPI*)(PreferredAppMode);
using FlushMenuThemesFn = void(WINAPI*)();

void SetMenuTheme(const std::string& theme) {
  HMODULE uxtheme = LoadLibraryExW(
      L"uxtheme.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (uxtheme == nullptr) {
    return;
  }
  auto set_mode = reinterpret_cast<SetPreferredAppModeFn>(
      GetProcAddress(uxtheme, MAKEINTRESOURCEA(135)));
  auto flush = reinterpret_cast<FlushMenuThemesFn>(
      GetProcAddress(uxtheme, MAKEINTRESOURCEA(136)));
  if (set_mode != nullptr) {
    if (theme == "dark") {
      set_mode(kAppModeForceDark);
    } else if (theme == "light") {
      set_mode(kAppModeForceLight);
    } else {
      // Follow the OS setting, like the app's "System" theme mode.
      set_mode(kAppModeAllowDark);
    }
  }
  if (flush != nullptr) {
    flush();
  }
  FreeLibrary(uxtheme);
}

std::wstring Utf8ToWide(const std::string& text) {
  if (text.empty()) {
    return std::wstring();
  }
  int length = MultiByteToWideChar(CP_UTF8, 0, text.c_str(),
                                   static_cast<int>(text.size()), nullptr, 0);
  if (length <= 0) {
    return std::wstring();
  }
  std::wstring result(static_cast<size_t>(length), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.c_str(),
                      static_cast<int>(text.size()), &result[0], length);
  return result;
}

// Returns the value for |key| in a map-encoded value, or nullptr when the
// input is not a map or does not contain the key.
const flutter::EncodableValue* FindValue(const flutter::EncodableValue* value,
                                         const char* key) {
  if (value == nullptr) {
    return nullptr;
  }
  const auto* map = std::get_if<flutter::EncodableMap>(value);
  if (map == nullptr) {
    return nullptr;
  }
  auto entry = map->find(flutter::EncodableValue(key));
  if (entry == map->end()) {
    return nullptr;
  }
  return &entry->second;
}

const std::string* FindString(const flutter::EncodableValue* value,
                              const char* key) {
  return std::get_if<std::string>(FindValue(value, key));
}

void AppendStringItem(HMENU menu, UINT id, const std::wstring& text,
                      bool checked, bool radio) {
  MENUITEMINFOW item{};
  item.cbSize = sizeof(item);
  item.fMask = MIIM_TYPE | MIIM_STATE | MIIM_ID;
  item.fType = MFT_STRING | (radio ? MFT_RADIOCHECK : 0);
  item.fState = checked ? MFS_CHECKED : MFS_UNCHECKED;
  item.wID = id;
  item.dwTypeData = const_cast<wchar_t*>(text.c_str());
  item.cch = static_cast<UINT>(text.size());
  InsertMenuItemW(menu, GetMenuItemCount(menu), TRUE, &item);
}

void AppendSeparator(HMENU menu) {
  MENUITEMINFOW item{};
  item.cbSize = sizeof(item);
  item.fMask = MIIM_FTYPE;
  item.fType = MFT_SEPARATOR;
  InsertMenuItemW(menu, GetMenuItemCount(menu), TRUE, &item);
}

}  // namespace

TrayIcon::TrayIcon(flutter::BinaryMessenger* messenger, HWND main_window)
    : messenger_(messenger), main_window_(main_window) {
  if (messenger_ != nullptr) {
    channel_ = std::make_unique<flutter::MethodChannel<
        flutter::EncodableValue>>(
        messenger_, "bpb/tray", &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler(
        [this](const flutter::MethodCall<flutter::EncodableValue>& call,
               std::unique_ptr<flutter::MethodResult<
                   flutter::EncodableValue>> result) {
          HandleMethodCall(call, std::move(result));
        });
  }

  // Follow the OS theme until Dart reports the app's theme mode.
  SetMenuTheme("system");

  HINSTANCE instance = GetModuleHandle(nullptr);

  WNDCLASSW window_class{};
  window_class.lpfnWndProc = &TrayIcon::WndProc;
  window_class.hInstance = instance;
  window_class.lpszClassName = kTrayWindowClass;
  const ATOM atom = RegisterClassW(&window_class);
  if (atom == 0 && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    return;
  }
  class_registered_ = atom != 0;

  message_window_ =
      CreateWindowW(kTrayWindowClass, nullptr, 0, 0, 0, 0, 0, HWND_MESSAGE,
                    nullptr, instance, this);
  if (message_window_ == nullptr) {
    return;
  }

  icon_data_.cbSize = sizeof(icon_data_);
  icon_data_.hWnd = message_window_;
  icon_data_.uID = kTrayIconId;
  icon_data_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  icon_data_.uCallbackMessage = kTrayCallbackMessage;
  icon_data_.hIcon =
      LoadIconW(instance, MAKEINTRESOURCEW(IDI_APP_ICON));
  wcscpy_s(icon_data_.szTip, L"BPB");

  if (!Shell_NotifyIconW(NIM_ADD, &icon_data_)) {
    return;
  }
  icon_added_ = true;
  active_ = true;
}

TrayIcon::~TrayIcon() {
  if (channel_ != nullptr) {
    channel_->SetMethodCallHandler(nullptr);
  }
  if (icon_added_) {
    Shell_NotifyIconW(NIM_DELETE, &icon_data_);
  }
  if (message_window_ != nullptr) {
    DestroyWindow(message_window_);
    message_window_ = nullptr;
  }
  if (class_registered_) {
    UnregisterClassW(kTrayWindowClass, GetModuleHandle(nullptr));
    class_registered_ = false;
  }
  icon_added_ = false;
  active_ = false;
}

void TrayIcon::SetLabels(const std::string& vpn, const std::string& proxy,
                         const std::string& system_proxy) {
  vpn_label_ = vpn;
  proxy_label_ = proxy;
  system_proxy_label_ = system_proxy;
}

void TrayIcon::SetState(const std::string& status, const std::string& mode) {
  status_ = status;
  mode_ = mode;
}

void TrayIcon::SetTheme(const std::string& theme) { SetMenuTheme(theme); }

bool TrayIcon::IsActive() const { return active_; }

bool TrayIcon::available() const { return active_; }

// static
LRESULT CALLBACK TrayIcon::WndProc(HWND window, UINT message, WPARAM wparam,
                                   LPARAM lparam) noexcept {
  if (message == WM_NCCREATE) {
    const auto* create = reinterpret_cast<const CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    return DefWindowProc(window, message, wparam, lparam);
  }

  auto* self = reinterpret_cast<TrayIcon*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
  if (self != nullptr) {
    if (message == kTrayCallbackMessage) {
      return self->HandleTrayMessage(wparam, lparam);
    }
    if (message == WM_COMMAND) {
      self->DispatchMenuAction(LOWORD(wparam));
      return 0;
    }
  }
  return DefWindowProc(window, message, wparam, lparam);
}

LRESULT TrayIcon::HandleTrayMessage(WPARAM wparam, LPARAM lparam) noexcept {
  switch (static_cast<UINT>(lparam)) {
    case WM_RBUTTONUP:
    case WM_CONTEXTMENU:
      ShowMenu();
      break;
    case WM_LBUTTONUP:
    case WM_LBUTTONDBLCLK:
      RestoreMainWindow();
      break;
  }
  return 0;
}

void TrayIcon::ShowMenu() {
  HMENU menu = CreatePopupMenu();
  if (menu == nullptr) {
    return;
  }

  const std::wstring toggle_label =
      status_ == "disconnected" ? L"Connect" : L"Disconnect";
  AppendStringItem(menu, kMenuToggle, toggle_label, false, false);
  AppendSeparator(menu);
  AppendStringItem(menu, kMenuVpn, Utf8ToWide(vpn_label_), mode_ == "vpn",
                   true);
  AppendStringItem(menu, kMenuProxy, Utf8ToWide(proxy_label_),
                   mode_ == "proxy", true);
  AppendStringItem(menu, kMenuSystemProxy, Utf8ToWide(system_proxy_label_),
                   mode_ == "systemProxy", true);
  AppendSeparator(menu);
  AppendStringItem(menu, kMenuExit, L"Exit", false, false);

  POINT cursor{};
  GetCursorPos(&cursor);
  SetForegroundWindow(message_window_);
  const UINT command = TrackPopupMenu(
      menu, TPM_RIGHTBUTTON | TPM_RETURNCMD, cursor.x, cursor.y, 0,
      message_window_, nullptr);
  // Allows an outside click to dismiss the menu promptly.
  PostMessage(message_window_, WM_NULL, 0, 0);
  DestroyMenu(menu);

  if (command != 0) {
    DispatchMenuAction(command);
  }
}

void TrayIcon::DispatchMenuAction(UINT command_id) {
  const char* action = nullptr;
  switch (command_id) {
    case kMenuToggle:
      action = "toggle";
      break;
    case kMenuVpn:
      action = "vpn";
      break;
    case kMenuProxy:
      action = "proxy";
      break;
    case kMenuSystemProxy:
      action = "systemProxy";
      break;
    case kMenuExit:
      action = "exit";
      break;
    default:
      return;
  }

  if (channel_ == nullptr) {
    return;
  }
  // A mode switch while connected only takes effect after "Apply" in the window: show it.
  const bool switches_mode = command_id == kMenuVpn ||
                             command_id == kMenuProxy ||
                             command_id == kMenuSystemProxy;
  const bool needs_apply =
      switches_mode && status_ != "disconnected" && mode_ != action;
  flutter::EncodableMap arguments;
  arguments[flutter::EncodableValue("action")] =
      flutter::EncodableValue(action);
  channel_->InvokeMethod(
      "menuAction", std::make_unique<flutter::EncodableValue>(arguments));
  if (needs_apply) {
    RestoreMainWindow();
  }
}

void TrayIcon::RestoreMainWindow() {
  if (main_window_ == nullptr || !IsWindow(main_window_)) {
    return;
  }
  ShowWindow(main_window_, SW_RESTORE);
  SetForegroundWindow(main_window_);
}

void TrayIcon::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto* args = call.arguments();
  if (call.method_name() == "init") {
    const auto* labels = FindValue(args, "labels");
    const auto* vpn = FindString(labels, "vpn");
    const auto* proxy = FindString(labels, "proxy");
    const auto* system_proxy = FindString(labels, "systemProxy");
    if (vpn != nullptr && proxy != nullptr && system_proxy != nullptr) {
      SetLabels(*vpn, *proxy, *system_proxy);
    }
  } else if (call.method_name() == "setState") {
    const auto* status = FindString(args, "status");
    const auto* mode = FindString(args, "mode");
    if (status != nullptr && mode != nullptr) {
      SetState(*status, *mode);
    }
  } else if (call.method_name() == "setTheme") {
    const auto* theme = FindString(args, "theme");
    if (theme != nullptr) {
      SetTheme(*theme);
    }
  } else if (call.method_name() == "quit") {
    // Ends the runner's message loop so the window and icon are cleaned up.
    PostQuitMessage(0);
  } else if (result != nullptr) {
    result->NotImplemented();
    return;
  }

  if (result != nullptr) {
    result->Success();
  }
}
