variable "BASE_IMAGE" {
  default = "lab5/jp7-base:cuda13.2-trt10.16"
}
variable "SLIM_BASE" {
  default = "lab5/jp7-base:cuda13.2-trt10.16"
}
variable "TRT_BASE" {
  default = "lab5/jp7-base:cuda13.2-trt10.16"
}
variable "COMPUTE_LEVEL" {
  default = "87"
}
variable "BASE_HOOK" {
  # noble-safe deadsnakes setup: apt-key is gone in Ubuntu 24.04, use signed-by
  default = <<EOT
if grep -iq "ubuntu" /etc/os-release; then
  apt-mark manual $(apt-mark showauto) 2>/dev/null || true
  sed -i "s/^Types: deb$/Types: deb deb-src/" /etc/apt/sources.list.d/ubuntu.sources 2>/dev/null || true
  . /etc/os-release
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates wget
  mkdir -p /etc/apt/keyrings
  wget -qO /etc/apt/keyrings/deadsnakes.asc "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xF23C5A6CF475977595C89F51BA6932366A755776"
  echo "deb [signed-by=/etc/apt/keyrings/deadsnakes.asc] https://ppa.launchpadcontent.net/deadsnakes/ppa/ubuntu $VERSION_CODENAME main" > /etc/apt/sources.list.d/deadsnakes.list
  rm -rf /var/lib/apt/lists/*
fi
EOT
}

target "_build_args" {
  args = {
    BASE_IMAGE = BASE_IMAGE,
    SLIM_BASE = SLIM_BASE,
    TRT_BASE = TRT_BASE,
    COMPUTE_LEVEL = COMPUTE_LEVEL,
    BASE_HOOK = BASE_HOOK
  }
  platforms = ["linux/arm64"]
}

target wget {
  dockerfile = "docker/main/Dockerfile"
  target = "wget"
  inherits = ["_build_args"]
}

target deps {
  dockerfile = "docker/main/Dockerfile"
  target = "deps"
  inherits = ["_build_args"]
}

target rootfs {
  dockerfile = "docker/main/Dockerfile"
  target = "rootfs"
  inherits = ["_build_args"]
}

target wheels {
  dockerfile = "docker/main/Dockerfile"
  target = "wheels"
  inherits = ["_build_args"]
}

target "tensorrt-jp7" {
  dockerfile = "docker/tensorrt/Dockerfile.jp7"
  context = "."
  contexts = {
    wget = "target:wget",
    wheels = "target:wheels",
    deps = "target:deps",
    rootfs = "target:rootfs"
  }
  target = "frigate-tensorrt"
  inherits = ["_build_args"]
}
