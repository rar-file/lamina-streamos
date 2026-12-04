// lamina-cam.exe: the PC side of Lamina Cam. Copyright (C) 2026 Lamina. GPL-3.0-or-later.
//
// - Creates the "Lamina Cam" camera with Windows 11's MFCreateVirtualCamera (no driver): every
//   app (Teams, Zoom, the browser) sees it like a webcam. Its pictures come from the media
//   source DLL (LaminaCamSource.dll, registered at install), which Windows' Frame Server loads.
// - Receives the Lamina's camera over our calls channel (UDP 127.0.0.1:47910; lamina-hostlink
//   forwards it from the PC's Lamina Link node): JPEG frames in chunks (see lamina-calls.c).
//   Decodes them with Windows' own JPEG decoder (WIC), scales to 1280x720, converts to NV12 and
//   publishes them in shared memory (lamina_cam_shared.h) for the media source.
// - Answers the Lamina's HELLO with WANT cam=1 only while an app has Lamina Cam open (the media
//   source's heartbeat), so the Lamina's camera (and its light) is on only then.
//
//   lamina-cam.exe [--port 47910] [--log FILE] [--no-camera]      (as a service: sc start LaminaCam)
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <sddl.h>
#include <wincodec.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfvirtualcamera.h>
#include <stdio.h>
#include <stdint.h>
#include <iterator>
#include <map>
#include <vector>
#include <string>
#include "../lamina_cam_shared.h"
#ifdef LAMINA_MIC
#include "mic.h"
#endif

#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "windowscodecs.lib")
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfsensorgroup.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "advapi32.lib")

static const wchar_t *CLSID_LAMINA_CAM = L"{273CF838-EA69-41B6-8ECF-73D08467AEB1}";
static FILE *g_log;
static volatile LONG stopping;
static SERVICE_STATUS_HANDLE svc_handle;
static SERVICE_STATUS svc_status;

void logp(const char *fmt, ...) {
  char msg[600];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(msg, sizeof(msg), fmt, ap);
  va_end(ap);
  SYSTEMTIME t;
  GetLocalTime(&t);
  char line[700];
  snprintf(line, sizeof(line), "%04d-%02d-%02d %02d:%02d:%02d lamina-cam: %s\n", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond, msg);
  fputs(line, stdout);
  fflush(stdout);
  if (g_log) { fputs(line, g_log); fflush(g_log); }
}

