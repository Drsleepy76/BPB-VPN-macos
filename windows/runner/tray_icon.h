#ifndef RUNNER_TRAY_ICON_H_
#define RUNNER_TRAY_ICON_H_

#include <windows.h>

#include <shellapi.h>

#include <memory>
#include <string>

namespace flutter {
class BinaryMessenger;
class EncodableValue;
template <typename T>
class MethodCall;
template <typename T>
class MethodChannel;
template <typename T>
class MethodResult;
}  // namespace flutter

// A reusable Win32 system-tray icon. It owns its notification-area icon and
// context menu and reports menu actions to Dart on the "bpb/tray" channel.
// The icon is added on construction and removed on destruction.
class TrayIcon {
 public:
  // Creates the tray icon. |messenger| is used for the method channel and
  // |main_window| is the window restored/focused by a left-click.
  TrayIcon(flutter::BinaryMessenger* messenger, HWND main_window);
  virtual ~TrayIcon();

  TrayIcon(const TrayIcon&) = delete;
  TrayIcon& operator=(const TrayIcon&) = delete;

  // Sets the labels shown for the three app-mode menu items.
  void SetLabels(const std::string& vpn, const std::string& proxy,
                 const std::string& system_proxy);

  // Stores the current status and mode for use the next time the menu opens.
  void SetState(const std::string& status, const std::string& mode);

  // "system" follows the Windows theme, "light"/"dark" force one. Win32 popup
  // menus only follow dark mode once the process opts into it.
  void SetTheme(const std::string& theme);

  // Returns true while the notification-area icon is active.
  bool IsActive() const;
  bool available() const;

 private:
  static LRESULT CALLBACK WndProc(HWND window, UINT message, WPARAM wparam,
                                  LPARAM lparam) noexcept;

  LRESULT HandleTrayMessage(WPARAM wparam, LPARAM lparam) noexcept;
  void ShowMenu();
  void DispatchMenuAction(UINT command_id);
  void RestoreMainWindow();

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  flutter::BinaryMessenger* messenger_;
  HWND main_window_;
  HWND message_window_ = nullptr;
  NOTIFYICONDATAW icon_data_{};
  bool class_registered_ = false;
  bool icon_added_ = false;
  bool active_ = false;

  std::string vpn_label_ = "VPN mode";
  std::string proxy_label_ = "Proxy mode";
  std::string system_proxy_label_ = "Set system proxy";
  std::string status_ = "disconnected";
  std::string mode_ = "vpn";

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_TRAY_ICON_H_
