# TEMPORARY CARRY (confidential credential demo): odh-openshell-supervisor
# v0.1.10-rhaiv.0 with kbs-resource.patch.
#
# With supervisor_runtime_class_name the supervisor runs in its own Pod from
# this image, and it is the process that reads the sandbox's provider
# credentials from the gateway. kbs-resource.patch (the same file as
# openshell-sandbox-carry/kbs-resource.patch) resolves a provider value of the
# form kbs:///<repository>/<type>/<tag> through the Confidential Data Hub in
# the supervisor's confidential Kata guest (127.0.0.1:8006), which attests the
# guest to the Trustee. A value without that scheme is unchanged.
#
# The binary is rebuilt from the same downstream commit and features as
# deploy/docker/Dockerfile.konflux.supervisor (dynamically linked against
# glibc) and replaces /openshell-supervisor in the official image.
#
# Drop this carry once OpenShell resolves Trustee resources natively.

ARG BASE_IMAGE=quay.io/opendatahub/odh-openshell-supervisor@sha256:c2c8e9d3d19a1612074df0f637078064cff45b92d35c74b116a72fb503b3c1bc

FROM registry.access.redhat.com/ubi9/ubi:9.8@sha256:25a147defd01e19674714f55d17538c8dbe55d8c305fa157ecc3f9c8977b05b6 AS builder
ARG OPENSHELL_URI=https://github.com/opendatahub-io/openshell.git
ARG OPENSHELL_COMMIT=c2775b8df05619cdd57cb354ea8cd829ec79ee40
ARG OPENSHELL_VERSION=0.1.10-rhaiv.0
ARG RUST_VERSION=1.95.0
RUN dnf install -y --nodocs --setopt=install_weak_deps=0 \
        gcc gcc-c++ make cmake openssl-devel git-core xz binutils \
    && dnf clean all
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
        | sh -s -- -y --profile minimal --default-toolchain "${RUST_VERSION}"
ENV PATH=/root/.cargo/bin:${PATH} CARGO_REGISTRIES_CRATES_IO_PROTOCOL=sparse
WORKDIR /build
RUN git init -q . \
    && git remote add origin "${OPENSHELL_URI}" \
    && git fetch -q --depth 1 origin "${OPENSHELL_COMMIT}" \
    && git checkout -q --detach FETCH_HEAD
COPY kbs-resource.patch /tmp/kbs-resource.patch
# Fails if the downstream source no longer matches the reviewed patch.
RUN git apply --check /tmp/kbs-resource.patch \
    && git apply /tmp/kbs-resource.patch \
    && rm -rf .git
RUN set -eu; \
    RUST_TARGET="$(uname -m)-unknown-linux-gnu"; \
    export OPENSHELL_GIT_VERSION="${OPENSHELL_VERSION#v}"; \
    cargo build --locked --release --target "${RUST_TARGET}" \
        --package openshell-supervisor --bin openshell-supervisor \
        --no-default-features --features defaults-without-telemetry; \
    install -D -m 0555 "target/${RUST_TARGET}/release/openshell-supervisor" /out/openshell-supervisor; \
    readelf -l /out/openshell-supervisor | grep -q 'Requesting program interpreter' \
        || { echo "openshell-supervisor must be dynamically linked against glibc" >&2; exit 1; }; \
    grep -qa 'credential resolved from the Confidential Data Hub' /out/openshell-supervisor \
        || { echo "openshell-supervisor is missing the kbs-resource patch" >&2; exit 1; }

FROM ${BASE_IMAGE}
COPY --from=builder --chmod=0555 /out/openshell-supervisor /openshell-supervisor
LABEL io.openshell.saw.carry="kbs-resource" \
      io.openshell.saw.carry.base="odh-openshell-supervisor v0.1.10-rhaiv.0" \
      io.openshell.saw.carry.source="opendatahub-io/openshell c2775b8df05619cdd57cb354ea8cd829ec79ee40"
