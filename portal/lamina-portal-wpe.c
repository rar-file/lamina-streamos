/*
 * lamina-portal-wpe: the hotel/cafe Wi-Fi login page in the approved Lamina frame (4 Dec 2026,
 * design/features_options.png panel 3), on our own minimal WPE WebKit build (portal/build_wpe.sh):
 * WebKit's WPEPlatform DRM display (the screen straight through KMS, no compositor), one view,
 * full screen.
 *
 *   PORTAL_URL=http://... PORTAL_NAME="Hotel Guest" lamina-portal-wpe
 *
 * The frame (a graphite bar with the pixel "lamina", "Log in to <network>" and "Esc to close" on
 * top; "Closes by itself once you are online. It can only reach this login page." below) is drawn
 * by a user script and style sheet in their own script world, inside a closed shadow root, on top
 * of every page; the page keeps the space between them. Esc closes (exit 2). lamina-portal starts
 * it only when a login page is in the way, as the user lamina-portal, and stops it once online.
 *
 * Kept small and shut: an ephemeral network session (nothing kept), no downloads, no new
 * windows, http(s) pages only, no developer tools; web content runs in WebKit's own sandbox
 * (bubblewrap). Copyright (C) 2026 Lamina. GPL-3.0-or-later (it links WebKit, LGPL-2.1+).
 */
#include <wpe/webkit.h>
#include <wpe/wpe-platform.h>
#include <wpe/drm/wpe-drm.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static GMainLoop *loop;
static int exit_code;

static char *font_data_uri(const char *path) {
  gchar *bytes = NULL;
  gsize n = 0;
  if (!g_file_get_contents(path, &bytes, &n, NULL)) return g_strdup("");
  gchar *b64 = g_base64_encode((const guchar *)bytes, n);
  gchar *uri = g_strdup_printf("data:font/ttf;base64,%s", b64);
  g_free(b64);
  g_free(bytes);
  return uri;
}

/* the frame: sizes are the mock's (a 960x600 screen) scaled to the screen height, like the GTK
 * version and lamina-stream's own screens */
static const char *frame_js =
  "(function(){ if (window.top !== window || document.getElementById('lamina-frame-host')) return;"
  " const k = Math.max(window.innerHeight, 400) / 600, px = v => Math.round(v * k) + 'px';"
  " const host = document.createElement('div'); host.id = 'lamina-frame-host';"
  " const root = host.attachShadow({mode: 'closed'});"
  " const name = new TextDecoder().decode(Uint8Array.from(atob('%s'), c => c.charCodeAt(0)));"
  " root.innerHTML = `<style>"
  "  :host { all: initial; }"
  "  .bar, .foot { position: fixed; left: 0; right: 0; background: #2c2d30; z-index: 2147483647;"
  "    display: flex; align-items: center; box-sizing: border-box; padding: 0 ${px(24)}; }"
  "  .bar { top: 0; height: ${px(52)}; justify-content: space-between; }"
  "  .foot { bottom: 0; height: ${px(46)}; justify-content: center; }"
  "  .word { font: ${px(24)} 'Lamina Pixel'; color: #fff; }"
  "  .title { font: ${px(18)} 'Lamina Pixel Solid'; color: #86868b; }"
  "  .hint { font: ${px(15)} 'Lamina Pixel Solid'; color: #64646a; }"
  "  .side { position: fixed; top: 0; bottom: 0; width: ${px(24)}; background: #2c2d30; z-index: 2147483646; }"
  " </style>"
  " <div class=side style='left:0'></div><div class=side style='right:0'></div>"
  " <div class=bar><span class=word>lamina</span><span class=title></span><span class=hint>Esc to close</span></div>"
  " <div class=foot><span class=hint>Closes by itself once you are online. It can only reach this login page.</span></div>`;"
  " root.querySelector('.title').textContent = 'Log in to ' + name;"
  " document.documentElement.appendChild(host);"
  " const st = document.createElement('style');"
  /* the page keeps its own background, which so fills the whole area between the bars (as in the
   * GTK version); a dark html background left the page only as tall as its content (CI run 19) */
  " st.textContent = `html { padding: ${px(52)} ${px(24)} ${px(46)} !important; box-sizing: border-box !important; }`;"
  " document.documentElement.appendChild(st);"
  "})();";

static gboolean on_event(WPEView *view, WPEEvent *event, gpointer data) {
  (void)view; (void)data;
  if (wpe_event_get_event_type(event) == WPE_EVENT_KEYBOARD_KEY_DOWN && wpe_event_keyboard_get_keyval(event) == WPE_KEY_Escape) {
    exit_code = 2;                                  /* closed by the person */
    g_main_loop_quit(loop);
    return TRUE;
  }
  return FALSE;
}

