# Frigate on JetPack 7.2 (Jetson Orin) — Build & Port Notes

Frigate `v0.18.0-beta1` built and GPU-verified on **JetPack 7.2** (L4T r39.2, CUDA 13.2,
TensorRT 10.16, Ubuntu 24.04, Python 3.12 host) for the Jetson **Orin** family (sm_87).
There is no upstream `tensorrt-jp7` image ([discussion #23388]); this branch is a working
port, validated end-to-end on an AGX Orin 64 GB with a live 2560×1920 H.264 RTSP camera.

[discussion #23388]: https://github.com/blakeblackshear/frigate/discussions/23388

## Results

| Check | Result |
|---|---|
| Container boot (s6, nginx, go2rtc, FastAPI) | healthy |
| onnxruntime-gpu 1.23.0 CUDA EP (real kernel run) | OK |
| onnxruntime-gpu 1.23.0 TensorRT EP (real session) | OK |
| Live camera, YOLOv9-t 320 via `onnx` detector | **~10 ms inference**, GPU 29–44 % |
| Hardware decode `h264_nvv4l2dec` (NVDEC, ffmpeg 8.0.1-nvidia) | OK, 5 fps steady |
| Image size | 33.6 GB on the dev base; **15.9 GB** on the runtime base (`-slim`), same 10 ms inference |

## Architecture — what differs from the jp5/jp6 images

1. **Detector**: the classic `tensorrt_demos`/libyolo engine pipeline is dropped — its
   API predates TensorRT 10 and does not compile. Detection runs through Frigate's
   **`onnx` detector** with the onnxruntime **TensorRT/CUDA execution providers**.
2. **onnxruntime-gpu**: no prebuilt wheel exists anywhere for aarch64 + CUDA 13 + sm_87
   (PyPI is x86-only; jetson-ai-lab stops at JP6; SBSA wheels are sm_90; Thor wheels are
   sm_121 — they list the providers but die with `cudaErrorNoKernelImageForDevice`).
   Wheels are built from source with [straga/jetson-jp7-onnxruntime]
   (`CMAKE_CUDA_ARCHITECTURES=87`, `--use_tensorrt`): **cp311** (used by these images —
   Frigate pins Python 3.11) and cp312.
3. **ffmpeg**: NVIDIA's prebuilt **ffmpeg 8.0.1-nvidia** from the public
   `repo.download.nvidia.com/jetson/ffmpeg r39.2` apt repo, exposed to Frigate as
   version `"jetson"`. Decoders: `h264_nvv4l2dec`, `hevc_nvv4l2dec`, `*_cuvid`.
   The legacy hand-compiled `nvmpi` ffmpeg is gone, so **do not use
   `preset-jetson-h264/h265`** (they reference `h264_nvmpi`) — see Camera config below.

[straga/jetson-jp7-onnxruntime]: https://github.com/straga/jetson-jp7-onnxruntime

## Build

Everything runs on a Jetson Orin with JetPack 7.2, Docker + nvidia runtime, and
~40 GB free disk (put Docker's `data-root` — and, on Docker ≥29, **containerd's `root`**,
since the containerd snapshotter stores the layers — on an NVMe).

```sh
# 1. Base images + onnxruntime wheels (straga's kit + this port's additions)
git clone <your-fork>/jetson-jp7-onnxruntime && cd jetson-jp7-onnxruntime
make base                                   # dev base: CUDA 13.2 + TRT 10.16 (for compiling)
docker build -f docker/base/Dockerfile.runtime \
  -t lab5/jp7-base-runtime:cuda13.2-trt10.16 docker/base   # runtime base (for serving)
make ort                                    # cp312 wheel  (~2 h on AGX MAXN, ~4 h on Nano)
# cp311 wheel (what Frigate needs): deadsnakes 3.11 inside the same base
docker run --name ort311 -v $PWD/dist311:/wheels -v $PWD/scripts:/scripts:ro \
  -e WHEEL_OUT=/wheels lab5/jp7-base:cuda13.2-trt10.16 \
  bash /scripts/build_onnxruntime_cp311.sh

# 2. Frigate image
git clone -b jp7-port <your-fork>/frigate && cd frigate
cp ../jetson-jp7-onnxruntime/dist311/onnxruntime_gpu-*-cp311-*.whl docker/tensorrt/jp7-wheels/
make version
BASE=lab5/jp7-base-runtime:cuda13.2-trt10.16
BASE_IMAGE=$BASE SLIM_BASE=$BASE TRT_BASE=$BASE \
  docker buildx bake --file=docker/tensorrt/trt-jp7.hcl tensorrt-jp7 \
  --set tensorrt-jp7.tags=frigate:0.18.0-beta1-tensorrt-jp7 --load
```

New files in this branch: `docker/tensorrt/Dockerfile.jp7`, `docker/tensorrt/trt-jp7.hcl`.

## The port fixes (each is a commit on this branch)

| # | Fix | Why |
|---|---|---|
| 1 | `BASE_HOOK` rewritten for noble | `apt-key` was removed in Ubuntu 24.04 → deadsnakes via `signed-by` keyring; Python 3.11 still comes from deadsnakes (noble ships 3.12) |
| 2 | Enable `deb-src` in noble's deb822 `ubuntu.sources` | `apt-get build-dep nginx` needs source URIs; noble disables them by default |
| 3 | Skip `mesa-teflon-delegate` on the jp7 base | Debian-bookworm-only package (ARM Mali NPU delegate), pointless on Jetson, and its backports repo isn't signed for Ubuntu |
| 4 | `mkdir -p /usr/local/bin` before the yq download | the CUDA-dev purge in `install_deps.sh` can delete the dir when it empties → curl exit 23 |
| 5 | `mkdir -p /opt` before the MemryX runtime move | same purge side effect |
| 6 | nvidia ffmpeg: install `libegl1 libgles2` | NVIDIA's ffmpeg deb under-declares its GL deps → `libEGL.so.1` load failure kills go2rtc **and** Frigate |
| 7 | `BASE_HOOK`: `apt-mark manual $(apt-mark showauto)` | upstream's `apt-get autoremove --purge` otherwise strips libcublas/cuDNN/TRT runtime libs on this base → ORT EPs fail with `libcublasLt.so.13: cannot open shared object file` |

## Model export (YOLOv9-t, 320×320)

Frigate's documented WongKinYiu workflow, with two era-specific pins:

```sh
docker run --rm -v $PWD:/out python:3.11 bash -c '
  apt-get update -qq && apt-get install -y -qq git wget libgl1 libglib2.0-0
  pip install -q "torch==2.5.1" "torchvision==0.20.1" "numpy<2" onnx onnxsim onnxruntime \
      opencv-python-headless pyyaml requests scipy tqdm pandas seaborn matplotlib psutil ipython
  git clone --depth 1 https://github.com/WongKinYiu/yolov9 /y && cd /y
  wget -q https://github.com/WongKinYiu/yolov9/releases/download/v0.1/yolov9-t-converted.pt
  python3 export.py --weights ./yolov9-t-converted.pt --imgsz 320 --simplify --include onnx
  cp yolov9-t-converted.onnx /out/yolov9-t-320.onnx'
```

- `torch==2.5.1`: torch ≥2.6 flips `torch.load(weights_only=True)` and refuses the old checkpoint.
- `ipython`: imported unconditionally by the repo.
- The export produces IR 7 / opset 12 — loads in ORT 1.23 as-is (no IR downgrade needed).

## Camera config pattern

```yaml
detectors:
  onnx:
    type: onnx

model:
  model_type: yolo-generic
  width: 320
  height: 320
  input_tensor: nchw
  input_dtype: float
  path: /config/model_cache/yolov9-t-320.onnx

cameras:
  example_cam:
    ffmpeg:
      hwaccel_args: -c:v h264_nvv4l2dec   # NOT preset-jetson-h264 (nvmpi is gone)
      inputs:
        - path: rtsp://user:pass@host:554/stream
          roles: [detect]
```

## Run

```sh
docker run -d --name frigate --runtime nvidia --shm-size=1g \
  -v /path/config:/config -v /path/storage:/media/frigate \
  -p 5000:5000 -p 8554:8554 frigate:0.18.0-beta1-tensorrt-jp7
```

Smoke-test GPU inference inside the running container with the tests from the
onnxruntime kit (`tests/test_cuda_ep.py`, `tests/test_trt_ep.py`) — a wheel built for the
wrong SM lists the providers happily and only fails at kernel launch.

Note: ORT emits a cosmetic warning `GPU device discovery failed … /sys/class/drm/card1/device/vendor`
on Jetson (iGPU has no DRM vendor node). Ignore it.

## Known gaps / TODO

- `preset-jetson-*` ffmpeg presets still reference `nvmpi`; either keep explicit
  `hwaccel_args` (above) or patch `frigate/ffmpeg_presets.py` to `nvv4l2dec`.
- The classic `tensorrt` detector plugin (and `YOLO_MODELS` engine generation) is
  unavailable on JP7 — `onnx` detector only.
- MemryX/Hailo/etc. runtimes are still installed by the shared `install_deps.sh`;
  they could be skipped on jp7 for a smaller image.
- Wheels are release assets (too big for git): `onnxruntime_gpu-1.23.0-cp311/-cp312-…-linux_aarch64.whl`.
