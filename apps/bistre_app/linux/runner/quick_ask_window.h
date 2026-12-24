#ifndef RUNNER_QUICK_ASK_WINDOW_H_
#define RUNNER_QUICK_ASK_WINDOW_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Callback invoked when the floating Quick Ask window requests opening a thread in the main window.
typedef void (*QuickAskOpenInMainCb)(const gchar* thread_id, gpointer user_data);

// Callback invoked when Quick Ask forwards draft text or attachments to the active main-window
// chat without hiding Quick Ask or stealing window focus.
typedef gboolean (*QuickAskSendToMainCb)(FlValue* payload, gpointer user_data);

struct QuickAskScreenshotState;

struct QuickAskLinuxWindow {
  GtkWindow* window = nullptr;
  FlView* view = nullptr;
  FlMethodChannel* channel = nullptr;
  GtkNativeDialog* active_dialog = nullptr;
  FlMethodCall* active_dialog_call = nullptr;
  QuickAskScreenshotState* active_screenshot = nullptr;
  gint suppress_auto_hide_depth = 0;
  gboolean pinned = FALSE;
  gboolean first_frame_ready = FALSE;
  gboolean pending_show = FALSE;
  gboolean shutting_down = FALSE;
  gchar* pending_activation_token = nullptr;
  QuickAskOpenInMainCb on_open_in_main = nullptr;
  QuickAskSendToMainCb on_send_to_main = nullptr;
  gpointer user_data = nullptr;
};

// Creates the always-on-top floating Quick Ask GTK window with its own FlView (`--quick-ask`).
QuickAskLinuxWindow* quick_ask_linux_create(GtkApplication* app,
                                            char** base_dart_args,
                                            QuickAskOpenInMainCb on_open_in_main,
                                            QuickAskSendToMainCb on_send_to_main,
                                            gpointer user_data);

// Shows and focuses the floating Quick Ask window without touching the main window.
void quick_ask_linux_show(QuickAskLinuxWindow* qa, const gchar* activation_token);

// Hides the floating Quick Ask window, returning focus to the previously active app.
void quick_ask_linux_hide(QuickAskLinuxWindow* qa);

// Destroys the floating Quick Ask window and releases all resources cleanly.
void quick_ask_linux_destroy(QuickAskLinuxWindow* qa);

#endif  // RUNNER_QUICK_ASK_WINDOW_H_
