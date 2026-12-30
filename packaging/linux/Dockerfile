# Ubuntu 20.04 (glibc 2.31 + libstdc++ 3.4.28) builder image for Linux desktop releases.
# Preinstalls all 19 release build/packaging packages and pre-creates Flutter cache directories
# so build-desktop-linux skips runtime apt-get and restores bare-runner Flutter caches read-only.
FROM ubuntu:20.04@sha256:8feb4d8ca5354def3d8fce243717141ce31e2c428701f6682bd2fafe15388214

LABEL org.opencontainers.image.source="https://github.com/baros4294/bistre" \
      org.opencontainers.image.description="Bistre Linux x64 glibc 2.31 desktop release builder" \
      org.opencontainers.image.licenses="MIT"

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      git \
      unzip \
      xz-utils \
      zip \
      jq \
      file \
      clang \
      lld \
      cmake \
      ninja-build \
      pkg-config \
      libgtk-3-dev \
      liblzma-dev \
      rpm \
      dpkg-dev \
      binutils \
      appstream && \
    rm -rf /var/lib/apt/lists/* && \
    mkdir -p /opt/hostedtoolcache /home/runner/.pub-cache
