#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <webkit2/webkit2.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif
#ifdef GDK_WINDOWING_WAYLAND
#include <gdk/gdkwayland.h>
#endif

#include "flutter/generated_plugin_registrant.h"
#include <gio/gio.h>

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static void webview_proxy_method_call_cb(FlMethodChannel* channel,
                                         FlMethodCall* call,
                                         gpointer user_data) {
  (void)channel;
  (void)user_data;
  if (g_strcmp0(fl_method_call_get_name(call), "configure") != 0) {
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    fl_method_call_respond(call, response, nullptr);
    return;
  }
  FlValue* args = fl_method_call_get_args(call);
  FlValue* address_value = fl_value_lookup_string(args, "address");
  const gchar* address = address_value != nullptr &&
      fl_value_get_type(address_value) == FL_VALUE_TYPE_STRING
      ? fl_value_get_string(address_value) : nullptr;
  FlValue* user_value = fl_value_lookup_string(args, "username");
  const gchar* username = user_value != nullptr &&
      fl_value_get_type(user_value) == FL_VALUE_TYPE_STRING
      ? fl_value_get_string(user_value) : nullptr;
  FlValue* pass_value = fl_value_lookup_string(args, "password");
  const gchar* password = pass_value != nullptr &&
      fl_value_get_type(pass_value) == FL_VALUE_TYPE_STRING
      ? fl_value_get_string(pass_value) : "";
  WebKitWebContext* context = webkit_web_context_get_default();
  if (address == nullptr || address[0] == '\0') {
    webkit_web_context_set_network_proxy_settings(
        context, WEBKIT_NETWORK_PROXY_MODE_DEFAULT, nullptr);
  } else {
    gchar* proxy_uri = nullptr;
    if (username != nullptr && username[0] != '\0') {
      gchar* esc_user = g_uri_escape_string(username, nullptr, FALSE);
      gchar* esc_pass = g_uri_escape_string(password != nullptr ? password : "", nullptr, FALSE);
      proxy_uri = g_strdup_printf("http://%s:%s@%s", esc_user, esc_pass, address);
      g_free(esc_user);
      g_free(esc_pass);
    } else {
      proxy_uri = g_strdup_printf("http://%s", address);
    }
    const gchar* bypass[] = {"localhost", "127.0.0.1", "::1", nullptr};
    WebKitNetworkProxySettings* proxy =
        webkit_network_proxy_settings_new(proxy_uri, bypass);
    webkit_web_context_set_network_proxy_settings(
        context, WEBKIT_NETWORK_PROXY_MODE_CUSTOM, proxy);
    webkit_network_proxy_settings_free(proxy);
    g_free(proxy_uri);
  }
  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  fl_method_call_respond(call, response, nullptr);
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView *view)
{
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Keep the Flutter surface scaled to the window when the screen scale changes.
//
// On Wayland, Flutter 3.50 draws through a subsurface (`FlViewRendererSubsurface`)
// and reports its pixel scale to the compositor once when creating the subsurface.
// GTK 3 often creates the window at scale 1 and switches to the real HiDPI /
// fractional scale a moment later (or when moving between differently scaled
// monitors), causing the frame to render at the wrong size.
// Workaround for https://github.com/flutter/flutter/issues/196476.
// Does nothing on X11 or once Flutter ships a native fix (no such widget class).
static const char kSubsurfaceRenderer[] = "FlViewRendererSubsurface";
static const char kRebuildPending[] = "saturn-subsurface-rebuild-pending";

static void find_subsurface_renderer(GtkWidget* widget, gpointer found) {
  GtkWidget** result = static_cast<GtkWidget**>(found);
  if (*result != nullptr) {
    return;
  }
  if (g_strcmp0(G_OBJECT_TYPE_NAME(widget), kSubsurfaceRenderer) == 0) {
    *result = widget;
    return;
  }
  if (GTK_IS_CONTAINER(widget)) {
    gtk_container_forall(GTK_CONTAINER(widget), find_subsurface_renderer,
                         found);
  }
}

static gboolean rebuild_subsurface_cb(gpointer user_data) {
  GtkWidget* view = GTK_WIDGET(user_data);

  GtkWidget* renderer = nullptr;
  find_subsurface_renderer(view, &renderer);
  if (renderer != nullptr && gtk_widget_get_realized(renderer)) {
    // FlView starts the engine when the renderer is realized, and that must
    // happen only once: block that handler during the re-realize.
    const GSignalMatchType match =
        static_cast<GSignalMatchType>(G_SIGNAL_MATCH_ID | G_SIGNAL_MATCH_DATA);
    const guint realize = g_signal_lookup("realize", GTK_TYPE_WIDGET);
    const guint blocked = g_signal_handlers_block_matched(
        renderer, match, realize, 0, nullptr, nullptr, view);

    // If that handler is not present, this Flutter version starts the engine
    // differently; leave the window untouched to avoid starting it twice.
    if (blocked > 0) {
      const gboolean was_mapped = gtk_widget_get_mapped(renderer);
      gtk_widget_unrealize(renderer);
      if (was_mapped) {
        gtk_widget_map(renderer);
      } else {
        gtk_widget_realize(renderer);
      }

      g_signal_handlers_unblock_matched(renderer, match, realize, 0, nullptr,
                                        nullptr, view);
    }
  }

  g_object_set_data(G_OBJECT(view), kRebuildPending, nullptr);
  return G_SOURCE_REMOVE;
}

static void scale_factor_changed_cb(GObject* view,
                                    GParamSpec* pspec,
                                    gpointer user_data) {
  (void)pspec;
  (void)user_data;
  if (g_object_get_data(view, kRebuildPending) != nullptr) {
    return;
  }
  g_object_set_data(G_OBJECT(view), kRebuildPending, GINT_TO_POINTER(1));
  g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, rebuild_subsurface_cb,
                  g_object_ref(view), g_object_unref);
}

