/* mesa_min_gbm_test.c: EXPERIMENT (perf2/mesa-min). The path WPE takes on a Lamina: EGL on GBM on
 * a real DRM device (in CI: vkms, a display-only device like bochs, so Mesa must fall back to
 * software rendering, kms_swrast/softpipe), a GBM window surface, one frame drawn and swapped,
 * the front buffer locked as a scanout buffer would be, one pixel read back. "ok" or "FAIL". */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <fcntl.h>
#include <gbm.h>
#include <stdio.h>
#include <unistd.h>

int main(int argc, char **argv) {
  const char *node = argc > 1 ? argv[1] : "/dev/dri/card0";
  int fd = open(node, O_RDWR | O_CLOEXEC);
  if (fd < 0) { printf("FAIL: open %s\n", node); return 1; }
  struct gbm_device *g = gbm_create_device(fd);
  if (!g) { puts("FAIL: gbm_create_device"); return 1; }
  printf("gbm backend %s on %s\n", gbm_device_get_backend_name(g), node);
  PFNEGLGETPLATFORMDISPLAYEXTPROC get_display =
      (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");
  EGLDisplay d = get_display ? get_display(EGL_PLATFORM_GBM_KHR, g, NULL) : EGL_NO_DISPLAY;
  EGLint major = 0, minor = 0;
  if (d == EGL_NO_DISPLAY || !eglInitialize(d, &major, &minor)) { printf("FAIL: eglInitialize %#x\n", eglGetError()); return 1; }
  eglBindAPI(EGL_OPENGL_ES_API);
  const EGLint cfg_attr[] = { EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8,
                              EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_NONE };
  EGLConfig cfgs[64];
  EGLint n = 0;
  eglChooseConfig(d, cfg_attr, cfgs, 64, &n);
  EGLConfig cfg = NULL;
  for (int i = 0; i < n; i++) {             /* the config whose native visual is XRGB8888 */
    EGLint vid = 0;
    eglGetConfigAttrib(d, cfgs[i], EGL_NATIVE_VISUAL_ID, &vid);
    if (vid == GBM_FORMAT_XRGB8888) { cfg = cfgs[i]; break; }
  }
  if (!cfg) { printf("FAIL: no XRGB8888 config among %d\n", n); return 1; }
  struct gbm_surface *gs = gbm_surface_create(g, 256, 256, GBM_FORMAT_XRGB8888, GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING);
  if (!gs) { puts("FAIL: gbm_surface_create"); return 1; }
  EGLSurface s = eglCreateWindowSurface(d, cfg, (EGLNativeWindowType)gs, NULL);
  const EGLint ctx_attr[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
  EGLContext c = eglCreateContext(d, cfg, EGL_NO_CONTEXT, ctx_attr);
  if (s == EGL_NO_SURFACE || c == EGL_NO_CONTEXT || !eglMakeCurrent(d, s, s, c)) { printf("FAIL: surface/context %#x\n", eglGetError()); return 1; }
  printf("EGL %d.%d, GL_RENDERER %s\n", major, minor, (const char *)glGetString(GL_RENDERER));
  glClearColor(0.0f, 1.0f, 0.0f, 1.0f);
  glClear(GL_COLOR_BUFFER_BIT);
  unsigned char px[4] = { 0 };
  glReadPixels(128, 128, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
  if (!eglSwapBuffers(d, s)) { printf("FAIL: eglSwapBuffers %#x\n", eglGetError()); return 1; }
  struct gbm_bo *bo = gbm_surface_lock_front_buffer(gs);
  if (!bo) { puts("FAIL: gbm_surface_lock_front_buffer"); return 1; }
  printf("front buffer %ux%u, stride %u; pixel %u %u %u\n", gbm_bo_get_width(bo), gbm_bo_get_height(bo),
         gbm_bo_get_stride(bo), px[0], px[1], px[2]);
  gbm_surface_release_buffer(gs, bo);
  int ok = px[1] > 200 && px[0] < 50 && px[2] < 50;
  puts(ok ? "ok: EGL on GBM drew a frame into a scanout buffer" : "FAIL: wrong pixel");
  return ok ? 0 : 1;
}
