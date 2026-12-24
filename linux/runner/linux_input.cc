#include "linux_input.h"

#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <linux/uinput.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include <algorithm>
#include <cstring>
#include <vector>

namespace {

int ClampInt(int v, int lo, int hi) {
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

double ClampDouble(double v, double lo, double hi) {
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

int WindowsVkToLinuxKey(int vk) {
  // Letters A-Z (Windows VK 0x41..0x5A)
  static const int kLetters[26] = {
      KEY_A, KEY_B, KEY_C, KEY_D, KEY_E, KEY_F, KEY_G, KEY_H, KEY_I,
      KEY_J, KEY_K, KEY_L, KEY_M, KEY_N, KEY_O, KEY_P, KEY_Q, KEY_R,
      KEY_S, KEY_T, KEY_U, KEY_V, KEY_W, KEY_X, KEY_Y, KEY_Z,
  };
  if (vk >= 65 && vk <= 90) {
    return kLetters[vk - 65];
  }

  // Digits 0-9 (Windows VK 0x30..0x39)
  static const int kDigits[10] = {
      KEY_0, KEY_1, KEY_2, KEY_3, KEY_4, KEY_5, KEY_6, KEY_7, KEY_8, KEY_9,
  };
  if (vk >= 48 && vk <= 57) {
    return kDigits[vk - 48];
  }

  // Function keys F1-F12 (Windows VK 0x70..0x7B)
  static const int kFuncKeys[12] = {
      KEY_F1, KEY_F2, KEY_F3, KEY_F4,  KEY_F5,  KEY_F6,
      KEY_F7, KEY_F8, KEY_F9, KEY_F10, KEY_F11, KEY_F12,
  };
  if (vk >= 112 && vk <= 123) {
    return kFuncKeys[vk - 112];
  }

  switch (vk) {
    case 8:   return KEY_BACKSPACE;
    case 9:   return KEY_TAB;
    case 13:  return KEY_ENTER;
    case 27:  return KEY_ESC;
    case 32:  return KEY_SPACE;
    case 33:  return KEY_PAGEUP;
    case 34:  return KEY_PAGEDOWN;
    case 35:  return KEY_END;
    case 36:  return KEY_HOME;
    case 37:  return KEY_LEFT;
    case 38:  return KEY_UP;
    case 39:  return KEY_RIGHT;
    case 40:  return KEY_DOWN;
    case 45:  return KEY_INSERT;
    case 46:  return KEY_DELETE;
    case 187: return KEY_EQUAL;       // VK_OEM_PLUS (+ / =)
    case 189: return KEY_MINUS;       // VK_OEM_MINUS (-)
    case 219: return KEY_LEFTBRACE;   // VK_OEM_4 ([)
    case 221: return KEY_RIGHTBRACE;  // VK_OEM_6 (])
    default:  return -1;
  }
}

void SetupAbsAxis(int fd,
                  uint16_t code,
                  int32_t min_val,
                  int32_t max_val,
                  int32_t resolution) {
  ioctl(fd, UI_SET_ABSBIT, code);
  struct uinput_abs_setup abs_setup;
  std::memset(&abs_setup, 0, sizeof(abs_setup));
  abs_setup.code = code;
  abs_setup.absinfo.minimum = min_val;
  abs_setup.absinfo.maximum = max_val;
  abs_setup.absinfo.resolution = resolution;
  ioctl(fd, UI_ABS_SETUP, &abs_setup);
}

}  // namespace

LinuxInputManager::LinuxInputManager() {}

LinuxInputManager::~LinuxInputManager() {
  Shutdown();
}

int LinuxInputManager::OpenUinputNode() {
  int fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK);
  if (fd < 0) {
    int first_err = errno;
    fd = open("/dev/input/uinput", O_WRONLY | O_NONBLOCK);
    if (fd < 0) {
      errno = first_err;
    }
  }
  return fd;
}

bool LinuxInputManager::Init() {
  Shutdown();
  last_error_.clear();

  if (!SetupPenDevice()) {
    Shutdown();
    return false;
  }
  // Touch and keyboard are best-effort once pen succeeds.
  SetupTouchDevice();
  SetupKeyboardDevice();
  return true;
}

void LinuxInputManager::Shutdown() {
  ClearAllTouches();
  if (pen_fd_ >= 0) {
    ioctl(pen_fd_, UI_DEV_DESTROY);
    close(pen_fd_);
    pen_fd_ = -1;
  }
  if (touch_fd_ >= 0) {
    ioctl(touch_fd_, UI_DEV_DESTROY);
    close(touch_fd_);
    touch_fd_ = -1;
  }
  if (kbd_fd_ >= 0) {
    ioctl(kbd_fd_, UI_DEV_DESTROY);
    close(kbd_fd_);
    kbd_fd_ = -1;
  }
  pen_in_range_ = false;
  pen_in_contact_ = false;
  pen_is_eraser_ = false;
  pen_barrel_down_ = false;
  active_touches_.clear();
}

bool LinuxInputManager::SetupPenDevice() {
  int fd = OpenUinputNode();
  if (fd < 0) {
    int err = errno;
    if (err == EACCES || err == EPERM) {
      last_error_ =
          "/dev/uinput yazma izni yok (udev kuralı veya input grubu gerekli).";
    } else if (err == ENOENT) {
      last_error_ =
          "/dev/uinput bulunamadı (sudo modprobe uinput çalıştırın).";
    } else {
      last_error_ = std::string("/dev/uinput açılamadı: ") + strerror(err);
    }
    return false;
  }

  ioctl(fd, UI_SET_EVBIT, EV_KEY);
  ioctl(fd, UI_SET_EVBIT, EV_ABS);
  ioctl(fd, UI_SET_EVBIT, EV_SYN);

  ioctl(fd, UI_SET_KEYBIT, BTN_TOOL_PEN);
  ioctl(fd, UI_SET_KEYBIT, BTN_TOOL_RUBBER);
  ioctl(fd, UI_SET_KEYBIT, BTN_TOUCH);
  ioctl(fd, UI_SET_KEYBIT, BTN_STYLUS);
  ioctl(fd, UI_SET_KEYBIT, BTN_STYLUS2);

  ioctl(fd, UI_SET_PROPBIT, INPUT_PROP_DIRECT);

  SetupAbsAxis(fd, ABS_X, 0, kAbsMax, 100);
  SetupAbsAxis(fd, ABS_Y, 0, kAbsMax, 100);
  SetupAbsAxis(fd, ABS_PRESSURE, 0, kPressureMax, 0);
  SetupAbsAxis(fd, ABS_TILT_X, -90, 90, 57);
  SetupAbsAxis(fd, ABS_TILT_Y, -90, 90, 57);

  struct uinput_setup usetup;
  std::memset(&usetup, 0, sizeof(usetup));
  usetup.id.bustype = BUS_VIRTUAL;
  usetup.id.vendor = 0x28BD;   // Standard drawing tablet vendor range
  usetup.id.product = 0x5653;  // "VS"
  usetup.id.version = 1;
  std::strncpy(usetup.name, "VirtualStylus Pen", UINPUT_MAX_NAME_SIZE - 1);

  if (ioctl(fd, UI_DEV_SETUP, &usetup) < 0 ||
      ioctl(fd, UI_DEV_CREATE) < 0) {
    last_error_ = std::string("Sanal kalem cihazı oluşturulamadı: ") +
                  strerror(errno);
    close(fd);
    return false;
  }

  pen_fd_ = fd;
  return true;
}

bool LinuxInputManager::SetupTouchDevice() {
  int fd = OpenUinputNode();
  if (fd < 0) return false;

  ioctl(fd, UI_SET_EVBIT, EV_KEY);
  ioctl(fd, UI_SET_EVBIT, EV_ABS);
  ioctl(fd, UI_SET_EVBIT, EV_SYN);

  ioctl(fd, UI_SET_KEYBIT, BTN_TOUCH);
  ioctl(fd, UI_SET_PROPBIT, INPUT_PROP_DIRECT);

  SetupAbsAxis(fd, ABS_X, 0, kAbsMax, 100);
  SetupAbsAxis(fd, ABS_Y, 0, kAbsMax, 100);
  SetupAbsAxis(fd, ABS_MT_SLOT, 0, kMaxTouchSlots - 1, 0);
  SetupAbsAxis(fd, ABS_MT_TRACKING_ID, 0, 65535, 0);
  SetupAbsAxis(fd, ABS_MT_POSITION_X, 0, kAbsMax, 100);
  SetupAbsAxis(fd, ABS_MT_POSITION_Y, 0, kAbsMax, 100);

  struct uinput_setup usetup;
  std::memset(&usetup, 0, sizeof(usetup));
  usetup.id.bustype = BUS_VIRTUAL;
  usetup.id.vendor = 0x28BD;
  usetup.id.product = 0x5654;  // "VT"
  usetup.id.version = 1;
  std::strncpy(usetup.name, "VirtualStylus Touch", UINPUT_MAX_NAME_SIZE - 1);

  if (ioctl(fd, UI_DEV_SETUP, &usetup) < 0 ||
      ioctl(fd, UI_DEV_CREATE) < 0) {
    close(fd);
    return false;
  }

  touch_fd_ = fd;
  return true;
}

bool LinuxInputManager::SetupKeyboardDevice() {
  int fd = OpenUinputNode();
  if (fd < 0) return false;

  ioctl(fd, UI_SET_EVBIT, EV_KEY);
  ioctl(fd, UI_SET_EVBIT, EV_SYN);

  const int mod_keys[] = {
      KEY_LEFTCTRL, KEY_LEFTSHIFT, KEY_LEFTALT, KEY_LEFTMETA,
  };
  for (int key : mod_keys) {
    ioctl(fd, UI_SET_KEYBIT, key);
  }
  for (int vk = 0; vk <= 255; ++vk) {
    int lk = WindowsVkToLinuxKey(vk);
    if (lk >= 0) {
      ioctl(fd, UI_SET_KEYBIT, lk);
    }
  }

  struct uinput_setup usetup;
  std::memset(&usetup, 0, sizeof(usetup));
  usetup.id.bustype = BUS_VIRTUAL;
  usetup.id.vendor = 0x28BD;
  usetup.id.product = 0x564B;  // "VK"
  usetup.id.version = 1;
  std::strncpy(usetup.name, "VirtualStylus Keyboard", UINPUT_MAX_NAME_SIZE - 1);

  if (ioctl(fd, UI_DEV_SETUP, &usetup) < 0 ||
      ioctl(fd, UI_DEV_CREATE) < 0) {
    close(fd);
    return false;
  }

  kbd_fd_ = fd;
  return true;
}

void LinuxInputManager::Emit(int fd, uint16_t type, uint16_t code, int32_t value) {
  if (fd < 0) return;
  struct input_event ev;
  std::memset(&ev, 0, sizeof(ev));
  ev.type = type;
  ev.code = code;
  ev.value = value;
  ssize_t ignored = write(fd, &ev, sizeof(ev));
  (void)ignored;
}

void LinuxInputManager::Sync(int fd) {
  Emit(fd, EV_SYN, SYN_REPORT, 0);
}

void LinuxInputManager::SetVirtualDesktopBounds(int left,
                                                int top,
                                                int width,
                                                int height) {
  if (width > 0 && height > 0) {
    virt_left_ = left;
    virt_top_ = top;
    virt_width_ = width;
    virt_height_ = height;
    has_virtual_desktop_ = true;
  }
}

void LinuxInputManager::SetTargetMonitorBounds(int left,
                                               int top,
                                               int width,
                                               int height) {
  ClearAllTouches();
  if (width > 0 && height > 0) {
    mon_left_ = left;
    mon_top_ = top;
    mon_width_ = width;
    mon_height_ = height;
    has_target_monitor_ = true;
  } else {
    has_target_monitor_ = false;
  }
}

void LinuxInputManager::ResetTargetMonitor() {
  ClearAllTouches();
  has_target_monitor_ = false;
}

void LinuxInputManager::MapNormalizedToAbs(double x,
                                           double y,
                                           int32_t* abs_x,
                                           int32_t* abs_y) const {
  double nx = ClampDouble(x, 0.0, 1.0);
  double ny = ClampDouble(y, 0.0, 1.0);

  if (has_virtual_desktop_ && has_target_monitor_ && virt_width_ > 0 &&
      virt_height_ > 0) {
    double px = static_cast<double>(mon_left_) + nx * static_cast<double>(mon_width_);
    double py = static_cast<double>(mon_top_) + ny * static_cast<double>(mon_height_);
    nx = ClampDouble((px - static_cast<double>(virt_left_)) /
                         static_cast<double>(virt_width_),
                     0.0, 1.0);
    ny = ClampDouble((py - static_cast<double>(virt_top_)) /
                         static_cast<double>(virt_height_),
                     0.0, 1.0);
  }

  *abs_x = ClampInt(static_cast<int>(nx * kAbsMax + 0.5), 0, kAbsMax);
  *abs_y = ClampInt(static_cast<int>(ny * kAbsMax + 0.5), 0, kAbsMax);
}

bool LinuxInputManager::HandleShortcut(int vk_code, int modifiers) {
  if (kbd_fd_ < 0) return false;
  int main_key = WindowsVkToLinuxKey(vk_code);
  if (main_key < 0) return false;

  const bool ctrl = (modifiers & 1) != 0;
  const bool shift = (modifiers & 2) != 0;
  const bool alt = (modifiers & 4) != 0;
  const bool meta = (modifiers & 8) != 0;

  if (ctrl) Emit(kbd_fd_, EV_KEY, KEY_LEFTCTRL, 1);
  if (shift) Emit(kbd_fd_, EV_KEY, KEY_LEFTSHIFT, 1);
  if (alt) Emit(kbd_fd_, EV_KEY, KEY_LEFTALT, 1);
  if (meta) Emit(kbd_fd_, EV_KEY, KEY_LEFTMETA, 1);
  Emit(kbd_fd_, EV_KEY, static_cast<uint16_t>(main_key), 1);
  Sync(kbd_fd_);

  Emit(kbd_fd_, EV_KEY, static_cast<uint16_t>(main_key), 0);
  if (meta) Emit(kbd_fd_, EV_KEY, KEY_LEFTMETA, 0);
  if (alt) Emit(kbd_fd_, EV_KEY, KEY_LEFTALT, 0);
  if (shift) Emit(kbd_fd_, EV_KEY, KEY_LEFTSHIFT, 0);
  if (ctrl) Emit(kbd_fd_, EV_KEY, KEY_LEFTCTRL, 0);
  Sync(kbd_fd_);
  return true;
}

void LinuxInputManager::ReleaseTouchesOnly() {
  if (touch_fd_ >= 0 && !active_touches_.empty()) {
    for (const auto& entry : active_touches_) {
      int kernel_slot = entry.first - 1;
      Emit(touch_fd_, EV_ABS, ABS_MT_SLOT, kernel_slot);
      Emit(touch_fd_, EV_ABS, ABS_MT_TRACKING_ID, -1);
    }
    Emit(touch_fd_, EV_KEY, BTN_TOUCH, 0);
    Sync(touch_fd_);
  }
  active_touches_.clear();
}

void LinuxInputManager::ClearAllTouches() {
  ReleaseTouchesOnly();
  if (pen_fd_ >= 0 && (pen_in_contact_ || pen_in_range_ || pen_barrel_down_)) {
    if (pen_barrel_down_) {
      Emit(pen_fd_, EV_KEY, BTN_STYLUS, 0);
      pen_barrel_down_ = false;
    }
    if (pen_in_contact_) {
      Emit(pen_fd_, EV_ABS, ABS_PRESSURE, 0);
      Emit(pen_fd_, EV_KEY, BTN_TOUCH, 0);
      pen_in_contact_ = false;
    }
    if (pen_in_range_) {
      Emit(pen_fd_, EV_KEY, pen_is_eraser_ ? BTN_TOOL_RUBBER : BTN_TOOL_PEN, 0);
      pen_in_range_ = false;
      pen_is_eraser_ = false;
    }
    Sync(pen_fd_);
  }
}

bool LinuxInputManager::HandleTouch(int action,
                                    int slot,
                                    int32_t abs_x,
                                    int32_t abs_y,
                                    int active_touch_mask) {
  if (touch_fd_ < 0) return false;
  if (slot < 1 || slot > kMaxTouchSlots) return false;
  if (action == 4) return true;  // Touch doesn't hover

  // Reconcile dropped UP packets using activeTouchMask.
  if (active_touch_mask >= 0) {
    std::vector<int> stale;
    for (const auto& entry : active_touches_) {
      if (entry.first == slot) continue;
      if (((active_touch_mask >> (entry.first - 1)) & 1) == 0) {
        stale.push_back(entry.first);
      }
    }
    for (int s : stale) {
      Emit(touch_fd_, EV_ABS, ABS_MT_SLOT, s - 1);
      Emit(touch_fd_, EV_ABS, ABS_MT_TRACKING_ID, -1);
      active_touches_.erase(s);
    }
  }

  const int kernel_slot = slot - 1;
  if (action == 2 || action == 3) {
    auto it = active_touches_.find(slot);
    if (it != active_touches_.end()) {
      Emit(touch_fd_, EV_ABS, ABS_MT_SLOT, kernel_slot);
      Emit(touch_fd_, EV_ABS, ABS_MT_TRACKING_ID, -1);
      active_touches_.erase(it);
    }
    if (active_touches_.empty()) {
      Emit(touch_fd_, EV_KEY, BTN_TOUCH, 0);
    }
    Sync(touch_fd_);
    return true;
  }

  const bool was_empty = active_touches_.empty();
  Emit(touch_fd_, EV_ABS, ABS_MT_SLOT, kernel_slot);
  if (active_touches_.find(slot) == active_touches_.end()) {
    int32_t tid = next_tracking_id_++;
    if (next_tracking_id_ > 60000) next_tracking_id_ = 1;
    active_touches_[slot] = tid;
    Emit(touch_fd_, EV_ABS, ABS_MT_TRACKING_ID, tid);
  }
  Emit(touch_fd_, EV_ABS, ABS_MT_POSITION_X, abs_x);
  Emit(touch_fd_, EV_ABS, ABS_MT_POSITION_Y, abs_y);
  Emit(touch_fd_, EV_ABS, ABS_X, abs_x);
  Emit(touch_fd_, EV_ABS, ABS_Y, abs_y);
  if (was_empty) {
    Emit(touch_fd_, EV_KEY, BTN_TOUCH, 1);
  }
  Sync(touch_fd_);
  return true;
}

bool LinuxInputManager::HandlePen(int action,
                                  int kind,
                                  int32_t abs_x,
                                  int32_t abs_y,
                                  double pressure,
                                  int pen_buttons,
                                  int tilt_x,
                                  int tilt_y) {
  if (pen_fd_ < 0) return false;

  const bool want_eraser = (kind == 2);
  const bool want_barrel = (pen_buttons & 1) != 0;

  // Switch cleanly between pen tip and eraser tail if flipped.
  if (pen_in_range_ && pen_is_eraser_ != want_eraser) {
    if (pen_in_contact_) {
      Emit(pen_fd_, EV_ABS, ABS_PRESSURE, 0);
      Emit(pen_fd_, EV_KEY, BTN_TOUCH, 0);
      pen_in_contact_ = false;
    }
    Emit(pen_fd_, EV_KEY, pen_is_eraser_ ? BTN_TOOL_RUBBER : BTN_TOOL_PEN, 0);
    Sync(pen_fd_);
    pen_in_range_ = false;
  }

  if (!pen_in_range_) {
    Emit(pen_fd_, EV_KEY, want_eraser ? BTN_TOOL_RUBBER : BTN_TOOL_PEN, 1);
    pen_in_range_ = true;
    pen_is_eraser_ = want_eraser;
  }

  Emit(pen_fd_, EV_ABS, ABS_X, abs_x);
  Emit(pen_fd_, EV_ABS, ABS_Y, abs_y);
  Emit(pen_fd_, EV_ABS, ABS_TILT_X, ClampInt(tilt_x, -90, 90));
  Emit(pen_fd_, EV_ABS, ABS_TILT_Y, ClampInt(tilt_y, -90, 90));

  if (want_barrel != pen_barrel_down_) {
    Emit(pen_fd_, EV_KEY, BTN_STYLUS, want_barrel ? 1 : 0);
    pen_barrel_down_ = want_barrel;
  }

  if (action == 0 || action == 1) {
    int32_t p = ClampInt(
        static_cast<int>(ClampDouble(pressure, 0.0, 1.0) * kPressureMax + 0.5),
        1, kPressureMax);
    Emit(pen_fd_, EV_ABS, ABS_PRESSURE, p);
    if (!pen_in_contact_) {
      Emit(pen_fd_, EV_KEY, BTN_TOUCH, 1);
      pen_in_contact_ = true;
    }
  } else if (action == 2 || action == 3) {
    Emit(pen_fd_, EV_ABS, ABS_PRESSURE, 0);
    if (pen_in_contact_) {
      Emit(pen_fd_, EV_KEY, BTN_TOUCH, 0);
      pen_in_contact_ = false;
    }
    if (action == 3 && pen_in_range_) {
      Emit(pen_fd_, EV_KEY, pen_is_eraser_ ? BTN_TOOL_RUBBER : BTN_TOOL_PEN, 0);
      pen_in_range_ = false;
    }
  } else if (action == 4) {
    Emit(pen_fd_, EV_ABS, ABS_PRESSURE, 0);
    if (pen_in_contact_) {
      Emit(pen_fd_, EV_KEY, BTN_TOUCH, 0);
      pen_in_contact_ = false;
    }
  }

  Sync(pen_fd_);
  return true;
}

bool LinuxInputManager::InjectEvent(int action,
                                    int kind,
                                    double x,
                                    double y,
                                    double pressure,
                                    int pointer_id,
                                    int active_touch_mask,
                                    int /*sequence*/,
                                    int pen_buttons,
                                    int tilt_x,
                                    int tilt_y) {
  if (action == 5) {
    int vk = static_cast<int>(x + 0.5);
    int mods = static_cast<int>(y + 0.5);
    return HandleShortcut(vk, mods);
  }

  int32_t abs_x = 0;
  int32_t abs_y = 0;
  MapNormalizedToAbs(x, y, &abs_x, &abs_y);

  if (kind == 0) {
    return HandleTouch(action, pointer_id, abs_x, abs_y, active_touch_mask);
  }

  if (active_touch_mask == 0 && !active_touches_.empty()) {
    ReleaseTouchesOnly();
  }

  return HandlePen(action, kind, abs_x, abs_y, pressure, pen_buttons, tilt_x,
                   tilt_y);
}
