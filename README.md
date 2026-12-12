# OpenStick Image Builder
Image builder for MSM8916 based 4G modem dongles

This builder uses the precompiled kernel, modules and device trees from the `linux-image` **deb** package of the [linux-MSM8916](https://github.com/mrrdmr/linux-MSM8916/releases) releases for Qualcomm MSM8916 devices. The newest release that ships a kernel deb is installed automatically; set `KERNEL_TAG` in `scripts/debootstrap.sh` (e.g. `0.02`) to pin a specific release.

> [!NOTE]
> This branch generates a `debian` image, use the [alpine branch](https://github.com/kinsamanka/OpenStick-Builder/tree/alpine) for an `alpine` image.

## Build Instructions
### Build locally
This has been tested to work on **Ubuntu 22.04** and on the GitHub Actions `ubuntu-latest` (**Ubuntu 26.04**) runner
- clone
  ```shell
  git clone --recurse-submodules https://github.com/mrrdmr/OpenStick-Builder.git
  cd OpenStick-Builder/
  ```
#### Quick
- build
  ```shell
  cd OpenStick-Builder/
  sudo ./build.sh
  ```
#### Detailed
- install dependencies
  ```shell
  sudo scripts/install_deps.sh
  ```
- build hyp and lk2nd

  these custom bootloader allows basic support for `extlinux.conf` file, similar to u-boot and depthcharge.
  It is built for the default board (**UFI001C**), other boards need the matching `LK2ND_COMPATIBLE` (see the script).
  ```shell
  sudo scripts/build_hyp_aboot.sh
  ```
- extract Qualcomm firmware

  extracts the bootloader and creates a new partition table that utilizes the full emmc space
  ```shell
  sudo scripts/extract_fw.sh
  ```
- create rootfs using debootstrap
  ```shell
  sudo scripts/debootstrap.sh
  ```

- build gadget-tools
  ```shell
  sudo scripts/build_gt.sh
  ```
- create images
  ```shell
  sudo scripts/build_images.sh
  ```

The generated firmware files will be stored under the `files` directory

### On the cloud using Github Actions
1. Fork this repo
2. Run the [Build workflow](../../actions/workflows/build.yml)
   - click and run ***Run workflow***
   - once the workflow is done, click on the workflow summary and then download the resulting artifact

## Customizations
Edit [`scripts/setup.sh`](scripts/setup.sh) to add/remove packages. Note that this script is running inside the `chroot` environment.

## Firmware Installation
> [!WARNING]  
> The following commands can potentially brick your device, making it unbootable. Proceed with caution and at your own risk!

> [!IMPORTANT]  
> Make sure to perform a backup of the original firmware using the command `edl rf orig_fw.bin`

### Prerequisites
- [EDL](https://github.com/bkerler/edl)
- Android fastboot tool
  ```
  sudo apt install fastboot
  ```

### Steps
- Enter Qualcom EDL mode using this [guide](https://wiki.postmarketos.org/wiki/Zhihe_series_LTE_dongles_(generic-zhihe)#How_to_enter_flash_mode)
- Backup required partitions

  The following files are required from the original firmware:
  
     - `fsc.bin`
     - `fsg.bin`
     - `modem.bin`
     - `modemst1.bin`
     - `modemst2.bin`
     - `persist.bin`
     - `sec.bin`

  Skip this step if these files are already present
  ```shell
  for n in fsc fsg modem modemst1 modemst2 persist sec; do
      edl r ${n} ${n}.bin
  done
  ```
- Install `aboot`
  ```shell
  edl w aboot aboot.mbn
  ```
- Reboot to fastboot
  ```shell
  edl e boot
  edl reset
  ```
- Flash firmware
  ```shell
  fastboot flash partition gpt_both0.bin
  fastboot flash aboot aboot.mbn
  fastboot flash hyp hyp.mbn
  fastboot flash rpm rpm.mbn
  fastboot flash sbl1 sbl1.mbn
  fastboot flash tz tz.mbn
  fastboot flash boot boot.bin
  fastboot flash rootfs rootfs.bin
  ```
- Restore original partitions
  ```shell
  for n in fsc fsg modem modemst1 modemst2 persist sec; do
      fastboot flash ${n} ${n}.bin
  done
  ```
- Reboot
  ```shell
  fastboot reboot
  ```

## Post-Install
- USB gadget: the default scheme is [`ncm-acm.scheme`](configs/templates/ncm-acm.scheme) (loaded by `usb-gadget.service`)
  - `usb0`: NCM network interface, shared by NetworkManager (192.168.5.1)
  - `ttyGS0`: CDC ACM serial console (115200 baud) with root auto-login
  - the other schemes from `configs/templates` are installed to `/etc/gt/templates`; to switch on the device
    ```shell
    gt rm -rf ncm-acm
    gt load rndis-os-desc.scheme rndis
    ```
    and edit `/etc/systemd/system/usb-gadget.service` to keep the change after a reboot

- Network configuration
  
  | wlan0 | |
  | ----- | ---- |
  | ssid | Openstick |
  | password | openstick |
  | ip addr | 192.168.4.1 |

  | usb0 | |
  | ----- | ---- |
  | ip addr | 192.168.5.1 |

- Default user
  
  | | |
  | ----- | ---- |
  | username | user |
  | password | 1 |

- The image is built for **UFI001C** (`thwc,ufi001c`) by default. If your device is based on another board, modify `/boot/extlinux/extlinux.conf` to use the correct devicetree
  ```shell
  sed -i 's/thwc-ufi001c/<BOARD>/' /boot/extlinux/extlinux.conf
  ```

  where `<BOARD>` is (the kernel deb ships its dtbs under `/dtbs/<kernel-version>/qcom/`)
     - `yiming-uz801v3` for **UZ801 v3** boards
     - `thwc-uf896` for **UF896** boards
     - `generic-ufi001b` for **UFI001B** boards
     - `generic-uf02` for **UF02** boards
     - `generic-hmuf02v5` for **HMUF02-V05** boards
     - `generic-mf800b` for **MF800** boards
     - `jz01-45-v33` (from this repo's `dtbs/`) for **JZxxx** boards
     - `fy-mf800` (from this repo's `dtbs/`) for older **MF800** boards

  Board specific bootloader features (e.g. the recovery button) require an `aboot.mbn` built with the matching `LK2ND_COMPATIBLE` in `scripts/build_hyp_aboot.sh`.

- To maximize the `rootfs` partition
  ```shell
  resize2fs /dev/disk/by-partlabel/rootfs
  ```

- To update the kernel of the `debian` image, install the deb from the [releases](https://github.com/mrrdmr/linux-MSM8916/releases) page
  ```shell
  wget https://github.com/mrrdmr/linux-MSM8916/releases/download/<tag>/linux-image-<version>-msm8916_<debversion>_arm64.deb
  sudo dpkg -i linux-image-<version>-msm8916_<debversion>_arm64.deb
  ```

  `<tag>` is the release tag and `<version>` the kernel version, e.g. `0.02` and `7.3.8`.
  The package installs `/boot/vmlinuz`, picks the devicetree matching the running board from
  `/proc/device-tree/compatible`, rewrites `/boot/extlinux/extlinux.conf` and runs `depmod`.
  The previous kernel stays available as `/boot/vmlinuz-<old-version>` for rollback.
