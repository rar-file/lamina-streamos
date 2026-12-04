// Lamina Cam frame source (replaces VCamSample's Direct2D test picture): copies the newest frame
// lamina-cam.exe published in shared memory into the sample. Until a frame arrives, or when the
// newest is more than a second old, the picture is plain graphite (the Lamina's colour).
#include "pch.h"
#include "Tools.h"
#include "FrameGenerator.h"

#define GRAPHITE_Y 45          // #2c2d30 in BT.601 limited range
#define GRAPHITE_U 129
#define GRAPHITE_V 127

void FrameGenerator::Open()
{
	if (_shared) return;
	if (!_mapping) _mapping = OpenFileMappingW(FILE_MAP_READ | FILE_MAP_WRITE, FALSE, LCAM_NAME);
	if (!_mapping) return;
	_shared = (LaminaCamShared*)MapViewOfFile(_mapping, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, LCAM_BYTES);
	if (_shared && (_shared->magic != LCAM_MAGIC || _shared->width != LCAM_W || _shared->height != LCAM_H))
	{
		UnmapViewOfFile(_shared);
		_shared = nullptr;
	}
}

HRESULT FrameGenerator::EnsureRenderTarget(UINT width, UINT height)
{
	_width = width;
	_height = height;
	Open();
	return S_OK;
}

static void FillGraphiteNV12(BYTE* dst, LONG pitch, UINT w, UINT h)
{
	for (UINT y = 0; y < h; y++) memset(dst + (size_t)y * pitch, GRAPHITE_Y, w);
	BYTE* uv = dst + (size_t)pitch * h;
	for (UINT y = 0; y < h / 2; y++)
	{
		BYTE* row = uv + (size_t)y * pitch;
		for (UINT x = 0; x < w; x += 2) { row[x] = GRAPHITE_U; row[x + 1] = GRAPHITE_V; }
	}
}

static inline BYTE Clamp(int v) { return (BYTE)(v < 0 ? 0 : v > 255 ? 255 : v); }

// NV12 (BT.601 limited) -> RGB32 for apps that ask for RGB
static void NV12ToRGB32(const BYTE* src, UINT w, UINT h, BYTE* dst, LONG pitch)
{
	const BYTE* uvp = src + (size_t)w * h;
	for (UINT y = 0; y < h; y++)
	{
		DWORD* out = (DWORD*)(dst + (size_t)y * pitch);
		const BYTE* yr = src + (size_t)y * w;
		const BYTE* uvr = uvp + (size_t)(y / 2) * w;
		for (UINT x = 0; x < w; x++)
		{
			int c = yr[x] - 16, d = uvr[x & ~1u] - 128, e = uvr[(x & ~1u) + 1] - 128;
			int r = (298 * c + 409 * e + 128) >> 8, g = (298 * c - 100 * d - 208 * e + 128) >> 8, b = (298 * c + 516 * d + 128) >> 8;
			out[x] = 0xFF000000u | ((DWORD)Clamp(r) << 16) | ((DWORD)Clamp(g) << 8) | Clamp(b);
		}
	}
}

HRESULT FrameGenerator::Generate(IMFSample* sample, REFGUID format, IMFSample** outSample)
{
	RETURN_HR_IF_NULL(E_POINTER, sample);
	RETURN_HR_IF_NULL(E_POINTER, outSample);
	*outSample = nullptr;
	Open();

	wil::com_ptr_nothrow<IMFMediaBuffer> mediaBuffer;
	RETURN_IF_FAILED(sample->GetBufferByIndex(0, &mediaBuffer));
	wil::com_ptr_nothrow<IMF2DBuffer2> buffer2D;
	BYTE* scanline;
	LONG pitch;
	BYTE* start;
	DWORD length;
	RETURN_IF_FAILED(mediaBuffer->QueryInterface(IID_PPV_ARGS(&buffer2D)));
	RETURN_IF_FAILED(buffer2D->Lock2DSize(MF2DBuffer_LockFlags_Write, &scanline, &pitch, &start, &length));

	// a camera's pace: at most 30 frames a second (a real webcam's reader waits for the next
	// frame too; without this a reader that asks non-stop would get hundreds of copies a second)
	static thread_local ULONGLONG last = 0;
	auto t = GetTickCount64();
	if (last && t - last < 33) Sleep((DWORD)(33 - (t - last)));
	last = GetTickCount64();

	const BYTE* frame = nullptr;
	auto now = (int64_t)GetTickCount64();
	if (_shared)
	{
		_shared->consumer_ms = now;                         // the feeder: "the camera is in use"
		if (_shared->seq > 0 && now - _shared->producer_ms < 1000)
		{
			int slot = _shared->newest_slot;
			if (slot >= 0 && slot < LCAM_SLOTS) frame = _shared->frames[slot];
		}
	}

	HRESULT hr = S_OK;
	if (format == MFVideoFormat_NV12)
	{
		if (frame && _width == LCAM_W && _height == LCAM_H)
		{
			for (UINT y = 0; y < _height; y++) CopyMemory(scanline + (size_t)y * pitch, frame + (size_t)y * LCAM_W, LCAM_W);
			BYTE* uv = scanline + (size_t)pitch * _height;
			const BYTE* suv = frame + (size_t)LCAM_W * LCAM_H;
			for (UINT y = 0; y < _height / 2; y++) CopyMemory(uv + (size_t)y * pitch, suv + (size_t)y * LCAM_W, LCAM_W);
		}
		else
		{
			FillGraphiteNV12(scanline, pitch, _width, _height);
		}
	}
	else
	{
		if (frame && _width == LCAM_W && _height == LCAM_H)
		{
			NV12ToRGB32(frame, LCAM_W, LCAM_H, scanline, pitch);
		}
		else
		{
			for (UINT y = 0; y < _height; y++)
			{
				DWORD* out = (DWORD*)(scanline + (size_t)y * pitch);
				for (UINT x = 0; x < _width; x++) out[x] = 0xFF2C2D30u;
			}
		}
	}
	buffer2D->Unlock2D();
	if (SUCCEEDED(hr))
	{
		_frame++;
		sample->AddRef();
		*outSample = sample;
	}
	return hr;
}
