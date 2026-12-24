#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include <algorithm>
#include <cstdlib>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "linux_input.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlMethodChannel* pen_channel;
  LinuxInputManager* input_manager;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

namespace {

std::string DetectSessionType() {
  const char* xdg = std::getenv("XDG_SESSION_TYPE");
  if (xdg && xdg[0] != '\0') {
    std::string s(xdg);
    for (size_t i = 0; i < s.size(); ++i) {
      if (s[i] >= 'A' && s[i] <= 'Z') {
        s[i] = static_cast<char>(s[i] - 'A' + 'a');
      }
    }
    return s;
  }
  const char* wayland = std::getenv("WAYLAND_DISPLAY");
  if (wayland && wayland[0] != '\0') return "wayland";
  const char* display = std::getenv("DISPLAY");
  if (display && display[0] != '\0') return "x11";
  return "unknown";
}

std::string GetDisplayEnv() {
  const char* display = std::getenv("DISPLAY");
  if (display && display[0] != '\0') return std::string(display);
  return ":0";
}

int ReadIntArg(FlValue* map, const char* key, int default_val) {
  if (!map || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) return default_val;
  FlValue* val = fl_value_lookup_string(map, key);
  if (!val) return default_val;
  if (fl_value_get_type(val) == FL_VALUE_TYPE_INT) {
    return static_cast<int>(fl_value_get_int(val));
  }
  if (fl_value_get_type(val) == FL_VALUE_TYPE_FLOAT) {
    return static_cast<int>(fl_value_get_float(val));
  }
  return default_val;
}

double ReadDoubleArg(FlValue* map, const char* key, double default_val) {
  if (!map || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) return default_val;
  FlValue* val = fl_value_lookup_string(map, key);
  if (!val) return default_val;
  if (fl_value_get_type(val) == FL_VALUE_TYPE_FLOAT) {
    return fl_value_get_float(val);
  }
  if (fl_value_get_type(val) == FL_VALUE_TYPE_INT) {
    return static_cast<double>(fl_value_get_int(val));
  }
  return default_val;
}

FlValue* BuildLinuxStatusValue(LinuxInputManager* mgr) {
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(
      map, "uinputReady", fl_value_new_bool(mgr && mgr->IsReady()));
  fl_value_set_string_take(
      map, "uinputError",
      fl_value_new_string(mgr ? mgr->LastError().c_str() : "Input not initialized"));
  const std::string session = DetectSessionType();
  fl_value_set_string_take(
      map, "sessionType", fl_value_new_string(session.c_str()));
  const std::string display = GetDisplayEnv();
  fl_value_set_string_take(
      map, "displayEnv", fl_value_new_string(display.c_str()));
  return map;
}

struct LinuxMonitorEntry {
  int left;
  int top;
  int width;
  int height;
  int hz;
  bool is_primary;
  std::string device_name;
  std::string friendly_name;
};

FlValue* BuildMonitorsValue(LinuxInputManager* mgr) {
  std::vector<LinuxMonitorEntry> entries;
  GdkDisplay* display = gdk_display_get_default();
  if (display) {
    int count = gdk_display_get_n_monitors(display);
    int min_l = 0;
    int min_t = 0;
    int max_r = 0;
    int max_b = 0;
    bool have_bounds = false;

    for (int i = 0; i < count; ++i) {
      GdkMonitor* mon = gdk_display_get_monitor(display, i);
      if (!mon) continue;
      GdkRectangle geom;
      gdk_monitor_get_geometry(mon, &geom);
      int scale = gdk_monitor_get_scale_factor(mon);
      if (scale < 1) scale = 1;

      LinuxMonitorEntry e;
      e.left = geom.x * scale;
      e.top = geom.y * scale;
      e.width = geom.width * scale;
      e.height = geom.height * scale;
      int mhz = gdk_monitor_get_refresh_rate(mon);
      e.hz = (mhz >= 20000) ? (mhz + 500) / 1000 : 60;
      e.is_primary = gdk_monitor_is_primary(mon) != FALSE;
      e.device_name = "LINUX_MONITOR_" + std::to_string(i + 1);
      const char* model = gdk_monitor_get_model(mon);
      e.friendly_name = (model && model[0] != '\0') ? std::string(model) : "";

      if (e.width > 0 && e.height > 0) {
        if (!have_bounds) {
          min_l = e.left;
          min_t = e.top;
          max_r = e.left + e.width;
          max_b = e.top + e.height;
          have_bounds = true;
        } else {
          min_l = std::min(min_l, e.left);
          min_t = std::min(min_t, e.top);
          max_r = std::max(max_r, e.left + e.width);
          max_b = std::max(max_b, e.top + e.height);
        }
        entries.push_back(e);
      }
    }

    if (have_bounds && mgr) {
      mgr->SetVirtualDesktopBounds(min_l, min_t, max_r - min_l, max_b - min_t);
    }
  }

  std::sort(entries.begin(), entries.end(),
            [](const LinuxMonitorEntry& a, const LinuxMonitorEntry& b) {
              if (a.is_primary != b.is_primary) return a.is_primary;
              if (a.left != b.left) return a.left < b.left;
              return a.top < b.top;
            });

  FlValue* list = fl_value_new_list();
  for (size_t i = 0; i < entries.size(); ++i) {
    const LinuxMonitorEntry& m = entries[i];
    FlValue* map = fl_value_new_map();
    fl_value_set_string_take(map, "index",
                             fl_value_new_int(static_cast<int64_t>(i)));
    fl_value_set_string_take(map, "deviceName",
                             fl_value_new_string(m.device_name.c_str()));
    fl_value_set_string_take(map, "friendlyName",
                             fl_value_new_string(m.friendly_name.c_str()));
    fl_value_set_string_take(map, "left", fl_value_new_int(m.left));
    fl_value_set_string_take(map, "top", fl_value_new_int(m.top));
    fl_value_set_string_take(map, "width", fl_value_new_int(m.width));
    fl_value_set_string_take(map, "height", fl_value_new_int(m.height));
    fl_value_set_string_take(map, "hz", fl_value_new_int(m.hz));
    fl_value_set_string_take(map, "isPrimary", fl_value_new_bool(m.is_primary));
    fl_value_append_take(list, map);
  }
  return list;
}

int QueryPrimaryRefreshRate() {
  GdkDisplay* display = gdk_display_get_default();
  if (!display) return 60;
  GdkMonitor* mon = gdk_display_get_primary_monitor(display);
  if (!mon && gdk_display_get_n_monitors(display) > 0) {
    mon = gdk_display_get_monitor(display, 0);
  }
  if (!mon) return 60;
  int mhz = gdk_monitor_get_refresh_rate(mon);
  return (mhz >= 20000) ? (mhz + 500) / 1000 : 60;
}

static void pen_method_call_cb(FlMethodChannel* /*channel*/,
                               FlMethodCall* method_call,
                               gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  g_autoptr(FlMethodResponse) response = nullptr;

  if (g_strcmp0(method, "getLinuxStatus") == 0) {
    FlValue* val = BuildLinuxStatusValue(self->input_manager);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
    fl_value_unref(val);
  } else if (g_strcmp0(method, "reinitLinuxInput") == 0) {
    if (self->input_manager) {
      self->input_manager->Init();
    }
    FlValue* val = BuildLinuxStatusValue(self->input_manager);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
    fl_value_unref(val);
  } else if (g_strcmp0(method, "getMonitors") == 0) {
    FlValue* val = BuildMonitorsValue(self->input_manager);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
    fl_value_unref(val);
  } else if (g_strcmp0(method, "setTargetMonitor") == 0) {
    if (self->input_manager) {
      if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
        int left = ReadIntArg(args, "left", 0);
        int top = ReadIntArg(args, "top", 0);
        int width = ReadIntArg(args, "width", 0);
        int height = ReadIntArg(args, "height", 0);
        self->input_manager->SetTargetMonitorBounds(left, top, width, height);
      } else {
        self->input_manager->ResetTargetMonitor();
      }
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "getDisplayRefreshRate") == 0) {
    FlValue* val = fl_value_new_int(QueryPrimaryRefreshRate());
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
    fl_value_unref(val);
  } else if (g_strcmp0(method, "clearTouches") == 0) {
    if (self->input_manager) {
      self->input_manager->ClearAllTouches();
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "injectPenEvent") == 0) {
    if (self->input_manager && self->input_manager->IsReady() &&
        args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      int action = ReadIntArg(args, "action", 1);
      int kind = ReadIntArg(args, "kind", 1);
      double x = ReadDoubleArg(args, "x", 0.0);
      double y = ReadDoubleArg(args, "y", 0.0);
      double pressure = ReadDoubleArg(args, "pressure", 0.0);
      int pointer_id = ReadIntArg(args, "pointerId", 1);
      int active_touch_mask = ReadIntArg(args, "activeTouchMask", -1);
      int sequence = ReadIntArg(args, "sequence", -1);
      int pen_buttons = ReadIntArg(args, "penButtons", 0);
      int tilt_x = ReadIntArg(args, "tiltX", 0);
      int tilt_y = ReadIntArg(args, "tiltY", 0);
      self->input_manager->InjectEvent(action, kind, x, y, pressure, pointer_id,
                                       active_touch_mask, sequence, pen_buttons,
                                       tilt_x, tilt_y);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  fl_method_call_respond(method_call, response, &error);
}

}  // namespace

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "VirtualStylus");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "VirtualStylus");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  if (!self->input_manager) {
    self->input_manager = new LinuxInputManager();
    self->input_manager->Init();
  }

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_clear_object(&self->pen_channel);
  self->pen_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "com.virtualstylus/pen", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->pen_channel, pen_method_call_cb, self, nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  if (self->input_manager) {
    self->input_manager->Shutdown();
  }
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_object(&self->pen_channel);
  if (self->input_manager) {
    delete self->input_manager;
    self->input_manager = nullptr;
  }
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  self->pen_channel = nullptr;
  self->input_manager = nullptr;
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
