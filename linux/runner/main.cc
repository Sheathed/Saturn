#include <stdlib.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif

#include "my_application.h"

int main(int argc, char** argv) {
#ifdef __GLIBC__
  // Cap glibc per-thread malloc arenas so freed Flutter/Skia and Rust audio
  // buffers don't remain parked across 7+ separate arenas inflating RSS.
  mallopt(M_ARENA_MAX, 2);
#endif
  // WebKitGTK 2.42+ DMA-BUF hardware renderer frequently paints blank inside
  // GTK3 overlays over Flutter's GL/Impeller FlView on AMD/NVIDIA.
  // Respect an explicit user override (overwrite = 0).
  setenv("WEBKIT_DISABLE_DMABUF_RENDERER", "1", 0);
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
