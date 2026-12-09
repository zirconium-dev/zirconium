image := env("IMAGE_FULL", "localhost/zirconium:latest")
image_name := "zirconium"
filesystem := env("BUILD_FILESYSTEM", "btrfs")
just := just_executable()

iterate-sysupdate $IMAGE_NAME=image_name:
    #!/usr/bin/env bash
    set -xeuo pipefail
    {{ just }} build-sysupdate
    LATEST_IMAGE="$(find mkosi.output -iname "${IMAGE_NAME^}_*_$(uname -m | tr '_' '-' | sed 's/aarch/arm/').raw" | tail -n-1)"
    qemu-img resize "${LATEST_IMAGE}" +40G
    vmbuddy -f "${LATEST_IMAGE}"

iterate-bootc:
    #!/usr/bin/env bash
    set -xeuo pipefail
    {{ just }} build
    sudo {{ just }} load
    sudo {{ just }} lint
    sudo {{ just }} rechunk
    sudo env BUILD_BASE_DIR=/tmp {{ just }} disk-image
    vmbuddy -f /tmp/bootable.img

build: build-ostree

build-ostree:
    mkosi -B --debug-shell --profile=base,base-desktop,bootc-ostree,brew,zirconium-bootc-ostree

build-sysupdate:
    mkosi -B --debug-shell --profile=base,base-desktop,sysupdate,brew

vm-sysupdate:
    dd if=/dev/zero of=$(find "./mkosi.output" -maxdepth 1 -iname "{{ image_name }}*x86-64.raw") bs=1G count=0 seek=50
    vmbuddy $(find "./mkosi.output" -maxdepth 1 -iname "{{ image_name }}*x86-64.raw")

build-iso $iso_name=image_name $EMBEDDED_IMAGE="ghcr.io/zirconium-dev/zirconium:latest":
    {{ just }} build-iso-chroot $EMBEDDED_IMAGE
    {{ just }} pack-iso-chroot $iso_name

iterate-iso: build-iso

build-iso-chroot $EMBEDDED_IMAGE=image:
    #!/usr/bin/env bash
    mkosi -B -E "LIVEISO_TARGET_IMAGE=${EMBEDDED_IMAGE}" --debug-shell --profile=liveiso-bootc-ostree,base,base-desktop

pack-iso-chroot $iso_name=image_name $IMAGE_NAME=image_name:
    #!/usr/bin/env bash
    set -x
    LATEST_IMAGE="$(find mkosi.output -iname "${IMAGE_NAME^}_*_$(uname -m | tr '_' '-' | sed 's/aarch/arm/')" | tail -n-1)"
    # We need root because of xorriso
    TARGET_WORKING_DIR="${TARGET_WORKING_DIR:-$(realpath .)}"
    mkdir -p "${TARGET_WORKING_DIR}/out" "${TARGET_WORKING_DIR}/work"
    sudo podman run --rm -it --privileged \
     -v "$(realpath .)/lonicera:/lonicera:Z,ro" \
     -v "./${LATEST_IMAGE}:/input:Z,ro" \
     -v "${TARGET_WORKING_DIR}/out:/out:Z,rw" \
     -v "${TARGET_WORKING_DIR}/work:/tmp/work:Z,rw" \
     -w /tmp/work \
     -e LONICERA_INCREMENTAL=1 \
     -e LONICERA_DISTRO_UGLYNAME="zirconium" \
     -e LONICERA_OUTPUT_ISO_NAME="${iso_name:-"${LONICERA_DISTRO_UGLYNAME}"}" \
     -e LONICERA_OUTPUT_NAME="${IMAGE_NAME}" \
     fedora:latest \
     sh -c 'dnf install -y erofs-utils dosfstools squashfs-tools mtools xorriso && /lonicera/lonicera /input /out'
    (cd "${TARGET_WORKING_DIR}/out" && sha256sum "${iso_name}.iso" | tee "${iso_name}.iso-CHECKSUM")

lint:
    podman run --rm -it --entrypoint=bootc {{ image }} container lint

load:
    #!/usr/bin/env bash
    set -x
    podman load -i "$(find mkosi.output/* -maxdepth 0 -type d -printf "%T@ ,%p\n" -iname "_*" -print0 | sort -n | head -n1 | cut -d, -f2)" -q | cut -d: -f3 | xargs -I{} podman tag {} {{image}}

bootc *ARGS:
    podman run \
        --rm --privileged --pid=host \
        -it \
        -v /sys/fs/selinux:/sys/fs/selinux \
        -v /etc/containers:/etc/containers:Z \
        -v /var/lib/containers:/var/lib/containers:Z \
        -v /dev:/dev \
        -v "${BUILD_BASE_DIR:-.}:/data" \
        --security-opt label=type:unconfined_t \
        "{{image}}" bootc {{ARGS}}

disk-image $filesystem=filesystem:
    #!/usr/bin/env bash
    if [ ! -e "${BUILD_BASE_DIR:-.}/bootable.img" ] ; then
        fallocate -l 20G "${BUILD_BASE_DIR:-.}/bootable.img"
    fi
    {{ just }} bootc install to-disk --generic-image --bootloader grub --via-loopback /data/bootable.img --filesystem "${filesystem}" --wipe

rechunk $image_name=image:
    #!/usr/bin/env bash
    set -xeuo pipefail

    CHUNKAH_OUTPUT_DIR="$(mktemp -d)"
    CHUNKAH_CONFIG_FILE="$(mktemp)"

    trap 'rm -f "${CHUNKAH_CONFIG_FILE}"; rm -rf "${CHUNKAH_OUTPUT_DIR}"' EXIT
    podman inspect "${image_name}" > "${CHUNKAH_CONFIG_FILE}"

    podman run --rm "--mount=type=image,src=${image_name},target=/chunkah" \
        -v "${CHUNKAH_CONFIG_FILE}:/chunkah-config.json:ro,Z" \
        -v "${CHUNKAH_OUTPUT_DIR}:/run/out:Z" \
        quay.io/coreos/chunkah:latest build \
        --verbose \
        --compressed \
        --max-layers 256 \
        --config /chunkah-config.json \
        --output oci:/run/out/chunked

    CHUNKED_IMAGE="$(podman pull "oci:${CHUNKAH_OUTPUT_DIR}/chunked")"
    podman tag "${CHUNKED_IMAGE}" "${image_name}"

clean:
    mkosi clean
    sudo rm -rf mkosi.tools/ mkosi.cache/ mkosi.output/ out/ work