static gboolean on_decide(WebKitWebView *view, WebKitPolicyDecision *decision, WebKitPolicyDecisionType type, gpointer data) {
  (void)data;
  if (type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {             /* new windows: here instead */
    WebKitNavigationAction *a = webkit_navigation_policy_decision_get_navigation_action(WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    const char *uri = webkit_uri_request_get_uri(webkit_navigation_action_get_request(a));
    webkit_policy_decision_ignore(decision);
    if (uri && (g_str_has_prefix(uri, "http://") || g_str_has_prefix(uri, "https://"))) webkit_web_view_load_uri(view, uri);
    return TRUE;
  }
  if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {             /* http(s) pages only */
    WebKitNavigationAction *a = webkit_navigation_policy_decision_get_navigation_action(WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    const char *uri = webkit_uri_request_get_uri(webkit_navigation_action_get_request(a));
    if (!uri || !(g_str_has_prefix(uri, "http://") || g_str_has_prefix(uri, "https://") || g_str_has_prefix(uri, "about:"))) {
      webkit_policy_decision_ignore(decision);
      return TRUE;
    }
  }
  if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE &&
      !webkit_response_policy_decision_is_mime_type_supported(WEBKIT_RESPONSE_POLICY_DECISION(decision))) {
    webkit_policy_decision_ignore(decision);                               /* no downloads */
    return TRUE;
  }
  return FALSE;
}

static void on_web_process_gone(WebKitWebView *view, WebKitWebProcessTerminationReason r, gpointer data) {
  (void)view; (void)data;
  fprintf(stderr, "lamina-portal-wpe: the web process ended (%d)\n", (int)r);
  exit_code = 3;
  g_main_loop_quit(loop);
}

int main(int argc, char **argv) {
  const char *url = getenv("PORTAL_URL") ? getenv("PORTAL_URL") : (argc > 1 ? argv[1] : "about:blank");
  const char *name = getenv("PORTAL_NAME") && *getenv("PORTAL_NAME") ? getenv("PORTAL_NAME") : "this network";
  const char *fonts = getenv("LAMINA_FONT_DIR") ? getenv("LAMINA_FONT_DIR") : "/usr/share/lamina";

  GError *err = NULL;
  WPEDisplay *display = wpe_display_drm_new();                           /* the screen, through KMS */
  if (!wpe_display_connect(display, &err)) {
    fprintf(stderr, "lamina-portal-wpe: no display: %s\n", err ? err->message : "?");
    return 1;
  }

  /* our pixel fonts as data: URIs (a page's own origin cannot load file: fonts) */
  gchar *f1 = g_build_filename(fonts, "LaminaPixel.ttf", NULL), *f2 = g_build_filename(fonts, "LaminaPixelSolid.ttf", NULL);
  gchar *u1 = font_data_uri(f1), *u2 = font_data_uri(f2);
  gchar *css = g_strdup_printf("@font-face { font-family: 'Lamina Pixel'; src: url(%s); }\n"
                               "@font-face { font-family: 'Lamina Pixel Solid'; src: url(%s); }\n", u1, u2);
  gchar *b64name = g_base64_encode((const guchar *)name, strlen(name));    /* any network name, safely */
  gchar *js = g_strdup_printf(frame_js, b64name);

  WebKitUserContentManager *ucm = webkit_user_content_manager_new();
  WebKitUserStyleSheet *sheet = webkit_user_style_sheet_new(css, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                                            WEBKIT_USER_STYLE_LEVEL_USER, NULL, NULL);
  webkit_user_content_manager_add_style_sheet(ucm, sheet);
  WebKitUserScript *script = webkit_user_script_new_for_world(js, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                                              WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END, "lamina", NULL, NULL);
  webkit_user_content_manager_add_script(ucm, script);

  WebKitSettings *settings = webkit_settings_new_with_settings(
      "enable-developer-extras", FALSE, "javascript-can-open-windows-automatically", FALSE, NULL);
  WebKitNetworkSession *session = webkit_network_session_new_ephemeral();  /* nothing kept after it closes */

  WebKitWebView *view = WEBKIT_WEB_VIEW(g_object_new(WEBKIT_TYPE_WEB_VIEW, "display", display, "network-session", session,
                                                     "settings", settings, "user-content-manager", ucm, NULL));
  WebKitColor bg = { 1, 1, 1, 1 };     /* a page without a background is white, as in any browser */
  webkit_web_view_set_background_color(view, &bg);
  g_signal_connect(view, "decide-policy", G_CALLBACK(on_decide), NULL);
  g_signal_connect(view, "web-process-terminated", G_CALLBACK(on_web_process_gone), NULL);
  WPEView *wv = webkit_web_view_get_wpe_view(view);
  if (wv) {
    g_signal_connect(wv, "event", G_CALLBACK(on_event), NULL);
    WPEToplevel *top = wpe_view_get_toplevel(wv);
    if (top) wpe_toplevel_fullscreen(top);
  }
  webkit_web_view_load_uri(view, url);

  loop = g_main_loop_new(NULL, FALSE);
  g_main_loop_run(loop);

  g_object_unref(view);
  g_free(js); g_free(b64name); g_free(css); g_free(u1); g_free(u2); g_free(f1); g_free(f2);
  return exit_code;
}
