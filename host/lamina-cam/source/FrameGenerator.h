#pragma once
// Lamina Cam: frames come from lamina-cam.exe through shared memory (lamina_cam_shared.h), not
// drawn here. (VCamSample drew a test picture with Direct2D; that part is gone.) CPU only.
#include "..\lamina_cam_shared.h"

class FrameGenerator
{
	UINT _width;
	UINT _height;
	ULONGLONG _frame;
	HANDLE _mapping;
	LaminaCamShared* _shared;

	void Open();

public:
	FrameGenerator() :
		_width(0),
		_height(0),
		_frame(0),
		_mapping(nullptr),
		_shared(nullptr)
	{
	}

	~FrameGenerator()
	{
		if (_shared) UnmapViewOfFile(_shared);
		if (_mapping) CloseHandle(_mapping);
	}

	HRESULT SetD3DManager(IUnknown* manager, UINT width, UINT height) { return S_OK; }
	const bool HasD3DManager() const { return false; }
	HRESULT EnsureRenderTarget(UINT width, UINT height);
	HRESULT Generate(IMFSample* sample, REFGUID format, IMFSample** outSample);
};
