// mic.cpp: the Lamina's microphone on the PC (part of lamina-cam.exe, built with LAMINA_MIC and
// libopus). Copyright (C) 2026 Lamina. GPL-3.0-or-later.
//
// Windows can only make a microphone with a kernel audio driver, which only loads when
// Microsoft has signed it; until Lamina has one, the prototype plays the Lamina's mic into a
// virtual cable the owner installs (VB-Cable: "CABLE Input" -> apps record "CABLE Output").
// - Opus (20 ms packets) -> PCM, with Opus' own concealment for a lost packet and its in-band FEC
// - a small jitter buffer: playback starts at 40 ms queued; above 120 ms the oldest is dropped
// - WASAPI shared mode into the render device whose name contains the hint ("CABLE Input"),
//   Windows converting 48 kHz mono to the device's format
// - "wanted": an app is recording from the matching capture device ("CABLE Output")
#define NOMINMAX
#include <windows.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <audiopolicy.h>
#include <functiondiscoverykeys_devpkey.h>
#include <opus/opus.h>
#include <stdint.h>
#include <algorithm>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <atomic>
#include "mic.h"

#pragma comment(lib, "opus.lib")

void logp(const char *fmt, ...);

static IMMDevice *find_device(EDataFlow flow, const std::wstring &hint, std::wstring *name_out) {
  IMMDeviceEnumerator *en = nullptr;
  if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en)))) return nullptr;
  IMMDeviceCollection *col = nullptr;
  IMMDevice *found = nullptr;
  if (SUCCEEDED(en->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, &col))) {
    UINT n = 0;
    col->GetCount(&n);
    for (UINT i = 0; i < n && !found; i++) {
      IMMDevice *d = nullptr;
      IPropertyStore *ps = nullptr;
      PROPVARIANT v;
      PropVariantInit(&v);
      if (SUCCEEDED(col->Item(i, &d)) && SUCCEEDED(d->OpenPropertyStore(STGM_READ, &ps)) &&
          SUCCEEDED(ps->GetValue(PKEY_Device_FriendlyName, &v)) && v.vt == VT_LPWSTR && wcsstr(v.pwszVal, hint.c_str())) {
        found = d;
        d = nullptr;
        if (name_out) *name_out = v.pwszVal;
      }
      PropVariantClear(&v);
      if (ps) ps->Release();
      if (d) d->Release();
    }
    col->Release();
  }
  en->Release();
  return found;
}

struct MicSink {
  OpusDecoder *dec = nullptr;
  std::mutex mu;
  std::deque<int16_t> q;                 // decoded PCM, 48 kHz mono
  bool playing = false;
  uint32_t next_seq = 0;
  bool have_seq = false;
  uint64_t packets = 0, lost = 0, underruns = 0, dropped = 0;
  std::atomic<bool> stop{false};
  std::thread th;
  std::wstring render_name, capture_hint;
  IAudioSessionManager2 *capture_sessions = nullptr;
  ULONGLONG last_want_check = 0;
  bool wanted = false;
};

static void render_thread(MicSink *m) {
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  IMMDevice *dev = find_device(eRender, L"CABLE Input", &m->render_name);
  if (!dev) {
    logp("mic: no \"CABLE Input\" device (VB-Cable not installed): the Lamina's mic is decoded but not played");
    while (!m->stop) {
      Sleep(200);                                       // nothing to play into: wake up rarely
      std::lock_guard<std::mutex> g(m->mu);
      if (m->q.size() > 960 * 6) m->q.erase(m->q.begin(), m->q.end() - 960 * 2);
    }
    return;
  }
  IAudioClient *ac = nullptr;
  IAudioRenderClient *rc = nullptr;
  WAVEFORMATEX wf = {};
  wf.wFormatTag = WAVE_FORMAT_PCM;
  wf.nChannels = 1;
  wf.nSamplesPerSec = 48000;
  wf.wBitsPerSample = 16;
  wf.nBlockAlign = 2;
  wf.nAvgBytesPerSec = 96000;
  HRESULT hr = dev->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, (void **)&ac);
  if (SUCCEEDED(hr))
    hr = ac->Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                        400000 /* 40 ms */, 0, &wf, nullptr);
  UINT32 bufframes = 0;
  if (SUCCEEDED(hr)) hr = ac->GetBufferSize(&bufframes);
  if (SUCCEEDED(hr)) hr = ac->GetService(IID_PPV_ARGS(&rc));
  if (SUCCEEDED(hr)) hr = ac->Start();
  if (FAILED(hr)) {
    logp("mic: cannot play into %ls (0x%08lX)", m->render_name.c_str(), hr);
    dev->Release();
    return;
  }
  logp("mic: the Lamina's mic plays into %ls (apps record it from the matching output)", m->render_name.c_str());
  while (!m->stop) {
    Sleep(5);
    UINT32 pad = 0;
    if (FAILED(ac->GetCurrentPadding(&pad))) break;
    UINT32 room = bufframes - pad;
    if (!room) continue;
    BYTE *out = nullptr;
    if (FAILED(rc->GetBuffer(room, &out))) continue;
    int16_t *o = (int16_t *)out;
    std::lock_guard<std::mutex> g(m->mu);
    if (!m->playing && m->q.size() >= 960 * 2) m->playing = true;    // 40 ms queued: start
    UINT32 take = m->playing ? (UINT32)std::min<size_t>(room, m->q.size()) : 0;
    for (UINT32 i = 0; i < take; i++) { o[i] = m->q.front(); m->q.pop_front(); }
    for (UINT32 i = take; i < room; i++) o[i] = 0;
    if (m->playing && take < room) { m->underruns++; m->playing = false; }
    rc->ReleaseBuffer(room, 0);
  }
  ac->Stop();
  rc->Release();
  ac->Release();
  dev->Release();
}

