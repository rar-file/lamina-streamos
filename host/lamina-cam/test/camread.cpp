// camread.exe: the CI check of Lamina Cam, as a call app would use it. Finds the camera named
// "Lamina Cam" among the PC's cameras, opens it with Media Foundation (Source Reader, NV12),
// reads N frames and prints NUMBERS only (no picture is kept): frames, frames per second, the
// mean light level, how much the picture changes from frame to frame, and how many frames were
// plain graphite (Lamina Cam's "no picture yet").
//   camread.exe [N=150]        exit 0 if frames arrived and the picture was the Lamina's
// Copyright (C) 2026 Lamina. GPL-3.0-or-later.
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mferror.h>
#include <stdio.h>
#include <stdint.h>
#include <vector>
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mf.lib")
#pragma comment(lib, "mfreadwrite.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "ole32.lib")

int wmain(int argc, wchar_t **argv) {
  int want = argc > 1 ? _wtoi(argv[1]) : 150;
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  MFStartup(MF_VERSION);
  IMFAttributes *q = nullptr;
  MFCreateAttributes(&q, 1);
  q->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
  IMFActivate **devs = nullptr;
  UINT32 n = 0;
  HRESULT hr = MFEnumDeviceSources(q, &devs, &n);
  printf("cameras: %u (0x%08lX)\n", n, hr);
  IMFActivate *lamina = nullptr;
  for (UINT32 i = 0; i < n; i++) {
    wchar_t *name = nullptr;
    UINT32 len = 0;
    devs[i]->GetAllocatedString(MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, &name, &len);
    wprintf(L"  %ls\n", name ? name : L"?");
    if (name && !wcsncmp(name, L"Lamina Cam", 10)) lamina = devs[i];   // Windows adds " (Windows Virtual Camera)"
    CoTaskMemFree(name);
  }
  if (!lamina) { printf("FAIL: no camera called Lamina Cam\n"); return 2; }
  IMFMediaSource *src = nullptr;
  hr = lamina->ActivateObject(IID_PPV_ARGS(&src));
  if (FAILED(hr)) { printf("FAIL: cannot open Lamina Cam (0x%08lX)\n", hr); return 3; }
  IMFSourceReader *rd = nullptr;
  hr = MFCreateSourceReaderFromMediaSource(src, nullptr, &rd);
  IMFMediaType *t = nullptr;
  MFCreateMediaType(&t);
  t->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
  t->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
  if (SUCCEEDED(hr)) hr = rd->SetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, nullptr, t);
  IMFMediaType *cur = nullptr;
  UINT32 w = 0, h = 0;
  if (SUCCEEDED(hr) && SUCCEEDED(rd->GetCurrentMediaType((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, &cur)))
    MFGetAttributeSize(cur, MF_MT_FRAME_SIZE, &w, &h);
  printf("Lamina Cam opened: %ux%u NV12 (0x%08lX)\n", w, h, hr);
  if (FAILED(hr) || !w || !h) return 4;
  std::vector<uint8_t> prev, grid((size_t)32 * 18);
  int frames = 0, graphite = 0;
  double sum_mean = 0, sum_change = 0;
  ULONGLONG t0 = GetTickCount64();
  for (int i = 0; i < want * 3 && frames < want; i++) {
    DWORD flags = 0;
    IMFSample *s = nullptr;
    hr = rd->ReadSample((DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, nullptr, &flags, nullptr, &s);
    if (FAILED(hr) || !s) continue;
    IMFMediaBuffer *b = nullptr;
    BYTE *p = nullptr;
    DWORD len = 0;
    if (SUCCEEDED(s->ConvertToContiguousBuffer(&b)) && SUCCEEDED(b->Lock(&p, nullptr, &len)) && len >= w * h) {
      // the light level of the Y plane on a 32x18 grid (only numbers)
      double mean = 0;
      for (int gy = 0; gy < 18; gy++)
        for (int gx = 0; gx < 32; gx++) {
          uint8_t v = p[(size_t)(gy * h / 18 + h / 36) * w + gx * w / 32 + w / 64];
          grid[(size_t)gy * 32 + gx] = v;
          mean += v;
        }
      mean /= 32 * 18;
      int flat = 1;
      for (auto v : grid) if (v < 40 || v > 50) { flat = 0; break; }
      graphite += flat;
      if (!prev.empty()) {
        double d = 0;
        for (size_t k = 0; k < grid.size(); k++) d += abs((int)grid[k] - (int)prev[k]);
        sum_change += d / grid.size();
      }
      prev = grid;
      sum_mean += mean;
      frames++;
      b->Unlock();
    }
    if (b) b->Release();
    s->Release();
  }
  double secs = (GetTickCount64() - t0) / 1000.0;
  printf("RESULT frames=%d fps=%.1f mean_level=%.1f change_per_frame=%.2f graphite_frames=%d\n", frames,
         secs > 0 ? frames / secs : 0, frames ? sum_mean / frames : 0, frames > 1 ? sum_change / (frames - 1) : 0, graphite);
  rd->Release();
  src->Shutdown();
  MFShutdown();
  return (frames >= want / 2 && graphite < frames && sum_change > 0) ? 0 : 5;
}
