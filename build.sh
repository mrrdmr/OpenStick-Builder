#!/bin/sh -e
# Build everything locally, in the same order as .github/workflows/build.yml:
#   deps -> hyp/aboot -> firmware -> rootfs (setup.sh runs inside debootstrap)
#   -> patched ModemManager -> Venus/WCNSS firmware -> AmneziaWG tools
#   -> gadget-tools -> net-web -> images (files/, debs/, out/).
#
# Environment:
#   AWG_TOOLS=0        skip building the AmneziaWG tools (as the workflow's
#                      awg_tools=false input)
#   AWGT_VERSION=tag   amneziawg-tools release tag, "latest" or empty = newest
#   NET_WEB=0          skip building the net-web web UI (as the workflow net_web=false input)
AWG_TOOLS=${AWG_TOOLS:-1}
AWGT_VERSION=${AWGT_VERSION:-latest}
NET_WEB=${NET_WEB:-1}
export AWGT_VERSION

printf 'Install dependencies\n\n'
scripts/install_deps.sh

printf '\nBuild hyp and aboot firmware\n\n'
scripts/build_hyp_aboot.sh

printf '\nExtract MSM8916 firmware\n\n'
scripts/extract_fw.sh

printf '\nCreate rootfs\n\n'
scripts/debootstrap.sh

printf '\nBuild ModemManager (patched for the UFI001C modem)\n\n'
scripts/build_modemmanager.sh

printf '\nInstall firmware (Venus + WCNSS NV)\n\n'
scripts/install_firmware.sh

if [ "$AWG_TOOLS" = 1 ]; then
    case "$AWGT_VERSION" in
        *[!A-Za-z0-9._-]*) echo "invalid awg_version: $AWGT_VERSION" >&2; exit 1 ;;
    esac
    printf '\nBuild AmneziaWG tools (awg, awg-quick)\n\n'
    scripts/build_awg_tools.sh
fi

printf '\nBuild gadget-tools\n\n'
scripts/build_gt.sh

printf '\nBuild ssreqd (QMI SSREQ server)\n\n'
scripts/build_ssreqd.sh

# net-web is optional (NET_WEB=0 skips it, like the workflow net_web input)
if [ "$NET_WEB" = 1 ]; then
    printf '\nBuild net-web (web UI for net-ctl.sh)\n\n'
    scripts/build_net_web.sh
fi

printf '\nCreate images\n\n'
scripts/build_images.sh