// ------------------------------------------------------------------ JPEG -> 1280x720 NV12
struct Decoder {
  IWICImagingFactory *wic = nullptr;
  std::vector<uint8_t> bgra;
  bool init() {
    return SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&wic)));
  }
  // decode, scale to LCAM_W x LCAM_H, BGRA -> NV12 (BT.601 limited range) into dst
  bool decode(const uint8_t *jpg, size_t n, uint8_t *dst) {
    IWICStream *st = nullptr;
    IWICBitmapDecoder *dec = nullptr;
    IWICBitmapFrameDecode *fr = nullptr;
    IWICBitmapScaler *sc = nullptr;
    IWICFormatConverter *cv = nullptr;
    bool ok = false;
    bgra.resize((size_t)LCAM_W * LCAM_H * 4);
    if (SUCCEEDED(wic->CreateStream(&st)) && SUCCEEDED(st->InitializeFromMemory((BYTE *)jpg, (DWORD)n)) &&
        SUCCEEDED(wic->CreateDecoderFromStream(st, nullptr, WICDecodeMetadataCacheOnDemand, &dec)) &&
        SUCCEEDED(dec->GetFrame(0, &fr)) && SUCCEEDED(wic->CreateBitmapScaler(&sc)) &&
        SUCCEEDED(sc->Initialize(fr, LCAM_W, LCAM_H, WICBitmapInterpolationModeLinear)) &&
        SUCCEEDED(wic->CreateFormatConverter(&cv)) &&
        SUCCEEDED(cv->Initialize(sc, GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, nullptr, 0, WICBitmapPaletteTypeCustom)) &&
        SUCCEEDED(cv->CopyPixels(nullptr, LCAM_W * 4, (UINT)bgra.size(), bgra.data()))) {
      uint8_t *Y = dst, *UV = dst + (size_t)LCAM_W * LCAM_H;
      for (int y = 0; y < LCAM_H; y++) {
        const uint8_t *p = &bgra[(size_t)y * LCAM_W * 4];
        for (int x = 0; x < LCAM_W; x++) {
          int b = p[4 * x], g = p[4 * x + 1], r = p[4 * x + 2];
          Y[(size_t)y * LCAM_W + x] = (uint8_t)(((66 * r + 129 * g + 25 * b + 128) >> 8) + 16);
        }
        if (!(y & 1)) {
          uint8_t *uv = UV + (size_t)(y / 2) * LCAM_W;
          for (int x = 0; x < LCAM_W; x += 2) {
            int b = p[4 * x], g = p[4 * x + 1], r = p[4 * x + 2];
            uv[x] = (uint8_t)(((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128);
            uv[x + 1] = (uint8_t)(((112 * r - 94 * g - 18 * b + 128) >> 8) + 128);
          }
        }
      }
      ok = true;
    }
    if (cv) cv->Release();
    if (sc) sc->Release();
    if (fr) fr->Release();
    if (dec) dec->Release();
    if (st) st->Release();
    return ok;
  }
};

// ------------------------------------------------------------------ the work
static int run(int port, bool make_camera) {
  WSADATA wsa;
  WSAStartup(MAKEWORD(2, 2), &wsa);
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  MFStartup(MF_VERSION);

  // shared memory for the media source (Frame Server runs it as LocalService)
  PSECURITY_DESCRIPTOR sd = nullptr;
  ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;LS)", SDDL_REVISION_1, &sd, nullptr);
  SECURITY_ATTRIBUTES sa = { sizeof(sa), sd, FALSE };
  HANDLE map = CreateFileMappingW(INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE, 0, (DWORD)LCAM_BYTES, LCAM_NAME);
  if (!map) { logp("cannot create the shared frames (%lu)", GetLastError()); return 1; }
  auto *sh = (LaminaCamShared *)MapViewOfFile(map, FILE_MAP_ALL_ACCESS, 0, 0, LCAM_BYTES);
  if (!sh) { logp("cannot map the shared frames (%lu)", GetLastError()); return 1; }
  sh->width = LCAM_W;
  sh->height = LCAM_H;
  sh->version = 1;
  sh->newest_slot = 0;
  MemoryBarrier();
  sh->magic = LCAM_MAGIC;

  IMFVirtualCamera *vcam = nullptr;
  if (make_camera) {
    HRESULT hr = MFCreateVirtualCamera(MFVirtualCameraType_SoftwareCameraSource, MFVirtualCameraLifetime_Session,
                                       MFVirtualCameraAccess_AllUsers, L"Lamina Cam", CLSID_LAMINA_CAM, nullptr, 0, &vcam);
    if (FAILED(hr)) {
      logp("could not create the Lamina Cam camera (0x%08lX): Windows 11 and the registered LaminaCamSource.dll are needed", hr);
    } else if (FAILED(hr = vcam->Start(nullptr))) {
      logp("the Lamina Cam camera was created but would not start (0x%08lX); Windows' camera privacy setting must allow desktop apps", hr);
    } else {
      logp("camera \"Lamina Cam\" is there for every app");
    }
  }

  Decoder dec;
  if (!dec.init()) { logp("no JPEG decoder (WIC)"); return 1; }
  SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  int rcv = 8 << 20;
  setsockopt(s, SOL_SOCKET, SO_RCVBUF, (const char *)&rcv, sizeof(rcv));
  sockaddr_in me = {};
  me.sin_family = AF_INET;
  me.sin_port = htons((u_short)port);
  inet_pton(AF_INET, "127.0.0.1", &me.sin_addr);
  if (bind(s, (sockaddr *)&me, sizeof(me))) { logp("cannot listen on 127.0.0.1:%d (%d)", port, WSAGetLastError()); return 1; }
  DWORD tmo = 1000;                                       // idle: one wake-up a second
  setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char *)&tmo, sizeof(tmo));
  logp("listening on 127.0.0.1:%d for the Lamina's camera", port);
#ifdef LAMINA_MIC
  MicSink *mic = mic_open();
