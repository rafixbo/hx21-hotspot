# HX21: Stock Imou → OpenWrt 25.12.x

> Read this whole file before touching the bootloader. A wrong flash can
> brick the router. If OpenWrt is already running, skip this file entirely.

## Facts (verified)

- Device: Imou HX21 = LC-HX3001, MediaTek MT7981B, 256 MB DDR3,
  128 MB SPI-NAND (Foresee F35SQA001G), MT7531AE switch, MT7976C Wi-Fi.
- OpenWrt support: upstream commit `2462b36f0c` — "mediatek: add support
  for Imou HX21", merged Nov 2025, PR #20753. Stable branch: **25.12.x**.
- Firmware selector:
  `https://firmware-selector.openwrt.org/?version=25.12.4&target=mediatek%2Ffilogic&id=imou_hx21`
  (re-check for the latest 25.12.x — do not use a random mirror build.)

## Files you need (4)

```
openwrt-25.12.x-mediatek-filogic-imou_hx21-preloader.bin
openwrt-25.12.x-mediatek-filogic-imou_hx21-bl31-uboot.fip
openwrt-25.12.x-mediatek-filogic-imou_hx21-initramfs-recovery.itb
openwrt-25.12.x-mediatek-filogic-imou_hx21-squashfs-sysupgrade.itb
```

## Steps (summary — follow the community gist / OpenWrt forum, not just this)

1. **Get SSH on stock firmware** — two ways:
   - UART: open the case, GND/RX/TX to a USB-UART adapter, 115200 baud,
     `passwd`, then `dropbear -p 22`.
   - No-solder: log into the stock web UI and restore the community
     SSH-enabled config. After reboot the web password is `12345678`.
     (This is the method in the community guide; it depends on your
     stock firmware version — if the UI rejects the file, use UART.)
2. **Back up EVERYTHING, especially `Factory`** — over SSH:
   ```
   cat /proc/mtd
   dd if=/dev/mtd1 of=/tmp/BL2_backup.bin bs=1M count=1
   dd if=/dev/mtd2 of=/tmp/u-bootenv_backup.bin bs=512K count=1
   dd if=/dev/mtd3 of=/tmp/factory_backup.bin bs=2M count=1
   dd if=/dev/mtd4 of=/tmp/FIP_backup.bin bs=2M count=1
   ```
   Copy them to your PC with WinSCP/SCP **before** rebooting — `/tmp` is RAM.
   Losing `Factory` = losing Wi-Fi calibration / MACs. Do not skip this.
3. **Write the new FIP:** `mtd write openwrt-...-bl31-uboot.fip FIP`
4. **TFTP recovery:** PC static IP `192.168.1.254/24`, serve the
   `initramfs-recovery.itb` via TFTP, hold reset on boot. Wait for it to finish.
5. **Sysupgrade:** once OpenWrt has booted from RAM, do a normal sysupgrade
   with the `squashfs-sysupgrade.itb`.
6. **Write the new BL2 (preloader)** — only after the above works:
   ```
   opkg update && opkg install kmod-mtd-rw
   insmod mtd-rw i_want_a_brick=1
   mtd write openwrt-...-preloader.bin bl2
   ```

## Rules

- Wired Ethernet + stable power the whole time. No Wi-Fi, no power cut.
- Never flash a file for a different device (e.g. another Filogic router).
- If TFTP recovery fails, hold reset and retry — the bootloader's TFTP
  mode is the recovery path. If that is gone, you need UART / a programmer.
- After OpenWrt is up, set a root password, then run `openwrt/install.sh`
  from the main README.
