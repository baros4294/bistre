#include "my_application.h"

#include <cstdlib>
#include <cstring>

#ifdef __GLIBC__
#include <malloc.h>
#endif

int main(int argc, char** argv) {
#ifdef __GLIBC__
  // Bound glibc per-thread malloc arenas and disable dynamic mmap-threshold growth so
  // large startup buffers return to the OS immediately instead of inflating idle RSS.
  mallopt(M_ARENA_MAX, 2);
  mallopt(M_MMAP_THRESHOLD, 128 * 1024);
  mallopt(M_TRIM_THRESHOLD, 128 * 1024);
#endif
  gboolean headless_self_test = FALSE;
  for (int i = 1; i < argc; ++i) {
    if (argv[i] != nullptr && std::strcmp(argv[i], "--self-test") == 0) {
      headless_self_test = TRUE;
      break;
    }
  }
  // Cap Mesa llvmpipe software rasterizer worker threads when unset (ignored on hardware GPUs)
  // so headless/VM sessions do not spawn one LLVM JIT + tile worker per host CPU core.
  setenv("LP_NUM_THREADS", "2", 0);
  my_application_configure_renderer();
  g_autoptr(MyApplication) app = my_application_new(headless_self_test);
  return g_application_run(G_APPLICATION(app), argc, argv);
}
