SUMMARY = "PlutoSky 7020 standalone OFDM daemons, FPGA/RF control CLI, and boot setup"
DESCRIPTION = "Installs pluto_ofdm_tx_daemon, pluto_ofdm_rx_daemon, pluto-rf-ctl, fpga-platform firmware images, and persistent boot initialization for PlutoSky 7020 (XC7Z020-CLG400 + AD9361)."
SECTION = "base"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = " \
    file://ofdm_standalone_common.h \
    file://pluto_ofdm_tx_daemon.c \
    file://pluto_ofdm_rx_daemon.c \
    file://pluto-rf-ctl \
    file://sdr-node-ctl \
    file://plutosky-init \
"

RDEPENDS:${PN} += "python3-core libiio-iiod libiio-tests"

inherit update-rc.d

INITSCRIPT_NAME = "plutosky-init"
INITSCRIPT_PARAMS = "defaults 95"

S = "${WORKDIR}"

do_compile() {
    ${CC} ${CFLAGS} ${LDFLAGS} -std=c99 -O2 -Wall -Wextra \
        -o pluto_ofdm_tx_daemon "${WORKDIR}/pluto_ofdm_tx_daemon.c"
    ${CC} ${CFLAGS} ${LDFLAGS} -std=c99 -O2 -Wall -Wextra \
        -o pluto_ofdm_rx_daemon "${WORKDIR}/pluto_ofdm_rx_daemon.c" -lm
}

do_install() {
    install -d "${D}${bindir}"
    install -m 0755 "${B}/pluto_ofdm_tx_daemon" "${D}${bindir}/pluto_ofdm_tx_daemon"
    install -m 0755 "${B}/pluto_ofdm_rx_daemon" "${D}${bindir}/pluto_ofdm_rx_daemon"
    install -m 0755 "${WORKDIR}/pluto-rf-ctl" "${D}${bindir}/pluto-rf-ctl"
    install -m 0755 "${WORKDIR}/sdr-node-ctl" "${D}${bindir}/sdr-node-ctl"

    install -d "${D}${sysconfdir}/init.d"
    install -m 0755 "${WORKDIR}/plutosky-init" "${D}${sysconfdir}/init.d/plutosky-init"

    install -d "${D}${nonarch_base_libdir}/firmware"
    for fw in "${WORKDIR}"/fpga_*.bit.bin; do
        if [ -f "${fw}" ]; then
            install -m 0644 "${fw}" "${D}${nonarch_base_libdir}/firmware/"
        fi
    done
}

FILES:${PN} += " \
    ${bindir}/pluto_ofdm_tx_daemon \
    ${bindir}/pluto_ofdm_rx_daemon \
    ${bindir}/pluto-rf-ctl \
    ${bindir}/sdr-node-ctl \
    ${sysconfdir}/init.d/plutosky-init \
    ${nonarch_base_libdir}/firmware \
"
