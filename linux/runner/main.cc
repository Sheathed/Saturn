#include <stdlib.h>

#include "my_application.h"

int main(int argc, char** argv) {
  // Flutter 3.51+ renders FlView into a Wayland wl_subsurface that Wayland
  // composites above GTK3 GtkOverlay widgets, hiding webview_all_linux inline
  // WebViews. Default to X11/XWayland (GPU FlViewRendererOpenGL) so WebViews
  // render inline inside Flutter dialogs with proper positioning & minimize.
  // Respect an explicit user override (overwrite = 0).
  setenv("GDK_BACKEND", "x11", 0);
  // WebKitGTK 2.42+ DMA-BUF hardware renderer frequently paints blank inside
  // GTK3 overlays over Flutter's GL/Impeller FlView on AMD/NVIDIA.
  setenv("WEBKIT_DISABLE_DMABUF_RENDERER", "1", 0);
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