#ifndef WINDOW_TITLE
#define WINDOW_TITLE "Saturn"
#endif

#ifndef APP_ICON_ASSET
#define APP_ICON_ASSET "assets/icon.png"
#endif

#ifdef GDK_WINDOWING_WAYLAND
struct WaylandOverlayReparentData {
  GtkWidget* overlay;
  GtkWidget* child;
  GtkWindow* main_window;
  gint x;
  gint y;
  gint width;
  gint height;
};

static gboolean is_window_minimized(GtkWindow* window) {
  GdkWindow* gdk_win = gtk_widget_get_window(GTK_WIDGET(window));
  if (gdk_win == nullptr) return TRUE;
  GdkWindowState state = gdk_window_get_state(gdk_win);
  return (state & (GDK_WINDOW_STATE_ICONIFIED | GDK_WINDOW_STATE_WITHDRAWN)) !=
         0;
}

static void position_wayland_webview_popup(GtkWindow* popup,
                                           GtkWidget* child) {
  if (!GTK_IS_WINDOW(popup) || !GTK_IS_WIDGET(child)) {
    return;
  }
  GtkWindow* main_window = gtk_window_get_transient_for(popup);
  if (main_window != nullptr &&
      (!gtk_widget_get_mapped(GTK_WIDGET(main_window)) ||
       is_window_minimized(main_window))) {
    gtk_widget_hide(GTK_WIDGET(popup));
    return;
  }
  gint w = 0;
  gint h = 0;
  gtk_widget_get_size_request(child, &w, &h);
  if (w < 64 || h < 64 || !gtk_widget_get_visible(child)) {
    gtk_widget_hide(GTK_WIDGET(popup));
    return;
  }
  gint x = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(popup), "saturn-rect-x"));
  gint y = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(popup), "saturn-rect-y"));

  gtk_window_resize(popup, w, h);
  gtk_widget_realize(GTK_WIDGET(popup));
  GdkWindow* gdk_popup = gtk_widget_get_window(GTK_WIDGET(popup));
  if (gdk_popup != nullptr) {
    // Re-anchor with move_to_rect before showing so Wayland xdg_positioner
    // places the popup at the exact (x, y) inside the main window.
    if (gtk_widget_get_visible(GTK_WIDGET(popup))) {
      gtk_widget_hide(GTK_WIDGET(popup));
    }
    GdkRectangle anchor = {x, y, 1, 1};
    gdk_window_move_to_rect(gdk_popup, &anchor, GDK_GRAVITY_NORTH_WEST,
                            GDK_GRAVITY_NORTH_WEST, GDK_ANCHOR_SLIDE, 0, 0);
  }
  gtk_widget_show(GTK_WIDGET(popup));
}

static void sync_wayland_webview_popup_visibility(GtkWidget* child,
                                                  GtkWindow* popup) {
  if (!GTK_IS_WIDGET(child) || !GTK_IS_WINDOW(popup)) {
    return;
  }
  if (gtk_widget_get_visible(child)) {
    position_wayland_webview_popup(popup, child);
  } else {
    gtk_widget_hide(GTK_WIDGET(popup));
  }
}

