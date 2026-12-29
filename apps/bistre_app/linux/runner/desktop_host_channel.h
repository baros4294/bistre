#ifndef RUNNER_DESKTOP_HOST_CHANNEL_H_
#define RUNNER_DESKTOP_HOST_CHANNEL_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

struct DesktopHostChannel;

// Creates and binds the `bistre/desktop_host` method channel, drag-and-drop
// target, file/portal dialog state, clipboard picture copy, and media/mic hooks.
DesktopHostChannel* desktop_host_channel_attach(GtkWindow* window,
                                                FlView* view,
                                                FlEngine* engine);

// Detaches all native callbacks, dismisses any open native portal dialog with a
// clean reply, cancels pending idle callbacks, stops media/mic capture, and
// frees the channel state. Safe to call multiple times or with nullptr.
void desktop_host_channel_destroy(DesktopHostChannel* channel);

#endif  // RUNNER_DESKTOP_HOST_CHANNEL_H_