MicSink *mic_open() {
  auto *m = new MicSink();
  int err = 0;
  m->dec = opus_decoder_create(48000, 1, &err);
  if (!m->dec) { delete m; return nullptr; }
  std::wstring cap;
  IMMDevice *capdev = find_device(eCapture, L"CABLE Output", &cap);
  if (capdev) {
    capdev->Activate(__uuidof(IAudioSessionManager2), CLSCTX_ALL, nullptr, (void **)&m->capture_sessions);
    capdev->Release();
  }
  m->th = std::thread(render_thread, m);
  return m;
}

void mic_packet(MicSink *m, uint32_t seq, const uint8_t *opus, int n) {
  int16_t pcm[5760];
  std::lock_guard<std::mutex> g(m->mu);
  if (m->have_seq && seq != m->next_seq) {
    int32_t gap = (int32_t)(seq - m->next_seq);
    if (gap < 0) return;                                          // late: already concealed
    for (int i = 0; i < gap && i < 5; i++) {                      // conceal what was lost
      int k = (i == gap - 1) ? opus_decode(m->dec, opus, n, pcm, 960, 1)    // FEC from this packet
                             : opus_decode(m->dec, nullptr, 0, pcm, 960, 0);
      if (k > 0) m->q.insert(m->q.end(), pcm, pcm + k);
    }
    m->lost += gap;
  }
  m->have_seq = true;
  m->next_seq = seq + 1;
  int k = opus_decode(m->dec, opus, n, pcm, 5760, 0);
  if (k > 0) m->q.insert(m->q.end(), pcm, pcm + k);
  m->packets++;
  if (m->q.size() > 960 * 6) {                                    // > 120 ms behind: catch up
    m->dropped += m->q.size() - 960 * 2;
    m->q.erase(m->q.begin(), m->q.end() - 960 * 2);
  }
}

bool mic_wanted(MicSink *m) {
  if (!m->capture_sessions) return false;
  ULONGLONG t = GetTickCount64();
  if (t - m->last_want_check < 1000) return m->wanted;
  m->last_want_check = t;
  bool any = false;
  IAudioSessionEnumerator *e = nullptr;
  if (SUCCEEDED(m->capture_sessions->GetSessionEnumerator(&e))) {
    int n = 0;
    e->GetCount(&n);
    for (int i = 0; i < n && !any; i++) {
      IAudioSessionControl *c = nullptr;
      AudioSessionState st;
      if (SUCCEEDED(e->GetSession(i, &c)) && SUCCEEDED(c->GetState(&st)) && st == AudioSessionStateActive) any = true;
      if (c) c->Release();
    }
    e->Release();
  }
  m->wanted = any;
  return any;
}

void mic_stats(MicSink *m) {
  std::lock_guard<std::mutex> g(m->mu);
  static unsigned long long logged = ~0ull;
  if (m->packets == logged) return;                     // nothing new: write nothing
  logged = m->packets;
  logp("mic: %llu packets, %llu lost (concealed), %llu underruns, %llu samples dropped to catch up; queued %.0f ms",
       (unsigned long long)m->packets, (unsigned long long)m->lost, (unsigned long long)m->underruns,
       (unsigned long long)m->dropped, m->q.size() / 48.0);
}

void mic_close(MicSink *m) {
  if (!m) return;
  m->stop = true;
  if (m->th.joinable()) m->th.join();
  if (m->capture_sessions) m->capture_sessions->Release();
  opus_decoder_destroy(m->dec);
  delete m;
}