static gboolean wayland_main_window_state_cb(GtkWidget* main_window,
                                             GdkEventWindowState* event,
                                             gpointer user_data) {
  (void)main_window;
  GtkWindow* popup = GTK_WINDOW(user_data);
  if (!GTK_IS_WINDOW(popup)) return FALSE;
  GtkWidget* child = gtk_bin_get_child(GTK_BIN(popup));
  if ((event->new_window_state &
       (GDK_WINDOW_STATE_ICONIFIED | GDK_WINDOW_STATE_WITHDRAWN)) != 0) {
    gtk_widget_hide(GTK_WIDGET(popup));
  } else if (child != nullptr && gtk_widget_get_visible(child)) {
    position_wayland_webview_popup(popup, child);
  }
  return FALSE;
}

static void wayland_main_window_unmap_cb(GtkWidget* main_window,
                                         gpointer user_data) {
  (void)main_window;
  if (GTK_IS_WIDGET(user_data)) {
    gtk_widget_hide(GTK_WIDGET(user_data));
  }
}

static void wayland_webview_child_show_cb(GtkWidget* child, gpointer user_data) {
  sync_wayland_webview_popup_visibility(child, GTK_WINDOW(user_data));
}

static void wayland_webview_child_size_notify_cb(GObject* obj,
                                                 GParamSpec* pspec,
                                                 gpointer user_data) {
  (void)pspec;
  sync_wayland_webview_popup_visibility(GTK_WIDGET(obj), GTK_WINDOW(user_data));
}

static void wayland_webview_child_hide_cb(GtkWidget* child, gpointer user_data) {
  (void)child;
  if (GTK_IS_WIDGET(user_data)) {
    gtk_widget_hide(GTK_WIDGET(user_data));
  }
}

static void wayland_webview_child_destroy_cb(GtkWidget* child,
                                             gpointer user_data) {
  (void)child;
  if (GTK_IS_WINDOW(user_data)) {
    GtkWindow* main_window = gtk_window_get_transient_for(GTK_WINDOW(user_data));
    if (main_window != nullptr) {
      g_signal_handlers_disconnect_by_data(main_window, user_data);
    }
    gtk_widget_destroy(GTK_WIDGET(user_data));
  }
}

static gboolean wayland_webview_popup_delete_cb(GtkWidget* popup,
                                                GdkEvent* event,
                                                gpointer user_data) {
  (void)event;
  (void)user_data;
  gtk_widget_hide(popup);
  return TRUE;
}

static gboolean wayland_reparent_overlay_child_idle(gpointer user_data) {
  auto* data = static_cast<WaylandOverlayReparentData*>(user_data);
  if (GTK_IS_CONTAINER(data->overlay) && GTK_IS_WIDGET(data->child) &&
      GTK_IS_WINDOW(data->main_window) &&
      gtk_widget_get_parent(data->child) == data->overlay) {
    // Use a borderless GTK_WINDOW_POPUP anchored via gdk_window_move_to_rect
    // to the exact Flutter widget rectangle so the WebView sits inline inside
    // the Flutter dialog above FlViewRendererSubsurface on Wayland.
    GtkWidget* popup = gtk_window_new(GTK_WINDOW_POPUP);
    gtk_window_set_transient_for(GTK_WINDOW(popup), data->main_window);
    gtk_window_set_attached_to(GTK_WINDOW(popup),
                               GTK_WIDGET(data->main_window));
    gtk_window_set_decorated(GTK_WINDOW(popup), FALSE);
    gtk_window_set_accept_focus(GTK_WINDOW(popup), TRUE);
    gtk_window_set_resizable(GTK_WINDOW(popup), FALSE);
    g_object_set_data(G_OBJECT(popup), "saturn-rect-x",
                      GINT_TO_POINTER(data->x));
    g_object_set_data(G_OBJECT(popup), "saturn-rect-y",
                      GINT_TO_POINTER(data->y));

    g_object_ref(data->child);
    gtk_container_remove(GTK_CONTAINER(data->overlay), data->child);
    gtk_container_add(GTK_CONTAINER(popup), data->child);
    g_object_unref(data->child);

    g_signal_connect(data->main_window, "window-state-event",
                     G_CALLBACK(wayland_main_window_state_cb), popup);
    g_signal_connect(data->main_window, "unmap",
                     G_CALLBACK(wayland_main_window_unmap_cb), popup);
    g_signal_connect(data->child, "show",
                     G_CALLBACK(wayland_webview_child_show_cb), popup);
    g_signal_connect(data->child, "notify::width-request",
                     G_CALLBACK(wayland_webview_child_size_notify_cb), popup);
    g_signal_connect(data->child, "notify::height-request",
                     G_CALLBACK(wayland_webview_child_size_notify_cb), popup);
    g_signal_connect(data->child, "hide",
                     G_CALLBACK(wayland_webview_child_hide_cb), popup);
    g_signal_connect(data->child, "destroy",
                     G_CALLBACK(wayland_webview_child_destroy_cb), popup);
    g_signal_connect(popup, "delete-event",
                     G_CALLBACK(wayland_webview_popup_delete_cb), nullptr);

    sync_wayland_webview_popup_visibility(data->child, GTK_WINDOW(popup));
  }
  g_object_unref(data->overlay);
  g_object_unref(data->child);
  g_object_unref(data->main_window);
  delete data;
  return G_SOURCE_REMOVE;
}

