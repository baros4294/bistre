#ifndef RUNNER_HOST_MIC_H_
#define RUNNER_HOST_MIC_H_

#include <glib.h>

// Captures 16 kHz mono 16-bit signed LE PCM via `pw-record`, `parec`, or `arecord` on a
// dedicated background reader thread and streams Base64 chunks back on the GTK main loop.
void host_mic_set_callback(void (*on_chunk)(const gchar* base64, gpointer user_data),
                           gpointer user_data);
gboolean host_mic_start(const gchar** error_code_out, gchar** error_detail_out);
void host_mic_stop();

#endif  // RUNNER_HOST_MIC_H_
