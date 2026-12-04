# Lamina Cam (PC side)

The Lamina's USB camera, shown to every app on the PC as a camera called "Lamina Cam".

- `source/`: the media source that Windows' Frame Server loads, a fork of
  [VCamSample](https://github.com/smourier/VCamSample) (MIT, see `LICENSE-VCamSample-MIT.txt`).
  Its Direct2D test picture is replaced by the frames in shared memory
  (`lamina_cam_shared.h`). It has a new CLSID and runs on the CPU only.
- `feeder/lamina-cam.cpp`: creates the camera with `MFCreateVirtualCamera` (Windows 11, no
  driver) and receives the Lamina's JPEG frames on the calls channel (UDP 47910, forwarded by
  lamina-hostlink). It decodes them with WIC, scales them to 1280x720 NV12 and publishes them.
  It asks the Lamina for its camera only while an app has Lamina Cam open.
- `test/`: `camsend.py` (a fake Lamina) and `camread.exe` (a fake call app). These are for
  `.github/workflows/lamina-cam.yml`, which reports numbers only.

Admin is needed once, at install: registering `LaminaCamSource.dll` (regsvr32) from a folder
that the Frame Server can read, and the LaminaCam service.