static void wayland_child_size_allocate_cb(GtkWidget* child,
                                           GtkAllocation* allocation,
                                           gpointer user_data) {
  GtkWindow* main_window = GTK_WINDOW(user_data);
  if (allocation == nullptr || allocation->width < 64 ||
      allocation->height < 64) {
    return;
  }
  GtkWidget* parent = gtk_widget_get_parent(child);
  if (parent == nullptr || !GTK_IS_OVERLAY(parent)) {
    return;
  }
  if (g_object_get_data(G_OBJECT(child), "saturn-wayland-reparented") !=
      nullptr) {
    return;
  }
  g_object_set_data(G_OBJECT(child), "saturn-wayland-reparented",
                    GINT_TO_POINTER(1));
  g_signal_handlers_disconnect_by_func(
      child, reinterpret_cast<gpointer>(wayland_child_size_allocate_cb),
      user_data);

  // Convert child allocation in overlay coordinates to main_window coordinates.
  gint wx = allocation->x;
  gint wy = allocation->y;
  gtk_widget_translate_coordinates(parent, GTK_WIDGET(main_window),
                                   allocation->x, allocation->y, &wx, &wy);
  auto* data = new WaylandOverlayReparentData{
      GTK_WIDGET(g_object_ref(parent)),
      GTK_WIDGET(g_object_ref(child)),
      GTK_WINDOW(g_object_ref(main_window)),
      wx,
      wy,
      allocation->width,
      allocation->height,
  };
  g_idle_add(wayland_reparent_overlay_child_idle, data);
}

static gboolean wayland_overlay_get_child_position_cb(
    GtkOverlay* overlay,
    GtkWidget* child,
    GtkAllocation* allocation,
    gpointer user_data) {
  (void)overlay;
  (void)allocation;
  if (FL_IS_VIEW(child) ||
      g_object_get_data(G_OBJECT(child), "saturn-wayland-hooked") != nullptr) {
    return FALSE;
  }
  g_object_set_data(G_OBJECT(child), "saturn-wayland-hooked",
                    GINT_TO_POINTER(1));
  g_signal_connect(child, "size-allocate",
                   G_CALLBACK(wayland_child_size_allocate_cb), user_data);
  return FALSE;
}
#endif

// Resolve the icon path across bundle, debug intermediates, or source tree
static gchar* resolve_icon_path(const gchar* asset_rel_path) {
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", NULL);
  if (executable != NULL) {
    g_autofree gchar* executable_dir = g_path_get_dirname(executable);
    // 1. Check bundle data directory
    gchar* path1 = g_build_filename(executable_dir, "data", "flutter_assets", asset_rel_path, NULL);
    if (g_file_test(path1, G_FILE_TEST_EXISTS)) return path1;
    g_free(path1);

    // 2. Check bundle directory when running from intermediates_do_not_run
    gchar* path2 = g_build_filename(executable_dir, "..", "bundle", "data", "flutter_assets", asset_rel_path, NULL);
    if (g_file_test(path2, G_FILE_TEST_EXISTS)) return path2;
    g_free(path2);

    // 3. Check source tree relative to build output
    gchar* path3 = g_build_filename(executable_dir, "..", "..", "..", "..", asset_rel_path, NULL);
    if (g_file_test(path3, G_FILE_TEST_EXISTS)) return path3;
    g_free(path3);
  }

  // 4. Fallback relative to current working directory
  gchar* path4 = g_build_filename(".", asset_rel_path, NULL);
  if (g_file_test(path4, G_FILE_TEST_EXISTS)) return path4;
  g_free(path4);

  return g_strdup(asset_rel_path);
}

