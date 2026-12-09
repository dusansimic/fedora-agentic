# check=skip=InvalidDefaultArgInFrom
ARG BASE_IMAGE=ghcr.io/ublue-os/ucore-minimal
ARG BASE_TAG=stable

# Build context. Only these directories enter the build.
# keys/ holds cosign.pub (optional; the directory always exists via .gitkeep).
FROM scratch AS ctx
COPY build_files /build_files
COPY system_files /system_files
COPY keys /keys

FROM ${BASE_IMAGE}:${BASE_TAG}

# Changes when any build input changes (set by `mise run build`); busts the RUN cache.
ARG CTX_HASH=none

RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=cache,dst=/var/cache \
    --mount=type=tmpfs,dst=/tmp \
    --mount=type=secret,id=GITHUB_TOKEN,required=false \
    /ctx/build_files/build.sh

RUN bootc container lint
