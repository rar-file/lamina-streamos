// lamina_cam_shared.h: the frames lamina-cam.exe (the feeder) hands to the Lamina Cam media
// source, which Windows' Frame Server loads to give every app the "Lamina Cam" camera.
// One named shared-memory section, Global\LaminaCamFrames: a header, then LCAM_SLOTS NV12
// frames of LCAM_W x LCAM_H. The feeder writes a whole frame into a slot that is not the newest,
// then publishes it (newest_slot, then seq); the source copies the newest slot for each sample
// and writes its heartbeat (consumer_ms), so the feeder knows a call app has the camera open.
// Copyright (C) 2026 Lamina. GPL-3.0-or-later.
#pragma once
#include <stdint.h>

#define LCAM_NAME L"Global\\LaminaCamFrames"
#define LCAM_MAGIC 0x4D41434Cu          // "LCAM"
#define LCAM_W 1280
#define LCAM_H 720
#define LCAM_SLOTS 3
#define LCAM_FRAME_BYTES ((size_t)LCAM_W * LCAM_H * 3 / 2)

#pragma pack(push, 8)
typedef struct LaminaCamShared {
    uint32_t magic;
    uint32_t version;                   // 1
    uint32_t width, height;
    volatile int64_t seq;               // frames published so far
    volatile int64_t producer_ms;       // GetTickCount64() of the newest frame
    volatile int64_t consumer_ms;       // GetTickCount64() of the source's last sample (camera in use)
    volatile int32_t newest_slot;
    uint32_t reserved[9];
    uint8_t frames[LCAM_SLOTS][LCAM_FRAME_BYTES];
} LaminaCamShared;
#pragma pack(pop)

#define LCAM_BYTES sizeof(LaminaCamShared)