static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Let the desktop environment and window manager provide the native title bar.
  // GTK's custom header bar is substantially taller than KDE's normal title bar,
  // especially on Wayland.
  gtk_window_set_title(window, WINDOW_TITLE);

  // Set window and taskbar icons
  g_autofree gchar* linux_icon_path = resolve_icon_path(APP_ICON_ASSET);
  if (linux_icon_path != NULL && g_file_test(linux_icon_path, G_FILE_TEST_EXISTS)) {
    gtk_window_set_icon_from_file(window, linux_icon_path, NULL);
    gtk_window_set_default_icon_from_file(linux_icon_path, NULL);
  }

  // Register icon search paths for Wayland and desktop taskbars
  GtkIconTheme* icon_theme = gtk_icon_theme_get_default();
  g_autofree gchar* exe_link = g_file_read_link("/proc/self/exe", NULL);
  if (exe_link != NULL) {
    g_autofree gchar* exe_dir = g_path_get_dirname(exe_link);
    g_autofree gchar* share_icons = g_build_filename(exe_dir, "..", "share", "icons", NULL);
    if (g_file_test(share_icons, G_FILE_TEST_IS_DIR)) {
      gtk_icon_theme_append_search_path(icon_theme, share_icons);
    }
    g_autofree gchar* bundle_share = g_build_filename(exe_dir, "..", "bundle", "data", "flutter_assets", "assets", NULL);
    if (g_file_test(bundle_share, G_FILE_TEST_IS_DIR)) {
      gtk_icon_theme_append_search_path(icon_theme, bundle_share);
    }
    g_autofree gchar* data_assets = g_build_filename(exe_dir, "data", "flutter_assets", "assets", NULL);
    if (g_file_test(data_assets, G_FILE_TEST_IS_DIR)) {
      gtk_icon_theme_append_search_path(icon_theme, data_assets);
    }
  }

  // APPLICATION_ID is a reverse-DNS app identity, not an icon-theme name.
  // Setting it here would override the explicit flavor icon loaded above.
  gtk_window_set_default_size(window, 1280, 720);
  GdkGeometry minimum_window_size = {};
  minimum_window_size.min_width = 350;
  minimum_window_size.min_height = 500;
  gtk_window_set_geometry_hints(window, nullptr, &minimum_window_size,
                                GDK_HINT_MIN_SIZE);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000 for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  // Wrap FlView in a GtkOverlay so webview_all_linux can attach native
  // WebKitWebView widgets cleanly without relying on FlView internal children.
  GtkWidget* overlay = gtk_overlay_new();
  gtk_widget_set_hexpand(overlay, TRUE);
  gtk_widget_set_vexpand(overlay, TRUE);
  gtk_container_add(GTK_CONTAINER(overlay), GTK_WIDGET(view));
  gtk_widget_show(overlay);
  gtk_container_add(GTK_CONTAINER(window), overlay);
#ifdef GDK_WINDOWING_WAYLAND
  // On Wayland, Flutter 3.51+ renders FlView into a wl_subsurface placed above
  // the parent GtkWindow surface, which obscures GTK3 GtkOverlay children such
  // as webview_all_linux's WebKitWebView. Host overlay WebViews in a transient
  // GtkWindow so the Wayland compositor renders them cleanly above Flutter.
  if (GDK_IS_WAYLAND_DISPLAY(gtk_widget_get_display(GTK_WIDGET(window)))) {
    g_signal_connect(overlay, "get-child-position",
                     G_CALLBACK(wayland_overlay_get_child_position_cb), window);
  }
#endif

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb), self);
  gtk_widget_realize(GTK_WIDGET(view));
  g_signal_connect(view, "notify::scale-factor",
                   G_CALLBACK(scale_factor_changed_cb), nullptr);

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) proxy_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "s.s.saturn/webview_proxy", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      proxy_channel, webview_proxy_method_call_cb, nullptr, nullptr);
  g_object_set_data_full(G_OBJECT(view), "saturn-webview-proxy-channel",
                         g_steal_pointer(&proxy_channel),
                         reinterpret_cast<GDestroyNotify>(g_object_unref));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
     g_warning("Failed to register: %s", error->message);
     *exit_status = 1;
     return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID,
                                     "flags", G_APPLICATION_NON_UNIQUE,
                                     nullptr));
}
