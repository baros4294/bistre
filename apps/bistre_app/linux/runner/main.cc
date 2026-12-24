#include "my_application.h"

#ifdef __GLIBC__
#include <malloc.h>
#endif

int main(int argc, char** argv) {
#ifdef __GLIBC__
  // Bound glibc per-thread malloc arenas so 30+ GTK/Flutter/Mesa worker threads
  // do not retain dozens of 64 MiB virtual/RSS arenas while idle.
  mallopt(M_ARENA_MAX, 2);
#endif
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