#endif

  struct Partial { uint16_t count = 0; std::map<uint16_t, std::vector<uint8_t>> parts; };
  std::map<uint32_t, Partial> partial;
  uint32_t newest_done = 0;
  bool any_done = false, said_h264 = false, was_in_use = false;
  uint64_t got = 0, decoded = 0, bad = 0, t_stat = GetTickCount64(), logged_got = 0, logged_bad = 0;
  std::vector<uint8_t> buf(2048);
  uint64_t t_stat_mic = GetTickCount64();
  (void)t_stat_mic;
  while (!stopping) {
    sockaddr_in from = {};
    int fl = sizeof(from);
    int n = recvfrom(s, (char *)buf.data(), (int)buf.size(), 0, (sockaddr *)&from, &fl);
    int64_t now = (int64_t)GetTickCount64();
    bool in_use = now - sh->consumer_ms < 2000;
    if (in_use != was_in_use) {
      logp(in_use ? "an app opened Lamina Cam: asking the Lamina for its camera" : "Lamina Cam closed: the Lamina's camera can go off");
      was_in_use = in_use;
    }
    // every 10 s, only while frames come (nothing is written to disk while nobody streams)
    if (now - (int64_t)t_stat > 10000 && (got != logged_got || bad != logged_bad)) {
      logged_got = got;
      logged_bad = bad;
      logp("%llu camera frames received, %llu shown, %llu could not be decoded; in use: %s",
           (unsigned long long)got, (unsigned long long)decoded, (unsigned long long)bad, in_use ? "yes" : "no");
      t_stat = (uint64_t)now;
    }
#ifdef LAMINA_MIC
    if (mic && now - (int64_t)t_stat_mic > 10000) {
      mic_stats(mic);                                    // logs only when packets came
      t_stat_mic = (uint64_t)now;
    }
#endif
    if (n < 8 || memcmp(buf.data(), "LMC1", 4)) continue;
    uint8_t type = buf[4];
    if (type == 1) {                                     // HELLO -> WANT
      uint8_t mic_on = 0;
#ifdef LAMINA_MIC
      mic_on = (mic && mic_wanted(mic)) ? 1 : 0;           // an app records from the cable's output
#endif
      uint8_t want[8] = { 'L', 'M', 'C', '1', 2, mic_on, (uint8_t)(in_use ? 1 : 0), 0 };
      sendto(s, (const char *)want, sizeof(want), 0, (sockaddr *)&from, fl);
      continue;
    }
#ifdef LAMINA_MIC
    if (type == 3 && n > 20 && mic) {                    // the Lamina's mic: 20 ms of Opus
      mic_packet(mic, ntohl(*(uint32_t *)&buf[8]), buf.data() + 20, n - 20);
      continue;
    }
#endif
    if (type != 4 || n <= 28) continue;                  // camera chunk
    uint8_t codec = buf[5];
    uint32_t fno = ntohl(*(uint32_t *)&buf[8]);
    uint16_t ci = ntohs(*(uint16_t *)&buf[12]), cc = ntohs(*(uint16_t *)&buf[14]);
    if (codec != 1) {
      if (!said_h264) { logp("the Lamina sends H.264 camera frames: not supported here yet (JPEG only)"); said_h264 = true; }
      continue;
    }
    if (any_done && (int32_t)(fno - newest_done) <= 0) continue;   // old or already shown
    auto &p = partial[fno];
    p.count = cc;
    p.parts[ci].assign(buf.begin() + 28, buf.begin() + n);
    if (p.parts.size() != cc) continue;
    std::vector<uint8_t> jpg;
    for (uint16_t i = 0; i < cc; i++) jpg.insert(jpg.end(), p.parts[i].begin(), p.parts[i].end());
    got++;
    // drop this frame and anything older still incomplete
    for (auto it = partial.begin(); it != partial.end();)
      it = ((int32_t)(it->first - fno) <= 0) ? partial.erase(it) : std::next(it);
    newest_done = fno;
    any_done = true;
    int slot = (sh->newest_slot + 1) % LCAM_SLOTS;
    if (dec.decode(jpg.data(), jpg.size(), sh->frames[slot])) {
      MemoryBarrier();
      sh->newest_slot = slot;
      sh->producer_ms = (int64_t)GetTickCount64();
      MemoryBarrier();
      sh->seq = sh->seq + 1;
      decoded++;
    } else {
      bad++;
    }
  }
#ifdef LAMINA_MIC
  mic_close(mic);
#endif
  if (vcam) { vcam->Remove(); vcam->Release(); }
  closesocket(s);
  UnmapViewOfFile(sh);
  CloseHandle(map);
  MFShutdown();
  logp("stopped");
  return 0;
}

// ------------------------------------------------------------------ service plumbing
static int g_port = 47910;
static bool g_camera = true;

static DWORD WINAPI handler(DWORD ctl, DWORD, LPVOID, LPVOID) {
  if (ctl == SERVICE_CONTROL_STOP || ctl == SERVICE_CONTROL_SHUTDOWN) {
    InterlockedExchange(&stopping, 1);
    svc_status.dwCurrentState = SERVICE_STOP_PENDING;
    SetServiceStatus(svc_handle, &svc_status);
  }
  return NO_ERROR;
}

static void WINAPI service_main(DWORD, LPWSTR *) {
  svc_handle = RegisterServiceCtrlHandlerExW(L"LaminaCam", handler, nullptr);
  svc_status.dwServiceType = SERVICE_WIN32_OWN_PROCESS;
  svc_status.dwCurrentState = SERVICE_RUNNING;
  svc_status.dwControlsAccepted = SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN;
  SetServiceStatus(svc_handle, &svc_status);
  int rc = run(g_port, g_camera);
  svc_status.dwCurrentState = SERVICE_STOPPED;
  svc_status.dwWin32ExitCode = rc ? ERROR_SERVICE_SPECIFIC_ERROR : 0;
  svc_status.dwServiceSpecificExitCode = (DWORD)rc;
  SetServiceStatus(svc_handle, &svc_status);
}

int wmain(int argc, wchar_t **argv) {
  bool service = false;
  for (int i = 1; i < argc; i++) {
    if (!wcscmp(argv[i], L"--port") && i + 1 < argc) g_port = _wtoi(argv[++i]);
    else if (!wcscmp(argv[i], L"--log") && i + 1 < argc) g_log = _wfopen(argv[++i], L"a");
    else if (!wcscmp(argv[i], L"--no-camera")) g_camera = false;
    else if (!wcscmp(argv[i], L"--service")) service = true;
  }
  if (service) {
    SERVICE_TABLE_ENTRYW table[] = { { (LPWSTR)L"LaminaCam", service_main }, { nullptr, nullptr } };
    return StartServiceCtrlDispatcherW(table) ? 0 : 1;
  }
  SetConsoleCtrlHandler([](DWORD) -> BOOL { InterlockedExchange(&stopping, 1); return TRUE; }, TRUE);
  return run(g_port, g_camera);
}
