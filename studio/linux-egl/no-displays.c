// An EGL driver with no displays.
//
// duh Studio draws on the processor (FLUTTER_LINUX_RENDERER=software) and uses
// no graphics driver. But Flutter asks EGL for a display as it starts, even
// then, and the program aborts if no EGL driver is installed to answer. This
// is that driver, for libglvnd, which is what libEGL is: it says it knows X11
// and Wayland, and that there's nothing there. Flutter carries on without.

#include <string.h>

#include <glvnd/libeglabi.h>

static EGLDisplay get_platform_display(EGLenum platform, void* native, const EGLAttrib* attributes) {
  return EGL_NO_DISPLAY;
}

static EGLBoolean supports_api(EGLenum api) {
  return EGL_TRUE;
}

#define PLATFORMS \
  "EGL_EXT_platform_x11 EGL_KHR_platform_x11 EGL_EXT_platform_wayland EGL_KHR_platform_wayland"

static const char* vendor_string(int name) {
  return name == __EGL_VENDOR_STRING_PLATFORM_EXTENSIONS ? PLATFORMS : NULL;
}

static const char* query_string(EGLDisplay display, EGLint name) {
  return name == EGL_EXTENSIONS ? "EGL_EXT_platform_base " PLATFORMS : "";
}

static EGLint get_error(void) {
  return EGL_SUCCESS;
}

// Everything else needs a display, and there are none.
static EGLBoolean refuse(void) {
  return EGL_FALSE;
}

static void* proc_address(const char* name) {
  if (strcmp(name, "eglQueryString") == 0) return (void*)query_string;
  if (strcmp(name, "eglGetError") == 0) return (void*)get_error;
  return strncmp(name, "egl", 3) == 0 ? (void*)refuse : NULL;
}

static void* dispatch_address(const char* name) {
  return NULL;
}

static void set_dispatch_index(const char* name, int index) {}

__attribute__((visibility("default"))) EGLBoolean __egl_Main(uint32_t version,
                                                             const __EGLapiExports* exports,
                                                             __EGLvendorInfo* vendor,
                                                             __EGLapiImports* imports) {
  if (EGL_VENDOR_ABI_GET_MAJOR_VERSION(version) != EGL_VENDOR_ABI_MAJOR_VERSION) return EGL_FALSE;
  imports->getPlatformDisplay = get_platform_display;
  imports->getSupportsAPI = supports_api;
  imports->getVendorString = vendor_string;
  imports->getProcAddress = proc_address;
  imports->getDispatchAddress = dispatch_address;
  imports->setDispatchIndex = set_dispatch_index;
  return EGL_TRUE;
}
