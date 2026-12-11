#include <stdlib.h>

#include "my_application.h"

int main(int argc, char** argv) {
  // WebKitGTK 2.42+ DMA-BUF hardware renderer frequently paints a blank/transparent
  // surface inside GTK3 GtkOverlay over Flutter's GL/Impeller FlView on Wayland.
  // Respect an explicit user override (overwrite = 0).
  setenv("WEBKIT_DISABLE_DMABUF_RENDERER", "1", 0);
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
