#ifndef RUNNER_DESKTOP_HOST_DIALOGS_H_
#define RUNNER_DESKTOP_HOST_DIALOGS_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

#include "desktop_host_raii.h"

namespace bistre_linux {

struct DesktopHostDialogState {
  ScopedGObject<GtkNativeDialog> active_dialog;
  ScopedGObject<FlMethodCall> active_call;
  gulong response_handler_id = 0;
};

// Opens a parent-attached async native portal file/folder chooser.
void desktop_host_dialog_start(DesktopHostDialogState* state,
                               GtkWindow* window,
                               FlMethodCall* call,
                               FlValue* args,
                               GtkFileChooserAction action);

// Cancels any active native dialog and replies cleanly to its pending method call.
void desktop_host_dialog_cancel(DesktopHostDialogState* state);

// Copies RGBA pixel bytes from `args` onto the GTK clipboard as an image.
FlMethodResponse* desktop_host_copy_picture(FlValue* args);

// Extracts up to kMaxDroppedFiles local regular file paths from a GTK drag payload.
// Caller owns the returned FlValue list reference.
FlValue* desktop_host_extract_dropped_files(GtkSelectionData* data, guint* out_count);

}  // namespace bistre_linux

#endif  // RUNNER_DESKTOP_HOST_DIALOGS_H_
