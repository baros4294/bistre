#include "my_application.h"

#include <cstdint>
#include <cstring>

#include <flutter_linux/flutter_linux.h>

#include "desktop_host_channel.h"
#include "flutter/generated_plugin_registrant.h"
#include "linux_renderer.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  // Non-owning pointer to the view's Flutter engine; cleared on window destroy/dispose.
  FlEngine* engine;
  DesktopHostChannel* host_channel;
  gboolean self_test_mode;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static void teardown_host_channel(MyApplication* self) {
  if (self == nullptr) return;
  if (self->host_channel != nullptr) {
    DesktopHostChannel* channel = self->host_channel;
    self->host_channel = nullptr;
    desktop_host_channel_destroy(channel);
  }
}

// Stop active capture and playback and detach host callbacks when the window is destroyed.
static void window_destroy_cb(GtkWidget* widget, gpointer user_data) {
  (void)widget;
  MyApplication* self = MY_APPLICATION(user_data);
  if (self != nullptr) {
    self->window = nullptr;
    self->engine = nullptr;
    teardown_host_channel(self);
  }
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  if (self != nullptr && self->self_test_mode) {
    return;
  }
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

void my_application_configure_renderer() {
  linux_renderer_configure();
}

static void create_main_window(MyApplication* self) {
  GtkApplication* application = GTK_APPLICATION(self);
  GtkWindow* window = GTK_WINDOW(gtk_application_window_new(application));
  self->window = window;
  gtk_window_set_default_size(window, 1280, 720);

  // The product name, not the binary's.
  gtk_window_set_title(window, "Bistre");
  GdkGeometry min_hints{};
  min_hints.min_width = 420;
  min_hints.min_height = 480;
  gtk_window_set_geometry_hints(window, nullptr, &min_hints, GDK_HINT_MIN_SIZE);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);
  fl_dart_project_set_enable_impeller(project, linux_renderer_should_enable_impeller());

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // The window opens on the app's paper colour (day theme `bgCanvas`, as the Windows
  // frame does), never a black flash before the first frame; night when GTK prefers dark.
  gboolean prefer_dark = FALSE;
  GtkSettings* gtk_settings = gtk_settings_get_default();
  if (gtk_settings != nullptr) {
    g_object_get(gtk_settings, "gtk-application-prefer-dark-theme", &prefer_dark, nullptr);
  }
  gdk_rgba_parse(&background_color, prefer_dark ? "#19120D" : "#F6EFE2");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb), self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  teardown_host_channel(self);
  self->engine = fl_view_get_engine(view);
  self->host_channel = desktop_host_channel_attach(window, view, self->engine);
  g_signal_connect(window, "destroy", G_CALLBACK(window_destroy_cb), self);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // Single-instance D-Bus activation: restore and focus the existing primary window.
  if (self->window != nullptr) {
    gtk_widget_show(GTK_WIDGET(self->window));
    gtk_window_deiconify(self->window);
    gtk_window_present(self->window);
    return;
  }

  create_main_window(self);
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
    g_warning("Failed to register: %s", error != nullptr ? error->message : "unknown");
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  teardown_host_channel(self);
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  self->window = nullptr;
  self->engine = nullptr;
  teardown_host_channel(self);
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
  (void)self;
}

static gchar* build_scoped_app_id() {
  const gchar* data_dir = g_getenv("BISTRE_DATA_DIR");
  if (data_dir == nullptr) return nullptr;
  while (*data_dir == ' ' || *data_dir == '\t') ++data_dir;
  gsize len = std::strlen(data_dir);
  while (len > 0 && (data_dir[len - 1] == ' ' || data_dir[len - 1] == '\t')) {
    --len;
  }
  while (len > 1 && data_dir[len - 1] == '/') --len;
  if (len == 0) return nullptr;
  uint64_t hash = 14695981039346656037ULL;
  for (gsize i = 0; i < len; ++i) {
    hash ^= static_cast<unsigned char>(data_dir[i]);
    hash *= 1099511628211ULL;
  }
  return g_strdup_printf("%s.d%016" G_GINT64_MODIFIER "x",
                         APPLICATION_ID,
                         static_cast<guint64>(hash));
}

MyApplication* my_application_new(gboolean headless_self_test) {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file.
  g_set_prgname(APPLICATION_ID);

  const gboolean self_test_mode =
      headless_self_test || linux_renderer_is_env_truthy(g_getenv("BISTRE_SELF_TEST"));

#if GLIB_CHECK_VERSION(2, 74, 0)
  GApplicationFlags flags = G_APPLICATION_DEFAULT_FLAGS;
#else
  GApplicationFlags flags = G_APPLICATION_FLAGS_NONE;
#endif
  if (self_test_mode) {
    flags = static_cast<GApplicationFlags>(flags | G_APPLICATION_NON_UNIQUE);
  }
  // Scope single-instance D-Bus ID per BISTRE_DATA_DIR when overridden.
  g_autofree gchar* scoped_app_id = build_scoped_app_id();
  const gchar* app_id = scoped_app_id != nullptr ? scoped_app_id : APPLICATION_ID;
  MyApplication* app = MY_APPLICATION(g_object_new(
      my_application_get_type(), "application-id", app_id, "flags", flags,
      nullptr));
  app->self_test_mode = self_test_mode;
  return app;
}
