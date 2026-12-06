#include "my_application.h"

#include <flutter_linux/flutter_linux.h>

#include <cstring>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// The app icon (linux/packaging/icons, installed into the bundle's data/icons).
//
// A package puts the icons and dev.localdrop.localdrop.desktop under /usr/share and
// the desktop finds both by name. A bundle or an AppImage run as it is has neither:
// the window gets the icon from the files next to the executable (X11 shows it),
// and the desktop entry and icons are copied into ~/.local/share, since docks and
// Wayland compositors take the icon only from the .desktop file matching the
// application ID.

static const int kIconSizes[] = {16, 24, 32, 48, 64, 128, 256, 512};

// The bundle's data/icons, or null.
static gchar* bundle_icons_dir() {
  g_autofree gchar* exe = g_file_read_link("/proc/self/exe", nullptr);
  if (exe == nullptr) return nullptr;
  g_autofree gchar* dir = g_path_get_dirname(exe);
  gchar* icons = g_build_filename(dir, "data", "icons", nullptr);
  if (!g_file_test(icons, G_FILE_TEST_IS_DIR)) {
    g_free(icons);
    return nullptr;
  }
  return icons;
}

static gchar* icon_file(const gchar* icons, int size) {
  g_autofree gchar* dim = g_strdup_printf("%dx%d", size, size);
  g_autofree gchar* name = g_strconcat(APPLICATION_ID, ".png", nullptr);
  return g_build_filename(icons, "hicolor", dim, "apps", name, nullptr);
}

// Writes [contents] to [path] unless it already holds exactly that.
static void write_if_changed(const gchar* path, const gchar* contents,
                             gsize length) {
  g_autofree gchar* old = nullptr;
  gsize old_length = 0;
  if (g_file_get_contents(path, &old, &old_length, nullptr) &&
      old_length == length && memcmp(old, contents, length) == 0) {
    return;
  }
  g_autofree gchar* dir = g_path_get_dirname(path);
  g_mkdir_with_parents(dir, 0755);
  g_autoptr(GError) error = nullptr;
  if (!g_file_set_contents(path, contents, length, &error)) {
    g_warning("Desktop integration: %s", error->message);
  }
}

// Quotes a path for a desktop entry's Exec key.
static gchar* exec_quote(const gchar* path) {
  GString* out = g_string_new("\"");
  for (const gchar* c = path; *c != '\0'; c++) {
    if (*c == '"' || *c == '`' || *c == '$' || *c == '\\') {
      g_string_append_c(out, '\\');
    }
    g_string_append_c(out, *c);
  }
  g_string_append_c(out, '"');
  return g_string_free(out, FALSE);
}

// Copies the desktop entry (Exec pointing at this copy of the app) and the icons
// into ~/.local/share, unless a package installed them.
static void integrate_desktop(const gchar* icons) {
  g_autofree gchar* desktop_name = g_strconcat(APPLICATION_ID, ".desktop", nullptr);
  const gchar* const* system_dirs = g_get_system_data_dirs();
  for (int i = 0; system_dirs[i] != nullptr; i++) {
    g_autofree gchar* installed =
        g_build_filename(system_dirs[i], "applications", desktop_name, nullptr);
    if (g_file_test(installed, G_FILE_TEST_EXISTS)) return;
  }
  if (g_getenv("FLATPAK_ID") != nullptr || g_getenv("SNAP") != nullptr) return;

  // An AppImage runs from a temporary mount: the entry starts the AppImage itself.
  const gchar* appimage = g_getenv("APPIMAGE");
  g_autofree gchar* exe = appimage != nullptr
                              ? g_strdup(appimage)
                              : g_file_read_link("/proc/self/exe", nullptr);
  if (exe == nullptr) return;

  g_autofree gchar* template_path = g_build_filename(
      icons, "..", desktop_name, nullptr);
  g_autofree gchar* entry = nullptr;
  if (!g_file_get_contents(template_path, &entry, nullptr, nullptr)) return;
  g_autofree gchar* quoted = exec_quote(exe);
  g_autofree gchar* exec_line = g_strconcat("Exec=", quoted, nullptr);
  g_auto(GStrv) lines = g_strsplit(entry, "\n", -1);
  for (int i = 0; lines[i] != nullptr; i++) {
    if (g_str_has_prefix(lines[i], "Exec=")) {
      g_free(lines[i]);
      lines[i] = g_strdup(exec_line);
    }
  }
  g_autofree gchar* text = g_strjoinv("\n", lines);

  const gchar* data = g_get_user_data_dir();
  g_autofree gchar* user_icons = g_build_filename(data, "icons", nullptr);
  for (int size : kIconSizes) {
    g_autofree gchar* from = icon_file(icons, size);
    g_autofree gchar* to = icon_file(user_icons, size);
    g_autofree gchar* bytes = nullptr;
    gsize length = 0;
    if (g_file_get_contents(from, &bytes, &length, nullptr)) {
      write_if_changed(to, bytes, length);
    }
  }
  g_autofree gchar* entry_path =
      g_build_filename(data, "applications", desktop_name, nullptr);
  write_if_changed(entry_path, text, strlen(text));
}

static void set_app_icon() {
  g_autofree gchar* icons = bundle_icons_dir();
  if (icons != nullptr) {
    gtk_icon_theme_append_search_path(gtk_icon_theme_get_default(), icons);
    // The files themselves, so the window has the icon even where the theme
    // lookup misses it.
    GList* list = nullptr;
    for (int size : kIconSizes) {
      g_autofree gchar* path = icon_file(icons, size);
      GdkPixbuf* pixbuf = gdk_pixbuf_new_from_file(path, nullptr);
      if (pixbuf != nullptr) list = g_list_append(list, pixbuf);
    }
    if (list != nullptr) {
      gtk_window_set_default_icon_list(list);
      g_list_free_full(list, g_object_unref);
    } else {
      gtk_window_set_default_icon_name(APPLICATION_ID);
    }
#ifdef NDEBUG
    // Not from `flutter run`: the entry would point at a debug build.
    integrate_desktop(icons);
#endif
  } else {
    gtk_window_set_default_icon_name(APPLICATION_ID);
  }
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  set_app_icon();

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  gtk_window_set_default_size(window, 1280, 720);

  // If you want to use a header bar, uncomment the following lines.
  // Header bars are commonly used in GNOME based desktop environments and
  // allow additional widgets to be added to the title bar.
  // See https://docs.gtk.org/gtk3/class.HeaderBar.html
  // GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  // gtk_widget_show(GTK_WIDGET(header_bar));
  // gtk_header_bar_set_show_close_button(header_bar, TRUE);
  // gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));

  gtk_window_set_title(window, "LocalDrop");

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
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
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

static void my_application_init(MyApplication* self) {}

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
