#ifndef RUNNER_HOST_MEDIA_H_
#define RUNNER_HOST_MEDIA_H_

#include <glib.h>

// Callbacks emitted on the GTK main loop during local media playback.
struct HostMediaCallbacks {
  void (*on_progress)(gint64 position_ms,
                      gint64 duration_ms,
                      gboolean is_playing,
                      gpointer user_data) = nullptr;
  void (*on_completed)(gint64 duration_ms, gpointer user_data) = nullptr;
  void (*on_failed)(const gchar* message, gpointer user_data) = nullptr;
  gpointer user_data = nullptr;
};

// Result callback invoked on the GTK main loop when an async audio probe finishes.
typedef void (*HostMediaProbeCallback)(gboolean ok,
                                       gint64 duration_ms,
                                       const gdouble* peaks,
                                       gsize peak_count,
                                       const gchar* error_message,
                                       gpointer user_data);

// Plays one local sound or video file at a time with GStreamer's `playbin`.
// GStreamer is loaded when first needed, so Bistre starts without linking it.
void host_media_init(const HostMediaCallbacks* callbacks);
gboolean host_media_play(const gchar* path,
                         gint64 start_position_ms,
                         gdouble playback_rate);
gboolean host_media_pause();
gboolean host_media_resume();
gboolean host_media_seek(gint64 position_ms);
gboolean host_media_set_rate(gdouble rate);
void host_media_stop();

// Decodes duration and normalized amplitude waveform peaks off the UI thread.
void host_media_probe_async(const gchar* path,
                            gint bar_count,
                            HostMediaProbeCallback callback,
                            gpointer user_data);

#endif  // RUNNER_HOST_MEDIA_H_
