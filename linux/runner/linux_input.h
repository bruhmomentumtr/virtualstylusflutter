#ifndef RUNNER_LINUX_INPUT_H_
#define RUNNER_LINUX_INPUT_H_

#include <cstdint>
#include <map>
#include <string>

// Linux /dev/uinput virtual stylus, multi-touch, and keyboard injector.
// Works on both X11 and Wayland (kernel evdev level) when the user has write
// access to /dev/uinput.
class LinuxInputManager {
 public:
  LinuxInputManager();
  ~LinuxInputManager();

  // Attempts to open /dev/uinput and create virtual pen, touch, and keyboard
  // devices. Returns true if the virtual pen device is ready.
  bool Init();
  void Shutdown();

  bool IsReady() const { return pen_fd_ >= 0; }
  const std::string& LastError() const { return last_error_; }

  // Updates virtual desktop bounds and selected target monitor bounds so
  // normalized [0, 1] coordinates map cleanly even across multi-monitor setups.
  void SetVirtualDesktopBounds(int left, int top, int width, int height);
  void SetTargetMonitorBounds(int left, int top, int width, int height);
  void ResetTargetMonitor();

  // Injects a StylusEvent (matching Windows injectPenEvent semantics).
  // action: 0=Down, 1=Move, 2=Up, 3=Cancel, 4=Hover, 5=Shortcut
  // kind:   0=Touch, 1=Stylus, 2=InvertedStylus, 3=Mouse
  bool InjectEvent(int action,
                   int kind,
                   double x,
                   double y,
                   double pressure,
                   int pointer_id,
                   int active_touch_mask,
                   int sequence,
                   int pen_buttons,
                   int tilt_x,
                   int tilt_y);

  void ClearAllTouches();

 private:
  static constexpr int kMaxTouchSlots = 16;
  static constexpr int kAbsMax = 32767;
  static constexpr int kPressureMax = 4096;

  bool SetupPenDevice();
  bool SetupTouchDevice();
  bool SetupKeyboardDevice();
  int OpenUinputNode();

  void Emit(int fd, uint16_t type, uint16_t code, int32_t value);
  void Sync(int fd);

  void MapNormalizedToAbs(double x, double y, int32_t* abs_x, int32_t* abs_y) const;
  bool HandleShortcut(int vk_code, int modifiers);
  bool HandleTouch(int action,
                   int slot,
                   int32_t abs_x,
                   int32_t abs_y,
                   int active_touch_mask);
  void ReleaseTouchesOnly();
  bool HandlePen(int action,
                 int kind,
                 int32_t abs_x,
                 int32_t abs_y,
                 double pressure,
                 int pen_buttons,
                 int tilt_x,
                 int tilt_y);

  int pen_fd_ = -1;
  int touch_fd_ = -1;
  int kbd_fd_ = -1;
  std::string last_error_;

  // Virtual desktop & selected target monitor geometry.
  bool has_virtual_desktop_ = false;
  int virt_left_ = 0;
  int virt_top_ = 0;
  int virt_width_ = 1920;
  int virt_height_ = 1080;

  bool has_target_monitor_ = false;
  int mon_left_ = 0;
  int mon_top_ = 0;
  int mon_width_ = 1920;
  int mon_height_ = 1080;

  // Active pen state.
  bool pen_in_range_ = false;
  bool pen_in_contact_ = false;
  bool pen_is_eraser_ = false;
  bool pen_barrel_down_ = false;

  // Active multi-touch slots (wire slot 1..16 -> kernel tracking ID).
  std::map<int, int32_t> active_touches_;
  int32_t next_tracking_id_ = 1;
};

#endif  // RUNNER_LINUX_INPUT_H_
