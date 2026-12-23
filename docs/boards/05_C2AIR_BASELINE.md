# C2Air (Allwinner V821B, riscv32) board and baseline

> **STATUS:** CURRENT
>
> Merged 2026-11-30 from three documents of the C2Air research repo (archive): the board reference, the
> kernel/baseline record and the product rootfs spec, at their 2026-10-28 state (unit on iteration 21). Material
> not imported into this repository (iteration images and logs, flash backups, stock dumps, the f-io reference
> copy, kernel tarballs, prebuilt binaries) stays in the C2Air research repo (archive) and is named by that role.
> Updated 2026-11-30: the unit runs the CCPA baseline structure (2.1-2.4, 2.10); iterations 1-22 are history (4).

The Carlinkit C2Air is a USB-C CarPlay/Android Auto adapter: Allwinner V821B (1x rv32imafdc Andes core), 64 MiB
DDR2, 16 MiB SPI NOR (XTX XT25F128F), AIC8800D80 Wi-Fi (SDIO) + Bluetooth (UART), Apple MFi Authentication
Coprocessor 3.0 on I2C, a chain of 3 RGB LEDs, one hidden service button, USB-C device port only. Stock U-Boot is
kept; everything after it is ours: the CCPA baseline structure (Linux 7.2.15 with the recovery initramfs built in,
a read-only squashfs rootfs, the OCBM overlay region, the `customer` persist archive), built by the shared
`baseline/build.sh BOARD=riscv-v821b`.

The board recipe lives in `baseline/riscv-v821b/` (directory table: `baseline/riscv-v821b/README.md`); shared
recovery and rootfs files are in `baseline/common/`. `initramfs/` and `userspace/` there are the research-era
material and are not used by the build.

Base: the LIVI Link recipe by f-io (https://github.com/f-io/LIVI, V821B: `scripts/livi-link/riscv/v821b`, release
v9.4.0; based on LIVI by Lasse Heitgres). Licences and the per-file list: `NOTICE.md` section "C2Air". The AIC8800
firmware in use is the AICSemi SDK 0509 set (friendlyarm), not LIVI's radxa set.

OCBM status (2026-11-30): the complete OCBM set runs from the OCBM overlay on this unit; wireless CarPlay and
wireless Android Auto tested from the macOS host app (2.1). Wired phone projection: the C2Air has no open USB port
for a phone.

Conventions: UNVERIFIED = not measured or from an unchecked source. Sizes in bytes unless marked. "IMG+0xN" = offset
in the gunzipped stock kernel Image (vaddr = 0xC0000000 + offset); "BOOT0 0xN" = offset in the stock `uboot`
partition dump; "LIVE" = read on the unit with our kernel.

Evidence used for the hardware section (all in the archive): the stock kernel DTB (byte-identical to the DTB inside
the stock `boot` partition at 0x2e2800), boot0's parameter DTB, the stock U-Boot env, the stock boot image
(`ANDROID!` v2, kernel gz at 0x800), the first 0x60000 of the stock flash dump (`eGON.BT0` + OpenSBI + U-Boot
2018.07), stock dmesg at loglevel 3 and a UART boot log at loglevel 8, runtime probes, the stock rootfs/customer
squashfs, f-io's DTS/dtsi, CCU and pinctrl drivers, f-io's build.sh and `mkbootimg-v821b`. GPIO notation: stock
`<&pio bank pin ...>`, bank 0=PA, 1=PB, 2=PC, 3=PD. Linux GPIO number with base 0 = bank*32+pin.

## 1. Hardware

### 1.1 SoC

| Item | Value |
|---|---|
| CPU | 1x rv32imafdc, Andes (xv5), 16K I$/16K D$, L2 128K at 0x49000000, timebase 40 MHz. Boot log "base ISA extensions acdfim"; nothing grounds Zba/Zbb/Zicbom |
| PLIC | 0x48000000 size 0x400000, ndev 187 (0xbb), `riscv,plic0` |
| Firmware | vendor OpenSBI in the 0x60000 `uboot` partition; the kernel must send the "awbase" heartbeat every 10 s or SBI declares a hang (f-io patch 0010); the vendor OpenSBI stops the kernel ~1 min after the calls stop |
| Secure boot | plain `eGON.BT0`, no TOC0, no AVB, no signature on the boot image |
| Clock roots | dcxo 24 MHz and 40 MHz both in the stock DT; f-io: `dcxo` 40 MHz, `pll-peri` = dcxo*N*2/5 = 3072 MHz, `pll-peri-192m` = /16 |
| CCU, LIVE (iter8, `clk_ignore_unused`) | main CCU 0x42001000: +0x07c 0x000001D8, +0x080 0x5F198088, +0x084 0x412BE06E, +0x088 0x00000412, +0x090 0x0899808A, +0x094 0x1D28106A, +0x098 0x00000005, +0x09c 0x00000001; other nonzero +0x004 0x81000000, +0x00c/+0x010 0x80000000, +0x020 0x82000003, +0x034 2, +0x038 1, +0x03c 1, +0x040 0x80000000, +0x05c 0x81000003, +0x064 0x8400000F, +0x068 1, +0x06c 0xA00 |
| Gates that matter (LIVE) | DMA bus gate 0x080 bit9 = 0, reset 0x090 bit9 = 0 (off, in reset); TRNG 0x080/0x090 bit11 = 0; CE bus 0x080 bit6 = 0; GPADC bus 0x084 bit0 = 0 (reset 0x098 bit0 = 1); THS 0x084 bit1 = 1, reset 0x094 bit1 = 1 (up) |
| AON CCU 0x4a010000, LIVE | +0x000 0xFB002F04 (PLL_CPU, N = 47, P = 2: 960 MHz); +0x020 0xF800BF04 (N = 191, M = 4: 40x192x2/5 = 3072 MHz = f-io's pll-peri); +0x024 0x0000FFFF; +0x040 0xF9001D00 (PLL, enabled, N = 29); +0x048 0xF9004205 (N = 66); +0x080 0xF8001900 (N = 25: 40x26 = 1040 MHz, maybe the 520 MHz DRAM clock after /2, UNVERIFIED); +0x500/+0x504 0x01000003; +0x510 0x271; +0x550 0x40; +0x570 0x003DFC41; +0x574 0x1F40; +0x580 0x03000000 (apb-spc, mux 3); +0x584 0x06000000; +0x588 0x84000000 (CPU clock, source 4, /1) |

### 1.2 DRAM and boot environment

| Item | Value |
|---|---|
| DRAM | 64 MiB DDR2 at 0x80000000 (kernel sees 65532K; U-Boot passes `androidboot.dramsize=64`), 520 MHz (`androidboot.dramfreq=520`, boot0 header 0x38 = 520, 0x3c = 2 = DDR2) |
| Other boot0 DRAM words | ZQ 0x007b7bf9, ODT-en 0, para1 0xd2, para2 0x400000, MR0 0xe73, MR1 2 (names inferred from print order, UNVERIFIED) |
| CPU clock | boot0 programs PLL_CPU N = 47, P field 1 (/2), CPU source 4, divider 1: 40 x 48 / 2 = 960 MHz (BOOT0 0xe3a `pll_set`, 0xf9e-0x1006). boot0 DTB `boot_clock = 0x3f0` (1008 MHz) is unused. Stock kernel OPPs stop at 600 MHz. cpubench measures 911.6-922.5 MHz (2.8.6) |
| Reserved | stock CMA 4 MiB at 0x83c00000 (`cma=1M` bootarg overridden by DT); efuse copy 0x80ffff00+0x100 (no-map); f-io reserves OpenSBI 0x80fc0000-0x81000000 |
| Boot image | `ANDROID!` header v2, page 2048, Image.gz, kernel_addr 0x80000000, ramdisk 0 (0x81000000), second 0 (0x80f00000), tags 0x80000100, name `sun300i_riscv32`, empty cmdline. Vendor DTB descriptor: header offset 1644 = header size 0x67c, 1648 = DTB size, 1652 = DTB load addr 0x80900000 (f-io `AW_DTB_TAG=0x067c`, `AW_DTB_LOAD=0x80900000`); stock DTB size 0xf5d9, right after the kernel page-rounded |
| Load | env `boot_normal`: `sunxi_flash read 82000000 boot; bootm 82000000` (legacy bootm, no verification) |
| bootargs (stock) | built by `setargs_nor`: `earlyprintk=sunxi-uart,0x42500000 console=ttyS0,115200 root=/dev/mtdblock3 rootfstype=squashfs partitions=... led_mode rgb_mode ly_bt_bdrate ...`; U-Boot appends `androidboot.dramfreq/dramsize`, `gpt=1`, `mbr_offset`, `spi_max_hz=50000000`. DT `chosen` (console=ttyAS0) is ignored. Ours ignores all of it (CMDLINE_FORCE, 2.2) |
| Env keys | `bootdelay=0`, `rgb_mode=0xff0000` stock (0x000100 used for green@1), `led_mode=6`, `led_update_mode=1`, `ly_bt_bdrate=500000`, `ly_flash_clock=100000000`, `wifi_mac=`/`bt_mac=` empty, `recovery_key_value 0x10-0x13`, `fastboot_key_value 0x2-0x8` |
| Env location | `env` 0xEA0000 (64K), `env-redund` 0xEB0000; format crc32 (LE) \| flags byte \| data. Stock flags: env 0x03 (bootdelay=0, active), env-redund 0x02 (bootdelay=2). Compiled-in default: `bootcmd=run distro_bootcmd`, `bootdelay=1`, no `distro_bootcmd` defined: the env is required to boot |
| U-Boot console, LIVE | UART0 115200: `[0]LY BOOT0`, blank line, `LY U-Boot(05/09/2026-04:18:41)`, two `## error: sunxi_update_fdt_para_for_kernel : FDT_ERR_BADPATH` at 0.032/0.038 s, `Starting kernel ...` at 0.271-0.281 s. No banner, prompt or echo. Bytes sent every 50 ms for 8-10 s after `reboot -f` (space, Ctrl-C, CR, `s`, ESC, Ctrl-D, LF, DEL) were all ignored: no U-Boot access over the UART with bootdelay 0 |
| Reboot | plain `reboot` (SIGTERM to PID 1, a script) does nothing in our initramfs; `reboot -f` calls SBI SRST |
| Boot timing, LIVE (iter8) | reboot to U-Boot first byte < 0.1 s; `Starting kernel` ~0.3 s; `Run /init` 0.93 s; NCM `HOST MAC` 2.81 s kernel time; host TCP connect 8.6 s after the reboot command. Current timeline: 2.1 |

### 1.3 Stock U-Boot internals (static RE of the stock `uboot` partition)

Package: boot0 `eGON.BT0` at 0x0 (header len 0xB000); `sunxi-package` TOC at 0x10000 (2 items): OpenSBI at file
0x10400 (run addr 0x80FC0000), U-Boot proper at 0x1FC00 (magic "uboot", run/load 0x82000000, _start 0x82000640).
vaddr = fileoff - 0x1FC00 + 0x82000000. rv32 U-Boot keeps gd in `gp`.

1. Console mute: `printf` (0x8201D91A) returns when `gd+0xFC` is 0; `puts`/`putc` gate on `gd+0xFC` and `gd+0x1C`.
   `gd+0xFC` is set once in console-init (0x8200A688) from the FDT property `/soc/platform/debug_mode` (store
   0x8200A6D0); default 4 if absent, forced 8 in a boot work-mode. It is not an env variable (setting
   `debug_mode`/`ly_debug_mode`/`stdout` env does nothing). The banner and "Starting kernel"/FDT errors use ungated
   paths. `getc`/`tstc` gate only on `gd+0x1C`, so a blind `boot` typed at a muted prompt still runs.
2. Autoboot: `abortboot` (0x82007B54) returns at once with bootdelay=0. With bootdelay>0 any key aborts into the
   interactive CLI (`run_command`); a buffered 'S' (0x53) takes a separate branch (purpose UNVERIFIED).
3. Unmute options: (a) `/soc/platform/debug_mode` nonzero in the DTB U-Boot loads; (b) a boot work-mode (efex/burn)
   forces 8; (c) one-instruction patch at flash offset 0x2A2CC: `B2 47` (`lw a5,12(sp)`) -> `85 47` (`c.li a5,1`).
   NOT applied: uboot is read-only; boot0 checksum at +0x0C and the U-Boot sub-image checksum at 0x1FC0C, whether
   boot0 re-verifies it is UNVERIFIED.
4. Software FEL: boot0 reads RTC_GPR(2) = 0x4A000208 on reset (file 0x39C6) and enters FEL (USB 1f3a:efe8) when it
   holds 0x5AA5A55A. U-Boot (0x820015E4, also writes 0x4A0001D0 = 0x429B0001) and OpenSBI (file 0x13B50) both set
   it. Env `ly_efex_mode` is only written by U-Boot (when RTC_GPR(6) = 0xA5), never read. The `[boot efex] set
   misc` path is a different mechanism (BCB-style reboot reason in a `misc` partition).
5. RTC_GPR(6) = 0x4A000218 is the bootmode flag (0xA5 -> efex, 0x5A -> another mode). `private` (0xEC0000,
   `display=1`) is not consulted by U-Boot.

### 1.4 SPI NOR and stock partitions

| Item | Value |
|---|---|
| Controller | `spif@44f00000` size 0x1000, `allwinner,sun300i-spif`, PLIC 20, DT clock 100 MHz, 4-bit RX/TX, DTR + IO mode; runtime 50 MHz (`spi_max_hz`), mclk 24 MHz, sample_mode 0, sample_delay 11 |
| Clocks/reset | f-io `CLK_SPIF`=0 (reg 0x020, mux dcxo/512m/384m/307m, M 0-3, P 16-17, gate bit31), `CLK_BUS_SPIF`=1 (0x084 bit5), `RST_BUS_SPIF`=0 (0x094 bit5); stock reset table index 44 agrees |
| Pins | PC6-PC11 function `spif` mux 2, drive 1; PC6/PC7/PC10 pulled up |
| Chip | XTX XT25F128F-W, JEDEC 0B 40 18, 16 MiB, quad, DTR, 64 KiB erase blocks; set up from SFDP as `spi-nor-generic` |
| Stock map | uboot 0x000000+0x060000; boot 0x060000+0x310000; recovery 0x370000+0x310000; rootfs 0x680000+0x480000; customer 0xb00000+0x3a0000; env 0xea0000+0x10000; env-redund 0xeb0000; private 0xec0000; logo 0xed0000+0xb0000 (jffs2); UDISK 0xf80000+0x80000 (jffs2). GPT at 0x5C000. f-io's DTS reproduces it. Ours: 2.2 (CCPA names: our `customer` is the stock `private` block at 0xEC0000) |

Stock persistent data (erased from the unit by the iteration-19 flash, owner decision 2026-10-20; copies only in the
archive's full-chip backups): UDISK held `carplay.key` (601 B, device unique), `ly-VehiConn-<NNNN>` (vendor file,
unit number in the name), `bt.mac` (empty); private held `display=1`; customer held the vendor app tree. The NOR
SFDP/OTP security registers (3 KB) are device unique; the SoC SID is at `sid@43006000`. No calibration partition: AIC
tx-power is `aic_userconfig_8800d80.txt`. The stock AIC firmware is compiled into the stock Image (BT patch table
"May 21 2025 10:02:21 - git ac9438e" at IMG+0x3edfc5 and 0x3f1aa9, fmac "la Oct 25 2025 19:45:30 - g2147552f" at
IMG+0x3df8f2; six blob names at IMG+0x42ed4c-0x42ee30; blobs not extracted). Stock MACs: `addr_mgt` type 0, env
empty, origin UNVERIFIED (chip or random).

### 1.5 UART0 (3-pad console)

| Item | Value |
|---|---|
| MMIO / IRQ | 0x42500000 size 0x400, PLIC 3, FIFO 64 B, `uart0_type=2` (2-wire) |
| Pads | PL4 TX, PL5 RX, function `uart0` mux 3 (R_PIO bank L, `pinctrl@42000540`, `allwinner,sun300iw1-rtc-pinctrl`); pad order edge to CPU = GND, RX, TX, idle 2.67 V (prior notes, continuity not re-checked) |
| Gate / reset | 0x080 bit15 (uart1 16, uart2 17, uart3 18); reset 0x090 bit15 (uart1 bit16). The stock reset table at IMG+0x4b2ec4 reproduces every f-io reset |
| Clock | no mod clock; APB_SPC (AON 0x580, mux 3 = pll-peri-192m) = 192 MHz; `base_baud = 12000000` |
| Stock driver | vendor `uart-ng` v1.1.10 (`allwinner,uart-v100`), 8250/DW-APB layout, reg shift 2, Allwinner HALT at +0xA4 (3 then 7 to latch the divisor) |
| Baud | divisor round(192e6 / (16*115200)) = 104 (DLL 0x68): 115384.6 baud, +0.16 %. The "uartclk 192000000 beyond rance" message is cosmetic (printk only). UART1 at 500000: divisor 24.0 exact |
| RX | stock Linux never delivered RX (cause not established; UART1 RX worked). Ours: RX works at 115200 (LIVE iter8, `echo UARTRX_OK` echoed and executed) and 115200-921600 with a 10 ms echo RTT; the board's "921600" is really 923077 baud (192 MHz / 16 / 13) |
| Ours | `serial@42500000` `snps,dw-apb-uart` 8250_dw console, bank-L mux left to U-Boot/OpenSBI. f-io uses the output-only SBI console (patch 0011) |

### 1.6 UART1 and Bluetooth

Bluetooth is on UART1 (H4, 500000 baud, RTS/CTS); SDIO carries Wi-Fi only.

| Item | Value |
|---|---|
| UART1 | 0x42500400 size 0x400, PLIC 4, FIFO 128, `uart1_type=4` (4-wire); gate 0x080 bit16, reset 0x090 bit16 |
| Pins | PD7-PD10 function `uart1` mux 6; TX/RX/RTS/CTS order UNVERIFIED (HCI works on this group every iteration) |
| Protocol | HCI H4 500000 8N1 with flow control; patch table `bt uart baud: 500000, flowctrl: 1, lpm_enable: 0, tx_pwr: 28463, bt mode:5`; stock env `ly_bt_bdrate=500000`; stock userspace `btapp -T/dev/ttyS1` |
| Flow control | AFCE (MCR bit 5) = 0 (LIVE 2026-10-28: CPR=0, UCV=0, MCR=0x0B with BT up and off): crtscts runs in software in the 8250 core |
| Enable / reset / wake | none in DT. The stock `ly_dev` parser knows `wifi_pwr_gpio`, `wifi_en_gpio`, `wifi_en2_gpio`, `bt_rst_gpio`, but the DT defines only the two wifi_en lines. BT power = module power (PD11) + firmware download; no LPM/wake line. Power-off drops PD11 and PD17 together and clears the BT core; whether PD17 alone resets BT is UNVERIFIED |
| Attach | raw termios, B500000, CRTSCTS, TIOCSETD N_HCI (15), HCIUARTSETPROTO H4 (0), HCIDEVUP, hold the fd (`bt-attach`, 1.7) |

### 1.7 Wi-Fi: AIC8800D80 on SDIO, radio bring-up

| Item | Value |
|---|---|
| Chip | AIC8800D80, rev id 0x7 subrev 0x82 (U02); SDIO function ids vendor 0xc8a1, device 0x0082 and 0x0182; card `mmc0:ce42:1/2` |
| Controller | `sdmmc@44021000` (sdc1), PLIC 42; bus 4-bit, SD-HS, `cap-sdio-irq`, non-removable, `keep-power-in-suspend`; max 50 MHz, 48 MHz actual (stock the same); DDR50 disabled by aicbsp |
| Clocks | f-io `CLK_SMHC1`=2 (reg 0x05c, mux dcxo/192m/219m), `CLK_BUS_SMHC1`=3 (0x084 bit21), `CLK_MBUS_SMHC1`=4 (0x084 bit16), `RST_BUS_SMHC1`=1 (0x094 bit21) |
| Pins | PD1-PD6 `sdc1` mux 6, drive 3, pull-up (CLK/CMD/D0-D3 order UNVERIFIED) |
| Power / reset | `wifi_en_gpio` PD11 = module power: f-io regulator-fixed 3.3 V active high, startup 200 ms. `wifi_en2_gpio` PD17 = chip reset: mmc-pwrseq-simple `reset-gpios` active low, post-power-on 100 ms. The stock `mdio0` node also names PD17 as reset; no Ethernet PHY exists |
| Wake / regulator | no out-of-band wake (in-band SDIO IRQ, `lpm_enable 0`); no slot regulator in the stock DT (vdd 3.3 V OCR); `soc_pmu0 ldo1` (2.25-3.0 V) is the SoC IO LDO |
| Sleep clock | none described |
| SDIO clock | the SDK's 150 MHz request (FEATURE_SDIO_CLOCK_V3) is `#if 0` on the D80 path; a faster bus needs that block plus the DT max-frequency (not attempted) |

Radio bring-up sequence (iteration 14 onward):

1. Boot: sunxi-mmc is a module, no host probe. regulator-fixed `wlan` (GPIOD_OUT_LOW, not boot-on) and
   pwrseq-simple (reset asserted) hold PD11/PD17 low with no action of /init. /init reads PIO bank D data
   0x420000a0 bits 11/17 (0/0 at 0.56 s).
2. `radio-up`: `insmod sunxi-mmc.ko` (async probe, PD11 high + 200 ms, PD17 released + 100 ms, rescan; insmod returns
   with the host bound, 0.37 s); card +0.06 s.
3. `insmod aic8800_bsp` (0.04 s): SDIO bus driver, no firmware yet (RELEASE_DATE 2026_0509_2195ae36).
4. `insmod aic8800_fdrv aic_mac=<radio-id wifi>` (2.03 s): its init runs `aicbsp_set_subsys(AIC_WIFI)` =
   `aicbsp_sdio_init` + `aicbsp_driver_fw_init`: fw_patch_table, fw_adid, fw_patch, fw_patch_ext0/ext1 (BT patch
   table: btmode 5, uart_baud 500000, uart_flowctrl 1, lpm_enable 0, tx_pwr 28463), then
   fmacfw_8800d80_h_u02.bin; wiphy registers with country 00, self-managed. The bsp alone never loads the BT
   firmware on this platform (only under CONFIG_PLATFORM_ROCKCHIP*).
5. wlan0 up only for `wifi`/`both`; `bt` alone leaves wlan0 administratively down (no scan, no AP).
6. `bt-attach`: raw 500000 8N1 crtscts on /dev/ttyS1; HCI_Reset until answered (reply `04 0e 04 05 03 0c 00`, try 1
   every time); vendor Write_BD_ADDR 0xfc70, 6 B LE (reply `04 0e 04 05 70 fc 00`); TIOCSETD N_HCI; HCIUARTSETPROTO
   H4; HCIDEVUP; detached holder keeps the fd. hci0 0.05-0.14 s after start; cold `radio-up bt` 4.22 s.
7. Health check: Read_Local_Name returns "AIC8820".

Tear-down: `radio-down bt` = HCIDEVDOWN while the ldisc is live + SIGTERM to the holder; `radio-down wifi` = wlan0
down; the last radio-down runs rmmod fdrv, bsp, sunxi_mmc = PD11/PD17 low, card gone (0.17-0.30 s). Closing the port
with hci0 up (SIGKILL of the holder) makes 7.2's `hci_dev_close_sync()` send HCI_Reset into the dead ldisc: one
"Opcode 0x0c03 failed" (-4 at once with a fatal signal pending, -110 after 2 s otherwise), harmless.

| Mode | PD11 / PD17 | Host 44021000.mmc | Modules | Chip state |
|---|---|---|---|---|
| off (boot default) | 0 / 0 (devmem 0x420000a0 = 0) | not loaded | none | unpowered, BT core without firmware |
| wifi | 1 / released | bound | sunxi-mmc + bsp + fdrv | Wi-Fi firmware + BT patch table loaded; BT idle, no hci0 |
| bt | 1 / released | bound | sunxi-mmc + bsp + fdrv | wlan0 down; hci0 attached |
| both | 1 / released | bound | sunxi-mmc + bsp + fdrv | wlan0 up + hci0 |

Only power-off clears the BT core; it keeps its firmware across `radio-down bt` while the modules stay. Scan enable
and class of device are cleared by the kernel's HCI_Reset at every attach.

Controller facts (iter13/iter21 live): name AIC8820; Bluetooth 5.4 (HCI version 0x0D, revision 0x000B, LMP 0x0D,
subversion 0x000B), manufacturer 0x0B3B (2875, AICSemi); ACL MTU 1021 x 9, SCO 255 x 4; LMP features p0 `BF 2E 4D
FE D8 3F 7B 87` (BR/EDR + LE, EDR 2/3 Mb/s, SSP, EIR, sniff, AFH); LE features `FF 79 1F FF B6 00 00 00` (2M and Coded
PHY, extended + periodic advertising, CSA#2; decode not re-checked); mgmt settings powered connectable
fast-connectable discoverable bondable link-security ssp br/edr le advertising secure-conn debug-keys privacy
static-addr; BD address set by 0xfc70 survives the kernel's HCI_Reset in HCIDEVUP. Tools on the unit: hcitool,
btmgmt (no hciconfig).

Wi-Fi capabilities (LIVE 2026-10-28, iter21): modes managed, AP, AP/VLAN, monitor, mesh, P2P-client, P2P-GO,
P2P-device; 2.4 GHz ch 1-14, 5 GHz ch 36-165; HT20/HT40 MCS 0-7 1 stream (150 Mbps); VHT 1 stream MCS 0-9, no 160 MHz;
HE40/HE80 1 stream; regdomain 00, DFS-UNSET; combinations #{managed, mesh} <= 1, #{AP} <= 1, #{P2P-client, P2P-GO} <=
1, total <= 4, channels <= 3. radio-up bt 3.76 s, wifi 3.54 s, both 3.77 s; radio-down 0.2-0.3 s.

RAM cost of a radio session (unreconciled): probe 2026-10-28 about -2.0 to -2.3 MB for bt, wifi or both; iter13/14
-3.4 to -3.6 MB (BT-only -3,392 kB, Wi-Fi -3,548 kB); iter21 checks `radio-up wifi` 56,040 -> 52,640 kB = -3,400 kB.
Baseline and settling time of the probe figure are not recorded; measure both the same way before relying on either.

MAC / BD address policy (values never recorded):

1. Override, first match wins: U-Boot env `wifi_mac=` or `mac=` (Wi-Fi) and `bt_mac=` (BT), read-only parse of
   /dev/mtd3 (crc32 + flags byte + NUL list; empty on this unit); then `/mnt/logo/radio.conf` (`wifi_mac=`,
   `bt_mac=`; a plain file on the root since iter19). Invalid, multicast, zero or short values fall back to the SID
   address.
2. Otherwise sha256("c2air-radio-v1:" + purpose + ":" + the four SID words at 0x43006200..0x4300620c), purpose `wifi`
   or `bt`, first 6 bytes, octet 0 bit 1 set (locally administered), bit 0 clear (unicast). The two differ; the SID
   is never printed.
3. Applied: Wi-Fi through fdrv `aic_mac=` (perm_addr; p2p/AP derive as bit 1 | vif_idx << 2); BT through `bt-attach
   -a` (0xfc70) before HCIDEVUP. Without `aic_mac` the SDK uses the efuse MAC or a random default per fdrv load.

Firmware sets in `/lib/firmware/aic8800d80/` (size B; sha256 first 16 hex):

| File | 0509 (shipped; friendlyarm 17b18a8 fw/aic8800D80) | 0123 (optional; radxa 516e3b0, LIVI's) |
|---|---|---|
| fmacfw_8800d80_h_u02.bin | 338,056; 285fe3559a76c247; g9eb3c8f9 | 341,768; 6c197eacc6917e25; g586bc1e8 |
| fmacfwbt_8800d80_h_u02.bin | 330,092; b42e02922a365b59; g9eb3c8f9 | 333,804; f7fa0a1a29658956 |
| fw_patch_table_8800d80_u02.bin | 1,464; 469e616a36e7be79; git da91de1 | 1,384; 9decb77435b7e971; git a26f071 |
| fw_patch_8800d80_u02.bin | 32,768; b51966ddfb4ce9a6 | 32,700; f0e2f5bbc17bc327 |
| fw_patch_8800d80_u02_ext0.bin | 15,024; c4822f3dbe581a61 | 16,136; ca738f5ea5aca602 |
| fw_patch_8800d80_u02_ext1.bin | 2,748; 9fe3521a84747c5f; git da91de1 | absent |
| fw_adid_8800d80_u02.bin | 1,708; a526cbd02fcdc495 | same |
| fw_patch_8800d80_u04.bin / fw_patch_table_8800d80_u04.bin | 4,800; 3e3f966e18610f5c / 416; 6d7862576f665aa4; git d0a8209 | same |
| aic_userconfig_8800d80.txt / aic_powerlimit_8800d80.txt | 2,724; 56c039d10af63c88 / 3,688; a21645878dd5a065 | same |

Version strings: Wi-Fi firmware 0509 "la Jan 26 2026 19:46:13 - g9eb3c8f9", 0123 "la Dec 05 2025 19:43:15 -
g586bc1e8"; BT patch table 0509 "Apr 27 2026 19:32:28 - git da91de1", 0123 "Aug 01 2025 11:05:26 - git a26f071";
bsp release 0509 2026_0509_2195ae36, 0123 2026_0123_5f7be68d. The 0123 set loads on the 0509 driver (wlan0 + hci0,
3.93 s), an unsupported pairing. Licence (decided 2026-10-28: firmware included, terms in `NOTICE.md`): neither
set carries licence or distribution information; linux-firmware's aic8800d80 files (LICENSE.aic) are a different
build, only fw_adid_8800d80_u02.bin is identical. The firmware blobs are not stored in this repository.

| Item | Stock | Ours |
|---|---|---|
| Power | radios on from boot0; `ly_dev` drives wifi_en/wifi_en2 | off at boot; insmod sunxi-mmc = on, rmmod at the last radio-down = off (the SDK power hook is empty without CONFIG_PLATFORM_*; `mmc_hw_reset()` re-powers) |
| Drivers | built into the kernel | three modules: sunxi-mmc, SDK 0509 bsp + fdrv with 7.2 API patches |
| Firmware | older V4.0-era set in the Image | 0509 set |
| BT attach | btapp over hciattach_aic logic | `bt-attach` (same 0xfc70), baud/flow from the patch-table log lines; HCIDEVDOWN before every close |
| MAC / BD | env empty, addr_mgt 0; chip or random | SID-derived, stable, override by env or radio.conf |
| AP daemon | hostapd 2.10 dynamic (libnl-tiny) | hostapd 2.11 static (nl80211, internal crypto, WPA2-PSK, no SAE/WPS); AP verified 2.4 GHz ch 6 and 5 GHz ch 36 |
| Debug tools | none | btmon 452,196, btmgmt 157,932 (bluez 5.43 static), hostapd_cli 76,548; wpa_supplicant 1,311,552 / wpa_cli 108,876 optional only; no rfkill |
| Wi-Fi phy index | n/a | rises per fdrv load (wiphy_counter, not a leak) |

### 1.8 MFi coprocessor (I2C1 / TWI1)

| Item | Value |
|---|---|
| Controller | `twi1@42502400`, PLIC 11; f-io `i2c@42502400` `allwinner,sun6i-a31-i2c`, `CLK_BUS_TWI1`=7 (0x084 bit24, parent apb-spc), `RST_BUS_TWI1`=3 (0x094 bit24); `/dev/i2c-1` |
| Pins | PD18, PD19 `twi1` mux 5, pull-up (PD18 likely SCL, UNVERIFIED) |
| Speed | stock 100 kHz; ours 400 kHz (ACKs and works). The 400 kHz figure came from the 2.0C datasheet; the 3.0 part's rated maximum is UNVERIFIED |
| Device | ACKs at 0x10 and 0x11 (one part); software uses 0x11. Registers: 0x00 device version 0x07, 0x01 = 0x01, 0x02/0x03 protocol 3.0, 0x05 error 0x00, device ID 0x00000300: Apple MFi Authentication Coprocessor 3.0 (not 2.0C: version 0x05, id 0x00000200) |
| Active test | sig-len reg 0x11 = 0x0040 (64), challenge-len 0x20 = 0x0020 (32), cert-len 0x30 = 0x0260 (608). A 20-byte challenge is forced to 32; signature generation (reg 0x10 = 0x01) gives status 0x10 (PROC_RESULTS), error 0, a 64-byte ECDSA signature. `mfi-id` reads identity and lengths only (i2ctransfer; i2cget byte reads misread this part); the challenge test stays manual |
| Reset | none described (strapped or not in the DT, UNVERIFIED) |

### 1.9 LEDs

The stock DT carries three LED mechanisms; only the RGB chain is decoded and populated.

| Mechanism | Hardware |
|---|---|
| A. RGB chain (stock `ly_led_rgb`, `/dev/ly_led`) | SPI1 `spi@44026000` MOSI on PD13 (`spi1` mux 5), CS 0, 3 MHz, mode 0. 3 LEDs populated (owner-confirmed 2026-10-18; the stock default 12 and `system.json` "led":"103-5" do not describe it) |
| B. 3-wire matrix (`ly_matrix_led`) | bit-banged PD14 stb, PD15 clk, PD16 dio (SPI1 alt pins); population UNVERIFIED |
| C. discrete GPIO LEDs (`ly_dev`) | PC2, PC1, PC0 (led_gpio0/1/2, R/G/B mapping by sysfs names, UNVERIFIED); population UNVERIFIED |

Frame (decoded from `ly_led_rgb_data_out`, IMG+0x1fa6c4..0x1fa8a4): each LED is GRB, 24 bits, MSB first; each data
bit is one SPI byte, 1 = 0xE0, 0 = 0x80 (at 3 MHz: 2.67 us period, '0' high 0.33 us, '1' high 1.0 us, WS2812/SK6812
compatible); 24 bytes per LED. The stock buffer is 3072 B with 1500 leading zero bytes (4.0 ms reset). An unused
nibble mode (0x88/0x8E/0xE8/0xEE) exists. At boot the stock thread fills every LED with the `rgb_mode=` bootarg.
Brightness is the raw 8-bit PWM per channel: 0x01 is the dimmest (0x000100 = green at 1/255). Stock night mode uses
level 18 instead of 255 when `/tmp/ly_night_mode` exists. Example frames: red@1 = `00*24` + `80*8 | 80*7 E0 | 80*8` +
`00*24`; green@1 = `00*24` + `80*7 E0 | 80*8 | 80*8` + `00*24`; all-off = `80*24` per LED. Extra groups fall off the
end of the chain. SPI1 clocks: f-io `CLK_SPI1`=5 (0x064), `CLK_BUS_SPI1`=6 (0x084 bit19), `RST_BUS_SPI1`=2 (0x094
bit19); stock module clock 48 MHz, PLIC 17.

### 1.10 USB

| Item | Value |
|---|---|
| Role | USB-C receptacle, device only: no ID pin, no VBUS-drive GPIO. EHCI 0x44101000 (irq 31) / OHCI 0x44101400 (irq 32) are enabled in the stock DT but no host connector exists (UNVERIFIED physically) |
| Controller | musb-like UDC at 0x44100000 size 0x1000, PLIC 30; PHY `phy@44100400` + pmu 0x44101800, `usb-24m` gate, PHY tune word 0x2e8 |
| Clocks / reset | f-io `CLK_USB_24M`=8 (0x07c bit3), `CLK_BUS_OTG`=9 (0x080 bit20), `CLK_BUS_USB`=10 (0x080 bit19), `CLK_MBUS_USB`=11 (0x084 bit14), `RST_USB_PHY`=4 (0x090 bit23), `RST_BUS_OTG`=5 (0x090 bit20), `RST_BUS_USB`=6 (0x090 bit19) |
| VBUS | stock `usb_det_gpio` = PL3 (also `bmu_ext_irq`, pull-up); polarity UNVERIFIED; ignored (`dr_mode = "peripheral"`, PHY assumes VBUS) |
| Endpoints | five each way (f-io `_5eps` table). Ours: one function at a time: ncm = ep1in bulk, ep1out bulk, ep2in interrupt; ocbm (FunctionFS FF/F0) = ep1in 0x81 bulk, ep1out 0x01 bulk, wMaxPacketSize 512, 480 Mbit/s |
| Stock IDs | gadget serial `<SERIAL>`, `usb_luns 3`, adbd FFS gadget |
| OCBM mode on the bus (LIVE iter16) | same VID:PID 0x0525:0xa4a1 and bcdDevice 0x0702 as NCM mode; manufacturer "c2air", product "C2Air rescue", no serial; NCM signature 02/0d/00 + 0a/00/01; OCBM ff/f0, interface "C2Air OCBM test" (class 255, sub 240, proto 0), 2 bulk endpoints, no class driver; re-enumeration 2.35 s. A running adb server opens a user client on FF/F0 interfaces |
| Register sweep, LIVE (iter8) | idle nonzero words in 0x40-0x1ff: 0x40 0x000199F0 (POWER 0xF0, DEVCTL 0x99, INDEX 1), 0x48 0x00060007, 0x50 0x000000F7, 0x54 frame counter (~1/ms), 0x7c 0x00120000, 0x80 0x20040200, 0x84 0x00000200, 0x90 0x00080016, 0x94 0x00880016; 0x100-0x3ff read 0. 0x400-0x4ff = PHY control (0x400 0x4303F000, bit 26 flips; 0x410 0x00004380, 0x418 0x023438E4, 0x420 1, 0x508 0x80000000); 0x600-0x7ff aliases 0x400-0x5ff. Under sustained IN traffic nothing moved but the frame counter, 0x400 bit 26 and 0x7c bit 16 |
| Controller DMA | decoded 2026-10-28: a register block inside the controller at musb base + 0x500 (INTE 0x500, INTS 0x504; per channel 0x540+16n: CFN [31] start, [26:16] packet size, [4] OUT, [3:0] ep; ADDR, BC, RESIDUAL), whole packets only, MUSB request mode 1. Not the SoC DMAC at 0x43002000 (that hypothesis is refuted). Stock helpers: USBC_Dev_ConfigEpDma 0xc01dacd8 (TXCSR high byte DMAReqMode+DMAReqEnab+FrcDataTog 0x34, with AutoSet 0xb4; RXCSR AutoClear+DMAReqEnab 0xa0), USBC_Dev_ClearEpDma 0xc01dad88. "UDC Inner DMA Feature" refers to DT options `aw,dma_wordaddr_bypass` / `aw,dma_addr_extend` (absent from the stock node). Status: 2.13 C2/C3 |
| Stock-port hard resets (2026-08, stock firmware, not re-tested) | macOS allocates 2.5 W / 500 mA. Four instantaneous resets only during radio activity (5 GHz hostapd TX + BT + gadget), memory flat (~36 of 57 MB free); leading hypothesis brownout behind two chained hubs; next suspect the AIC driver under AP+BT load. Settle: radio-up both + AP load on a direct or powered port with pstore armed |

Register accesses per packet in the mainline musb PIO path (7.2; readb/readw = fenced `lb/lh` + `fence i,ir`,
writeb/writew = `fence w,o` + `sb/sh`; FIFO = 128 posted `sw` out or 128 blocking `lw` in per 512-byte packet):

| Path | Before patches-ours/0014 | Removed by 0014 | Stays |
|---|---|---|---|
| board->host | INTRUSB r, INTRTX r+w, INTRRX r, DEVCTL r, INDEX w, TXCSR r x2, 128 FIFO sw, TXCSR w, TXCSR r + TXMAXP r (debug) = 11 + 128 | DEVCTL, second TXCSR, two debug reads = 4 | 7 + 128 |
| host->board | INTRUSB r, INTRTX r, INTRRX r+w, DEVCTL r, INDEX w, RXCSR r x2, RXCOUNT r, 128 FIFO lw, RXCSR w = 10 + 128 | DEVCTL, second RXCSR = 2 | 8 + 128 |

### 1.11 Button, FEL, watchdog, thermal, DMA, TRNG, other blocks

| Block | Facts |
|---|---|
| Service button | PC16, gpio_in, pull-up, pressed = 0 (stock `ly_dev` `key_gpio`; also listed as wakeup source). Alt functions pwm0_10(4), spi1(5), i2s0(6), csi(7), sdc0(8). Ours: gpio-keys-polled -> `/dev/input/event0` `BTN_0`; press verified (value 1 + SYN, release value 0 + SYN, held 0.448 s); rv32 `struct input_event` is 16 B (sec u32, usec u32, type u16, code u16, value s32) |
| Boot keys | env `recovery_key_value_min/max` 0x10/0x13, `fastboot_key_value_min/max` 0x02/0x08: U-Boot GPADC key check (`gpadc0@42009000` irq 58, channel_select 3, disabled in Linux); channel and divider UNVERIFIED |
| FEL entry | (1) hardware: hidden button pressed at power-on gives USB 1f3a:efe8 FEL; the whole NOR is rewritable over USB (the BootROM's sampled pin is not identified and not needed). (2) software: RTC_GPR(2) = 0x5AA5A55A, then reset (1.3 item 4; stock sysfs `ly_misc_dev/ly/ly_efex`). boot0 DTB `auto_fel = 0`. Stock userspace: long press >= 10 s = factory reset |
| Watchdog | `watchdog@4a001000` size 0x20, stock `allwinner,wdt-v105`, `resets = <&prcm_ccu 0>`. Registers: soft_rst 0x08, ctrl 0x10, cfg 0x14, mode 0x18; key 0x16aa0000; ping = 0x14af to ctrl; timeout = seconds << 5 in mode with bit 4 set, max 300 s; cfg reset field mask 3 value 1; restart = mode &= ~1, soft_rst \|= key\|1. Answers only with PRCM 0x4a00001c bit 3 set (boot0 0x11ac, U-Boot reset_cpu 0x20eb2, aw_wdt_reset_cpu 0x1c290). Stock kernel arms 300 s at probe, `watchdogd` feeds it. Boot chain leaves it disarmed: MODE 0x4a001018 = 0x40 (EN clear) |
| Thermal | `ths@42009400` (`sun300iw1p1-ths`), reset 0x094 bit1; stock zones cpu passive 70/90 C, critical 110 C; ve sensor 1. LIVE words: +0x00 0x01DF002F, +0x04 0x00010000, +0x08 0x0003A000, +0x30 1, +0x40/+0x44 0x05A00684, +0x80 0x04E904E9 (two raw 12-bit samples 1257), +0xA0 0x08000800. Calibration and formula not decoded: no temperature, no thermal zone in our kernel |
| DMA | `dma-controller@43002000` `allwinner,dma-v108`, irq 51, 4 channels, 54 requests, reset 0x090 bit9; `ndma@43001000` (no driver). Off in our default image (gate/reset bit9 = 0; not read unclocked) |
| TRNG / CE | `trng@42059000` size 0x50, gate/reset bit11; `ce@43044000` irq 39, reset 0x090 bit6. LIVE with bit 11 opened (gate 0x5F198888, reset 0x0899888A): +0x0c 0x00000408, +0x10 0x004003F1, +0x4c moving counter (0x13, 0x26), rest 0; no random-looking word; control register not touched; restored. Stock: `getrandom()` blocks ~5 s; stock/f-io crng ready 332 s |
| PWM | `pwm@42000c00`, 12 channels, unused |
| SID / PRCM / PMU / RTC, LIVE | SID readable without a gate: 0x00-0x3f zero; nonzero words in 0x200-0x2ff (values not recorded: device unique). PRCM 0x4a000000: +0x00 0x00088000, +0x14 0x00002000, +0x18 0x007D0000, +0x1c 0x00000008. soc_pmu0 0x4a000800 (stock "ldo1" 2.25-3.0 V): +0x00 0x00010101, +0x04 0x100, +0x08 0xD07, +0x10 0xB0, +0x30 0x100, +0x40 0x0A360320, +0x60 0x210, +0x64 0x02000310, +0x70 0x30, +0x74 1, +0x90 0x11000501 (fields not decoded; no core-voltage conclusion). RTC 0x4a000c00 (irq 167): +0x00 0x523, +0x04 0x7D28, +0x10 0x101, +0x60 0x0E760400. No battery |
| GPADC | bus gate off in our kernel, not read |
| Not fitted / unused | SPI0/2, TWI0/2, UART2/3, GMAC/MDIO, display, camera, G2D, codec, I2S0, E907 remote proc; `twi0 pmu@62` (axp2202) described but twi0 disabled: no PMIC |

DMA controller decode (stock Image): of_device_id table IMG+0x3fc7d4 `allwinner,dma-v100`..`dma-v111`; strings are
mainline sun6i-dma's plus vendor extras. The v108 config (0xc04b9c20) is byte for byte mainline
`sun50i_a100_dma_cfg` (= `allwinner,sun20i-d1-dma`): src/dst bursts 0x10112 (1/4/8/16), widths 0x116 (1/2/4/8 B),
has_high_addr 1, has_mbus_clk 1, channum_per_reg 8. Methods are Andes `bfoz` inserts: burst at bits 7:6/23:22, DRQ
5:0/21:16, mode 8/24, width 10:9/26:25; autogate writes 0x4 to base+0x28. Channel registers base + 0x100 + chan*0x40.
IRQ accessors = DMA_IRQ_EN(i) = 4*i, DMA_IRQ_STAT(i) = 0x10 + 4*i (written back to clear). LLI layout not read.

### 1.12 Pin groups

| Group | Pins | Function | Mux |
|---|---|---|---|
| uart0 | PL4 PL5 | uart0 | 3 |
| uart1 | PD7 PD8 PD9 PD10 | uart1 | 6 |
| sdc1 | PD1-PD6 | sdc1 | 6 |
| twi1 | PD18 PD19 | twi1 | 5 |
| spi1 (LED) | PD13 (+ PD5 hold unused) | spi1 | 5 |
| spif | PC6-PC11 | spif | 2 |
| wifi_en / wifi_en2 | PD11 / PD17 | gpio out | 1 |
| matrix led | PD14 PD15 PD16 | gpio out | 1 |
| discrete led | PC2 PC1 PC0 | gpio out | 1 |
| key | PC16 | gpio in, pull-up | 0 |
| usb vbus detect | PL3 | gpio in | 0 |

### 1.13 f-io DTS versus the stock DT

f-io covers: 64 MiB memory, OpenSBI reservation, spif + 10 partitions, sdc1 with the PD11 regulator and PD17
pwrseq, twi1, spi1 LED spidev on PD13, musb + PHY (peripheral), PLIC, L2 cache, AON CCU and a 12-clock/7-reset app
CCU, pinctrl for banks A/C/D, awbase heartbeat, SBI console. f-io lacks (all added by ours unless noted): UART0 and
UART1 nodes and their gates/resets; bank-L pinctrl (not added); watchdog, DMA (added); thermal, TRNG, CE, GPADC (not
added); PC16 key (added as gpio-keys-polled); stock LED GPIO/matrix nodes (line names only); CMA (dropped: no user);
`stdout-path` (added).

### 1.14 Open hardware questions

1. UART1 and SDC1 pin roles (scope or GPIO readback); DLL/DLH readback on UART0 to confirm 0x68.
2. Population of LED mechanisms B and C (read PC0-PC2, PD14-PD16).
3. The ADC channel behind the boot-key ranges; the FEL pin is not needed.
4. Whether PD17 alone resets BT; the MFi chip reset wiring.
5. PL3 VBUS polarity; whether any host path exists.
6. Needs a register write or FEL: DMAC channel state, GPADC, the TRNG control register, THS calibration, soc_pmu0
   fields and core voltage. `xfel` lists V821 but its `ddr` command covers only V851/V853 (cannot init V821 DRAM);
   over FEL it can read32/write32 any MMIO/SRAM/BROM, dump the BROM and read the SID; running the stock kernel
   from RAM needs the stock boot0 executed from SRAM first. Untested; needs the owner's button press.

## 2. Kernel and baseline

### 2.1 Current state (2026-11-30, baseline)

| Item | Value |
|---|---|
| Structure | the CCPA baseline: recovery initramfs in the boot image, read-only squashfs rootfs, OCBM overlay region, `customer` persist archive, `bootstate`; built by `baseline/build.sh BOARD=riscv-v821b` (2.4) |
| Kernel | Linux 7.2.15 (the one pin of every board, `baseline/common/versions.env`); build id f8d638fe91ce (`uname -v` `#c2air-f8d638fe91ce`, from `258055f`); patches-ours 0001-0016 (0016: 2.8.7). boot.img payload 3,162,430 of 3,211,264 B, sha256 8ff9bf5cc6bda6adfe5b4760315ec6f9e3ca02ad3d576e83e8d74456335ec8b6 |
| Rootfs | `c2air-baseline nousb linux-7.2.15 ... 20261201T0328Z`, squashfs 3,260,416 B, sha256 28299cfe88fca180d829ab53bef996b1c787597fbb424879f4f3ab427df745de; hostname `c2air-baseline`. Variant `nousb`: no USB host port, `RECOVERY_USB=0` |
| OCBM | the complete set for `riscv32gc-unknown-linux-musl` (carplayd with default features: AAC-ELD mic uplink against the riscv32 libfdk-aac), packed by `tools/ocbm_overlay.sh --target riscv32` with the board glue `boards/c2air-v821b/overlay` (links to the CCPA's rc.ocbm, ocbmd-launch, hostapd.conf, udhcpd.conf). Loaded on the unit: bundle ok, MANIFEST 21/21 (no AuthV3 test signer) |
| Radio | session_supervisor.sh and the radio seam drive the AIC8800 through the board `radio` command (backend=baseline); board facts `BT_HCI_BACKEND=native` and the AP HT capabilities from `iw phy` |
| USB | OCBM identity 1f3a:ace2 (board.env; host apps key on it); caps 0x17f; host OUT writes unpaced (2.8.7) |
| Unit serial | from the V821B SID through /dev/mem (board.env `OCBM_CHIPID_MEM=0x43006200`), hashed by `ocbm-identity` as on the CCPA |
| SSH | build.sh's default `AUTHORIZED_KEYS` = `baseline/keys/ocbm-bench-dev.pub` (developers replace it, `baseline/keys/README.md`), baked into the rootfs and the recovery initramfs: a fresh unit admits it from the first boot |
| Overlay of record | `20261201T0329Z 258055f` (sha256 6d204b64c955f32b36aa7eeb0cd9b84a54beeec31596ceaaf8b6fdfa6a458c9c), bundle `ok`, MANIFEST 21/21 |
| Tests (macOS host app, 2026-12-01) | wireless CarPlay and wireless Android Auto on the overlay of record (Android Auto works since 0016: TLS, first video frame ~0.3 s after, 0 drops). Wired: the C2Air has no open USB port for a phone |
| Board names | board.env `BOARD_HOSTNAME=c2air-baseline`, `BOX_NAME_PREFIX=c2air` (Wi-Fi name), `OCBM_CHIPID_NOTE`, `FLASH_KERNEL_HELP`; usb-mode prints the board's OCBM ids |

On 2026-12-01 the bench adapter twice reported `recovery: Enter on the UART` with a valid rootfs and clear bootstate.
The revised C2Air recovery initramfs skips the UART prompt. A missing or invalid rootfs and a set bootstate marker
still select recovery. Use `reboot-recovery` from the running rootfs for intentional entry. This change is in the boot image.

The hardware facts of section 1 and the driver work of 2.5-2.9 carry over unchanged unless marked. Measurements
tagged with an iteration (iterN) were taken on the research images (4).

Owner rules (engineering constraints):

- Kernel: one LTS line, bumped only within it. 7.2.x was kept past its end-of-life until the next proper LTS.
  2026-12-22: 7.3 is the announced next LTS, so the pin moved to 7.3.10 (owner session of that date). Later
  mainline lines (7.4 and on) are skipped. A 7.3.x bump only when a stable release carries fixes that reach this build.
- Never write mtd0 (uboot, 0x000000..0x060000) or mtd1 (env, 0xEA0000; the only working bootcmd). Env changes go
  over FEL after a readback backup.
- Wear rule: the writable flash takes configuration, pairing state and software only; never logs, counters,
  timestamps, pid files or growing data (64 KiB erase blocks, ~100k cycles). Runtime state lives in tmpfs or pstore.
- Always readback-cmp every flash write. boot.img and rootfs are flashed as a pair (modules carry the kernel's
  vermagic). A destructive erase needs the owner's explicit go; FEL by the hardware button needs the owner's press.
- No armed hardware watchdog (2.8.3). One USB function at a time. No LED control through the button. Keep IPv6,
  DEBUG_FS, BT_LE, DMA_SHARED_BUFFER, pid_max 4096, f-io Wi-Fi power delays. Patches not for this board are removed.
- Device-unique data (key file, MACs, SID, serials) is never committed or printed; regenerated init-order/UART logs
  carry random gadget MACs and are redacted.

### 2.2 Flash map and boot chain

Same MTD names and numbers as the CCPA (`baseline/README.md`); offsets differ where the C2Air's U-Boot fixes them.

| mtd | name | flash | access | content |
|---|---|---|---|---|
| 0 | uboot | 0x000000+0x060000 | ro | boot0, OpenSBI, U-Boot 2018.07, GPT at 0x5C000 |
| 1 | env | 0xEA0000+0x10000 | ro | U-Boot env |
| 2 | kernel | 0x060000+0x310000 (3,211,264) | rw | ANDROID! v2 boot image: Image + DTB + recovery initramfs; U-Boot reads it as `boot` through its GPT |
| 3 | rootfs | 0x370000+0xB30000 (11,730,944) | rw | squashfs; OCBM overlay region at +0x700000 (0x430000 B) |
| 4 | customer | 0xEC0000+0x10000 | rw | persist archive |
| 5 | bootstate | 0xED0000+0x10000 | rw | boot-loop guard mark |
| - | (unmapped) | 0xEB0000 (U-Boot's env-redund), 0xEE0000..0x1000000 | - | |

- The DT lists the children in CCPA order, not by address, so /dev/mtdN matches the CCPA and the shared recovery and
  rootfs scripts run unchanged. Board values: `baseline/riscv-v821b/board.env`.
- GPT at 0x5C000 (protective MBR 0x5C000, "EFI PART" 0x5C200, entries 0x5C400: boot LBA 32 = 0x60000, recovery
  0x370000, rootfs 0x680000, customer 0xB00000, env 0xEA0000, env-redund 0xEB0000, private 0xEC0000, logo 0xED0000,
  UDISK 0xF80000) stays untouched: U-Boot finds `env`, `env-redund` and `boot` by GPT name. The kernel map comes from
  the DT (MTD_OF_PARTS), not the GPT or `partitions=`.
- Why env stays: env holds `bootcmd=run setargs_nor boot_normal` and `boot_normal=sunxi_flash read 82000000
  ${boot_partition};bootm 82000000` (flags 0x03); the compiled-in default (`bootcmd=run distro_bootcmd`, no
  `distro_bootcmd` anywhere) boots nothing and stops at the muted prompt. env-redund was erased (iter19); U-Boot uses
  env alone; a later `saveenv` would recreate it there, unmapped and harmless.
- U-Boot prints `FDT_ERR_BADPATH` twice: it patches vendor DT paths (`/dram`, `/soc/target`, `/soc/platform`,
  `/soc/sunxi_flashmap/nor_map`, `/soc/udc-controller`, `/soc/%s_key`, aliases spif/spi0/twi0/sdc0) that our DT does
  not have; nothing depends on them; not added on purpose.
- cmdline: CMDLINE_FORCE `earlycon=uart8250,mmio32,0x42500000 console=ttyS0,115200n8 clk_ignore_unused rdinit=/init
  trace_buf_size=128k`. Env bootargs are not seen; a change needs a rebuild.
- Boot: the recovery initramfs (`baseline/common/initramfs/init`) starts the squashfs rootfs on mtdblock3, as on the
  CCPA (`baseline/README.md` §2.2); the rootfs unpacks the OCBM overlay into RAM.
- Earlier maps (history, 4): iter1-18 kept the stock-style 8-MTD map with a squashfs root on mtdblock2; iter19-22 used
  4 MTDs (uboot, boot, rootfs as a writable jffs2 over 0x370000+0xB30000, env).

### 2.3 What is built

| Item | Value |
|---|---|
| Kernel source | Linux 7.3.10, the pin of every board in `baseline/common/versions.env` (KVER, URL, sha256), fetched from kernel.org into `$TOP`; signature record in `kernel/tarball/` (sha256sums.asc from the kernel.org checksum autosigner, tar.sign from Greg Kroah-Hartman; checked 2026-12-22). 7.3 needs `patches-ours-aic8800/0011` (cfg80211 cookies) and `CONFIG_SYSCTL` in place of `PROC_SYSCTL`. The C2Air hardware still runs 7.2.15 (the rows above); the 7.3.10 kernel passed the qemu profile (build, check, smoke) only. iter1-20 built 7.2.10, iter21 7.2.13, the 2026-11-30 baseline 7.2.15 |
| f-io patches | `patches-fio/` (11, reference copy whole). Our profiles apply 9 (SKIP_FIO = 0008 `livi,v821b-led` spidev entries, dead; 0011 hvc_riscv_sbi noinput, HVC_RISCV_SBI off). Kept: 0001 Andes page-table sfence, 0002 Andes LLC driver (L2 0x49000000), 0003/0004 V821 arch symbol + CCU/AON CCU/pinctrl/spif Kconfig, 0005 SMHC (mmc1 SDIO host), 0006 USB PHY tune 0x2e8, 0007 musb glue (5 endpoints, bus gates), 0009 uncached DMA alias for spif and SMHC coherent buffers (without it both probes fail -ENOMEM), 0010 awbase heartbeat |
| f-io overlay | `overlay-fio/`: CCU, AON CCU, pinctrl, spif driver, SoC dtsi; pin table trimmed by patches-ours/0012 |
| Our patches | `patches-ours/` (17): 0001 CCU gates/resets uart0/uart1/dma; 0002 dtsi uart0/uart1/watchdog/dma + PRCM reset line; 0003 spidev `carlinkit,c2air-led`; 0004 sun6i-dma IRQ handler for < 8 channels; 0005 spi-sun6i no DMA warning without `dmas`; 0006 sunxi_wdt V821 + reset release; 0007 one-function double-buffered FIFO table; 0008 f_ncm NTB window parameter; 0009 APLIC/IMSIC/SRAM/sun4i timer deselectable; 0010 spi-nor vendor tables optional; 0011 jffs2 deflate workspace on first use; 0012 V821B pin table 500 -> 135 entries; 0013 pstore unbuffered zones via `arch_dma_set_uncached()`; 0014 musb register trim; 0015 TRACE_SYSTEM classes as Kconfig bools; 0016 musb gadget keeps OUT packets when a request is queued (2.8.7); 0017 f_ncm drops the unsent NTB on disconnect (from LIVI v10.8.0, 2026-12-22; built and QEMU-smoked, not on hardware). `patches-ours-usbdma/` (controller DMA, build knob `USBDMA=1`, experimental) |
| AIC8800 driver | friendlyarm/aic8800 @17b18a83234641f792113ebe5ccbdfef9799d702 (AICSemi SDK V5.0_2026_0509_2195ae36 = be08b8a + a rockchip 6.12 build fix; newest SDK found) + f-io aic8800-mainline 0001/0003 + `patches-ours-aic8800/` (10): 0001 BT UART 500000; 0002 linux-7.2 API (MODULE_IMPORT_NS string, timer_delete*/timer_container_of, link_id on cfg80211_rx_*_frame, radio_idx on set_wiphy_params/set_tx_power, wakeup_source_register); 0003 level-less `printk(` -> KERN_DEBUG/KERN_ERR (453 debug, 179 error, 4 md5 dumps; `gen-aic-printk-levels.py`); 0004 debugfs behind CONFIG_AIC_DEBUGFS (n); 0005 patch-table values + Wi-Fi firmware version at KERN_INFO; 0006 fdrv `aic_mac=`; 0007 D80 SDIO init logs the clock the mmc core set; 0008 regdomain banner at wiphy_info; 0009 LOGDEBUG power-state line; 0010 teardown lines at KERN_DEBUG. 0509 ships LOGERROR (`aicwf_dbg_level=3` adds INFO). aic8800_bsp.ko 161,492 (text 53,910, 77 imports), aic8800_fdrv.ko 786,924 (text 336,726, 207 imports). f-io aic 0001/0002/0004 (btsdio.c only, SDIO_BT=n) and 0003 (6.12 compat) and aic8800-mainline 0002 skipped |
| SDIO host | sunxi-mmc.ko 26,428 (text 10,208, 46 imports); mmc core, pwrseq-simple, SDIO bus built in |
| Config | allnoconfig + `config/base-fio.cfg` (f-io's list) + `config/c2air.cfg`. Knobs: `TRACE=0` (notrace.cfg), `BOOTTRACE=1` (boottrace.cfg), `DMA=1` (dma.cfg), `USBPATH=0` (0014 out), `PSTORE_CACHED=1`, `LEGACY=1`, `AIC_DEBUGFS=1`, `USBDMA=1`, `EXTRA_CFG=<fragments>`. Asserted: board symbols, TRIM_UNUSED_KSYMS, KALLSYMS, RISCV_ISA_C, tracing unless TRACE=0, no function tracer/KALLSYMS_ALL/snapshot, BLOCK + MTD_BLOCK_RO + SQUASHFS_XZ, no JFFS2 (2.9), ACM off, WATCHDOG_HANDLE_BOOT_ENABLED off, DMA_SUN6I off unless DMA=1, MMC_SUNXI=m, the seven TRACE_EVENT_CLASS_* off unless EXTRA_CFG |
| DT | `dts/c2air-v821b.dts` on `sun300i-v821b.dtsi` (f-io + our 0002); variants `-dma` (`DMA=1`), `-legacy` (`c2air,legacy-5ep-fifo`, `LEGACY=1`), `-pstore-cached` (`/delete-property/ mem-type`). dtc W=1 clean. build.sh asserts the 6-MTD CCPA map (2.2) in every DTB |
| Boot image | ANDROID! v2, page 2048, gzip Image, DTB descriptor at header 1644/1648/1652 (`mkbootimg.py` = port of f-io's Rust packer; `--check` verified on the flashed f-io v9.4.0 boot.img) |
| Initramfs | the baseline recovery initramfs: `baseline/build.sh` writes its list (`INITRAMFS_LIST`), with the shared `baseline/common/initramfs/` (init, flash-rootfs, flash-lib.sh, reboot, usb-update) and the board's `recovery/flash-kernel`; `RECOVERY_USB=0` (no USB host port). iter1-22: f-io's static Andes BusyBox + `initramfs/` (research material, not built) |
| Firmware in Image | regulatory.db (wireless-regdb 2026.05.30, Ubuntu 22.04 package 2026.05.30-0ubuntu1~22.04.1, sha256 2fb33ca0...e6b, 6,380 B), CONFIG_EXTRA_FIRMWARE, unsigned |
| Rootfs | made by `baseline/build.sh` (2.4): squashfs (xz) below 0x700000 of mtd3, the OCBM overlay region above; modules and AIC firmware from the kernel build's `pack` step; board files `rootfs/` (radio, radio-id, radio.conf) and `src/bt-attach.c`; shared files `baseline/common/rootfs`. iter19-22: a jffs2 test rootfs filling the slot; iter1-18: squashfs xz 3,190,784 B |
| Build id | `uname -v` = `#c2air-<12 hex> PREEMPT 2026-01-01 00:00:00`, also in `c2air-version`. kernel/build.sh hashes every input of ours (DTS, config fragments, patch series, overlay, the kernel/regdb/AIC pins, the initramfs list with the content of every file it names, build.sh, mkbootimg.py, pincheck.py, EXTRA_CFG content, knob values) into KBUILD_BUILD_VERSION |
| Toolchain | kernel: Lima VM `y175-kbuild` (Ubuntu 22.04 aarch64), riscv64-linux-gnu-gcc 11.4 (`KERNEL_CROSS_COMPILE`; the Alpine bare-metal riscv-none-elf gcc cannot link the vDSO), dtc, qemu-system-riscv32 6.2. Userspace/rootfs: Lima `ccpa-build` with the vendor riscv32-linux-musl GCC 10.4.0 (x86_64, through qemu-user binfmt, `QEMU_LD_PREFIX`), `CROSS_COMPILE=<that>-` |

### 2.4 Build

The shared baseline build makes the whole image; the board's kernel builder is called by it:

```sh
baseline/build.sh BOARD=riscv-v821b            # boot.img (kernel/build.sh c2air) + squashfs rootfs, variant nousb
tools/build_fdk_aac_riscv32.sh                  # riscv32 libfdk-aac for carplayd (prefix under $OCBM_CACHE)
./build.sh --target riscv32                     # the complete OCBM set (carplayd with default features)
tools/ocbm_overlay.sh --target riscv32          # the OCBM overlay image (board glue boards/c2air-v821b/overlay)
```

- `baseline/build.sh` reads `riscv-v821b/board.env`, writes the recovery initramfs list and runs
  `kernel/build.sh c2air source config build pack check` with it (`INITRAMFS_LIST`); output under `$TOP`, never in
  the tree. Kernel host: Lima `y175-kbuild`; userspace/rootfs host: Lima `ccpa-build` (2.3 Toolchain).
- `kernel/build.sh qemu` builds the same kernel with `config/qemu-smoke.cfg` and its own init; `smoke` boots it under
  qemu-system-riscv32 virt (`SMOKE_ROOTFS=<squashfs>` mounts a rootfs image). Knobs (DMA, LEGACY, AIC_DEBUGFS,
  TRACE, BOOTTRACE, USBPATH, PSTORE_CACHED, USBDMA, EXTRA_CFG) each give their own build id.
- Gates in `check`: DTB readback and the 6-MTD map, dtc W=1 and `make W=1` on the touched objects, `pincheck.py`
  (135 entries), every module import (nm -u) resolved, `mkbootimg --check`, sizes (boot.img <= 0x310000).
- QEMU cannot prove: any V821 driver, Andes cache paths, UART0 RX on the pads, gadget compositions on real hardware,
  anything run by the vendor-GCC binaries outside qemu-user.
- The research-era build (iterations 1-22: research repo layout, f-io release BusyBox, jffs2 test rootfs,
  init-order harness, radio fixture) is history (4).

### 2.5 Delta from f-io

f-io's V821B target is a sibling product: its provisioning crate declares `PROJECT = "ly6238"`; this unit reports
`project=ly6239`, `custom_name=VehiConn`; f-io's DTS model "LIVI Link V821B". f-io's kernel booted this unit with NCM
and the SDIO card (milestone 0). This board differs: BT on UART1, UART0 console with RX, PC16 button, watchdog with
PRCM release, MFi 3.0 on i2c1, 3 LEDs.

| Area | f-io | Measured here | Ours |
|---|---|---|---|
| Entropy | crng waits on interrupt entropy (332 s) | jitter entropy credits within 2 s once something blocks on /dev/random | init reads /dev/random: ready 1.6-2.2 s |
| Rescue shell | unauthenticated telnetd :23 + :2323, static `bindshell` on 2323 | | telnet :23 only, dev only, no bindshell; product ships none; since iter16 /init mounts the root before any rescue networking |
| AIC log | LOGERROR\|INFO\|DEBUG\|TRACE\|FW, hundreds of level-less printk | 254 INFO + 26 `<4>` lines per Wi-Fi load at 115200 | ERROR only; level-less printk -> DEBUG/ERR (aic 0003); `AIC_DBG=` to debug |
| awbase heartbeat | delayed work, every 10 s | vendor OpenSBI stops the kernel ~1 min after calls stop ("awbase abnormal") | kept; SBI extension id and OpenSBI semantics UNVERIFIED |
| BusyBox ISA | static Andes build, SIGILL under qemu | vendor-GCC 1.37.0 the same | f-io's = rescue shell; vendor-GCC in the rootfs; plain-rv32gc zig builds for QEMU only |
| Boot image compression | gzip -9 | U-Boot knows gzip, lzma, lzo, lz4, bzip2 (no zstd/xz). iter8 Image: gzip 3,165,436, lz4 -12 3,555,296, lzma -9e 2,632,901, lzo -9 3,456,913; host inflate gzip 1 : lz4 0.12 : lzma 3.1 : lzo 0.35 | gzip (lzma ~2-3x slower inflate for 530 KB; lz4 unproven in this U-Boot and over the slot) |
| AIC driver | radxa-pkg/aic8800 @516e3b0 (SDK 0123) | 0509 builds on 7.2 with 30 API hunks; no in-tree driver; AICSemi btaic v5 (serdev BT) unmerged | friendlyarm 17b18a8 (0509) + ours 0002 |
| AIC firmware | radxa 0123 set | stock Image embeds an older set | 0509 set; 0123 loads on 0509 (optional) |
| Radio power | host built in, chip powered from boot | built in: powered ~0.56-0.94 s until an unbind; unbind/rmmod drop PD11/PD17; `mmc_hw_reset()` cannot leave the chip off | MMC_SUNXI=m: no probe at boot; regulator + pwrseq hold PD11/PD17 low; radio-up insmods, radio-down rmmods (`sunxi_mmc_remove -> mmc_remove_host -> mmc_power_off`); bind/unbind kept for a built-in driver |
| BT firmware | `aicbsp_set_subsys(AIC_BLUETOOTH)` only under CONFIG_PLATFORM_ROCKCHIP*; elsewhere the fdrv init loads Wi-Fi firmware and BT patch table | bsp alone: no HCI_Reset reply, exit 3 after 11.2 s | radio-up loads bsp + fdrv for every set; `bt` leaves wlan0 down |
| HCI close | 7.2 `hci_dev_close_sync()` sends HCI_Reset on close (HCI_QUIRK_RESET_ON_CLOSE) after the ldisc and cmd_work are gone | "Opcode 0x0c03 failed: -110" after 2 s; -4 with a signal pending | bt-attach does HCIDEVDOWN before every close; SIGKILL of the holder is the one remaining trigger (harmless) |
| MAC / BD | efuse via firmware, else default prefix + 2 random bytes per load; BT fixed default | random address changes every load | fdrv `aic_mac=` + bt-attach `-a` from radio-id |

Taken from f-io without re-measurement (UNVERIFIED beyond "works"): AON/main CCU models (apb-spc 192 MHz confirmed),
Andes cache/errata patches (0001/0002/0009), spif timings, USB PHY tune word 0x2e8, SDIO host driver + 50 MHz limit,
pinctrl tables for banks A/C/D (pinmux-pins confirmed for used pins).

### 2.6 What userspace gets from the kernel

Measured on the research images (iteration 21: rescue initramfs + jffs2 test rootfs). Under the baseline (2.1) the
flash is the 6-MTD map of 2.2 (squashfs root on mtdblock3, no jffs2), radio control is the board `radio` command
(`baseline/riscv-v821b/rootfs/`), and the recovery and rootfs tools are the shared baseline's (`baseline/README.md`);
the kernel interfaces below are unchanged.

| Resource | Name | Notes |
|---|---|---|
| Console | `/dev/ttyS0` (8250_dw 0x42500000, PLIC 3), 115200 8N1 | `/etc/console.conf` `CONSOLE_BAUD=` moves ttyS0 after boot; U-Boot, earlycon and boot log stay 115200 |
| BT UART | `/dev/ttyS1` (0x42500400, PLIC 4) | H4 500000 CRTSCTS; BT_HCIUART_H4 built in. `bt-attach`: HCI_Reset loop (20 x 500 ms), 0xfc70, TIOCSETD N_HCI, H4, HCIDEVUP, detached holder (/tmp/bt-attach.pid); HCIDEVDOWN before every close (`-t SECS`; SIGTERM/SIGINT/SIGHUP via signalfd); `bt-attach down\|up N` |
| ttyS numbering | ttyS0 = uart0, ttyS1 = uart1 | 8250_dw ignores aliases (DT order); `/proc/tty/driver/serial_8250` has MMIO and rx/tx counts |
| MFi | `/dev/i2c-1` 0x10/0x11 | `mfi-id`: `07 01 03 00 00 00 03 00`, sig 0x0040, challenge 0x0020, cert 0x0260; no kernel driver |
| LED chain | `/dev/spidev1.0`, mode 0, 3 MHz, 8 bit, `carlinkit,c2air-led`, PIO | one write() = one frame: 3 LEDs = 232 B (40 + 24x3 + 120); 64-byte FIFO refilled from the TX-ready IRQ. `ledset`; `/etc/led.conf` `LED_COUNT=3`, `LED_BOOT=green@1`; `-n` overrides |
| Flash | `/proc/mtd` mtd0-3, `/dev/mtd0-3` (+ro); no mtdblock, no block layer | `mount -t jffs2 mtd:rootfs` (by name; `mtd2` works). jffs2: zlib + rtime read, CMODE_NONE write (rewritten data stored uncompressed), no summary |
| Wi-Fi | sunxi-mmc.ko, aic8800_bsp.ko, aic8800_fdrv.ko in `/lib/modules/7.2.13/`; firmware `/lib/firmware/aic8800d80/` (`aic_fw_path=` / `AIC_FW=`) | wlan0 exists while the fdrv is loaded, up only when wanted (`WIFI_UP=1`); no p2p0 (AP on wlan0); cfg80211/nl80211, no WEXT; driver regdomain country 00 self-managed; `iw reg` served by the built-in db. KERN_INFO per load: firmware version, bt patch version, "SDIO clock left to the mmc core: 50 MHz (actual 48 MHz, host max 50 MHz)" (bsp and fdrv) |
| Radio | `radio-up\|radio-down wifi\|bt\|both`, `radio-reset [set]`, `radio-status`, `radio-id [wifi\|bt\|all]`; `/etc/radio.conf` (RADIO_BOOT=off, BT_UART/BAUD/FLOW/RETRIES/RETRY_MS, WIFI_UP); `/tmp/radio.log`; `/tmp/radio.state` = wanted set | each run writes a /dev/kmsg marker ("c2air radio-up <set> start <uptime> pid <n>", `<14>`); BT baud/flow are read from the "bt uart_baud"/"bt uart_flowctrl" dmesg lines (aic 0005), radio.conf as fallback; the "done" line counts `<3>`/`<4>` since the marker. States: off \| wifi \| bt-only \| both. radio-reset = radio-down both + radio-up <set> (the only cold restart). `RADIO_BOOT=wifi\|bt\|both`: /init runs radio-up detached (dev). `radio-status` "holder:" prints a SIGKILLed holder as "stale: no such process" |
| Identity | `radio-id`: wifi=, wifi_src=, bt=, bt_src= | 1.7 MAC policy; measured stable across up/down, radio-reset, reboot, firmware A/B, btmgmt power cycle |
| USB device | one UDC (musb 0x44100000, peripheral) | configfs, `ncm` + `ffs` built in. `MODE=ncm` = `ncm.usb0`; `MODE=ocbm` = `ffs.ocbm` (one FF/F0 interface, bulk IN + OUT; ocbmd owns ep0, `/sbin/ffs-desc` stands in). `/etc/usb.conf` = boot mode; `usb-mode ncm\|ocbm [DELAY]` switches live (detached, /tmp/usb-mode.log); `usb-renum [DELAY]` re-enumerates (2-4 s, /tmp/usb-renum.log). No ACM (removed iter5, -6.7 KB). FIFO table: ep1 double-buffered both ways + ep2 interrupt (2,176 B of the vendor-proven 5,120 B); legacy = five single-buffered endpoints |
| Button | `/dev/input/event0`, `BTN_0`, polled 50 ms, debounce 20 ms | read in 16-B records (`dd bs=16`; evdev returns EINVAL for 1-15 B reads, so `hexdump -C` fails); `btn-test [N] [SECS]`. Plain input event bound to nothing (owner rule) |
| GPIO | `/dev/gpiochip0` + `/sys/class/gpio`; line names service-button, wlan-en (PD11), wlan-reset (PD17), led-chain-din (PD13), stock-led_gpio0..2 (PC2/PC1/PC0), stock-matrix-* (PD14-16) | PD11/PD17 owned by regulator/pwrseq; static base 0 |
| Watchdog | `/dev/watchdog` (sunxi_wdt `allwinner,sun300i-v821-wdt`; max 300 s, default 16); sysfs identity/timeout/state/bootstatus/nowayout | disarmed by design; `wdt-test on\|off\|status\|reset\|feed`, `wdt-ctl [-d DEV] guard\|feed\|disable\|info` |
| Random | no `/dev/hwrng` | crng from the timer-jitter loop when init reads /dev/random: 1.61 s (iter14), 2.04 s @ (iter19/20) |
| DMA | none in the default image | optional-dma carries the wiring |
| Debug | `/sys/kernel/debug/{clk/clk_summary,gpio,pinctrl/42000000.pinctrl/pinmux-*}`, `/proc/interrupts`, sysrq, `/dev/mem` (no STRICT_DEVMEM), `/proc/modules`, `/proc/kallsyms` (23,481 lines), tracefs `/sys/kernel/tracing` | oops frames `symbol+0x../0x..` (no frame pointers; stack scan gives extra frames). 132 events: irq, musb, gadget, net, napi, skb, sched, timer, workqueue, initcall, mmap_lock, rseq, module, raw_syscalls. `trace-usb [SECS]`; raw: `echo 128 > buffer_size_kb`, `echo 1 > events/irq/enable`, `cat trace`, `echo 0 > events/enable`, `echo > free_buffer` |
| Persistent log | `/sys/fs/pstore`, `/dev/pmsg0` | `showlog`; `logsave` (explicit, to `logsave/` on the rw root, refuses below 512 KiB free) |
| Networking | AF_PACKET, INET, IPv6, UNIX; no bridge, no netfilter | `CONFIG_BRIDGE=y` (+~80 KB raw) if wlan0/usb0 are ever bridged |
| uname | `Linux 7.2.13 #c2air-<id> PREEMPT 2026-01-01 00:00:00` | fixed KBUILD_BUILD_TIMESTAMP, `LOCALVERSION=` |
| Rescue tools | telnet :23 over NCM at 10.0.0.1 (`net-up`: 0x0525:0xa4a1 "C2Air rescue", no router option); console shell on ttyS0 unless loopback is detected | /sbin: uart-test, bt-test, wifi-test, radio-*, bt-attach, wdt-test, wdt-ctl, usb-mode, usb-test, usb-renum, usb-perf, usb-prof, trace-usb, trace-boot, ffs-desc, btn-test, mfi-id, selftest, showlog, logsave, ledset, net-up/net-down, cpubench (rescue BusyBox: `tail -n N`, not `tail -N`). NCM runtime setup is one function, `ncm_net` in /etc/ncm.sh. With the test rootfs mounted, init links its applets and `/mnt/root/usr/{bin,sbin}` into `/usr/local/bin` in 4 execs |

Freestanding tools: Linux/RISC-V does not zero registers at execve, so `gp` holds the parent's global pointer;
`_start` runs crt0's `.option norelax; la gp, __global_pointer$` first.

### 2.7 Device tree (`dts/c2air-v821b.dts` + patches-ours/0002 in the dtsi)

| Node | Content | Status |
|---|---|---|
| cpus, plic, l2, dcxo 40 MHz, aon_ccu, ccu, pio (banks A/C/D) | f-io dtsi | |
| memory 64 MiB, opensbi 0x80fc0000+0x40000 no-map | f-io | |
| `serial@42500000` | snps,dw-apb-uart, reg-shift 2, io-width 4, PLIC 3, CLK_BUS_UART0, RST_BUS_UART0 | TX/RX/clock proven; PL4/PL5 mux left to U-Boot |
| `serial@42500400` | same, PLIC 4, bit16, `uart-has-rtscts`, PD7-PD10 mux 6 | HCI proven; pin order UNVERIFIED |
| `i2c@42502400` | sun6i-a31-i2c, PLIC 11, 400 kHz, PD18/PD19 | proven |
| `spi@44026000` + led@0 `carlinkit,c2air-led` 3 MHz, PD13, no `dmas` | f-io + 0003 | proven; the -dma DTS adds `dmas = <&dma 23>, <&dma 23>` |
| `spi@44f00000` spif + jedec,spi-nor 100 MHz quad + 4 partitions, `vcc-supply = <&reg_vcc3v3>` | f-io driver, our map | ~20 MB/s read |
| `ramoops@80f90000` reserved-memory, `mem-type = <1>` | ours | proven since iter12 |
| `mmc@44021000` 4-bit, 50 MHz, non-removable, sdio-irq, vmmc = reg_wlan (PD11, 200 ms), pwrseq reset PD17 (100 ms) | f-io | proven; bound at radio-up |
| `usb@44100000` musb peripheral + `phy@44100400` (tune 0x2e8) | f-io + 0007 | NCM proven; ocbm enumerates; no VBUS detect |
| `reset-controller@4a00001c` reset-simple `allwinner,sun6i-a31-clock-reset` + `watchdog@4a001000` `allwinner,sun300i-v821-wdt`, `resets = <&prcm_rst 3>` | ours | proven iter4 |
| `dma-controller@43002000` sun20i-d1-dma, 4 ch, 54 req, PLIC 51, clocks bus (0x080 bit9) + mbus (0x084 bit13, parent mbus-dma-en 0x088 bit2), reset 0x090 bit9 | ours; disabled by default, okay in the -dma DTS | completed transfer NOT proven |
| gpio-keys-polled PC16 `BTN_0`, `gpios = <&pio 2 16 (GPIO_ACTIVE_LOW \| GPIO_PULL_UP)>`, no pinctrl state | ours | proven |
| `regulator-vcc3v3` fixed always-on; `vcc-pc-supply`/`vcc-pd-supply`, NOR `vcc-supply` | ours | removes "supply not found"; 3.3 V not measured |
| gpio-line-names, chosen stdout-path serial0, aliases serial0/1, i2c1, spi1 | ours | |

Button without a pinctrl state: a `pinctrl-0` on gpio-keys makes pinctrl the mux owner of PC16 and the strict pinmux
then refuses the GPIO request ("pin PC16 already requested by gpio-keys", 80 = 2*32+16); a GPIO request alone sets mux
0 and `GPIO_PULL_UP` reaches `sunxi_pconf_set()`. A pio hog fails the same way.

Not in the DT: THS (no mainline driver, no calibration; a wrong driver could trip the 110 C critical), GPADC (U-Boot
does the boot-key read), TRNG (C14), CE, bank-L pinctrl (a wrong layout kills the console mux), PWM, RTC (no
battery), EHCI/OHCI (no host connector), `ndma@43001000`.

### 2.8 Drivers and subsystems

#### 2.8.1 CCU additions (patches-ours/0001)

Decoded from the stock Image's `hw_clks` table (IMG+0x4c75dc, 173 entries; `ccu_common` 0x40 bytes before its
`clk_hw`: word 3 = enable mask, word 6 = register) and reset table (IMG+0x4b2ec4, 12-byte {mask, 0, reg}). Every entry
f-io modelled reproduces f-io's values.

| id | name | reg | bit | parent | reset |
|---|---|---|---|---|---|
| CLK_BUS_UART0 12 | bus-uart0 | 0x080 | 15 | apb-spc | RST_BUS_UART0 7 = 0x090 bit15 |
| CLK_BUS_UART1 13 | bus-uart1 | 0x080 | 16 | apb-spc | RST_BUS_UART1 8 = 0x090 bit16 |
| CLK_BUS_DMA 14 | bus-dma | 0x080 | 9 | ahb | RST_BUS_DMA 9 = 0x090 bit9 |
| CLK_MBUS_DMA 15 | mbus-dma | 0x084 | 13 | mbus-dma-en | |
| CLK_MBUS_DMA_EN 16 | mbus-dma-en | 0x088 | 2 | ahb | stock id 0x63 "mbus-en"; chained so sun6i-dma's two clocks open all three gates |

Decoded, not added: trng gate 0x080 bit11 / reset 0x090 bit11; ce bus 0x080 bit6, ce mod 0x018; ths bus 0x084 bit1 /
reset 0x094 bit1, ths clock 0x040; gpadc bus 0x084 bit0 / reset 0x098 bit0; uart2/3 0x080 bit17/18.

#### 2.8.2 DMA (sun6i-dma in the D1 configuration)

Off in the default image; patches-ours/0004 has never completed a transfer on silicon; optional-dma (`DMA=1`) is the
test image. iter2: the first LED frame went out through DMA, then PLIC 51 stormed ("irq 1: nobody cared", disabled
after 100000 interrupts) and every spidev write timed out (-110): mainline's handler loops `num_pchans /
DMA_IRQ_CHAN_NR` = 4 / 8 = 0 times, so status is never cleared. 0004 rounds up and bounds the per-channel loop by
num_pchans. 0005 silences "Failed to request TX/RX DMA channel" when the DT names none.

#### 2.8.3 Watchdog driver and policy

patches-ours/0006 adds `allwinner,sun300i-v821-wdt` (soft_rst 0x08, seconds shift 5 with mode BIT(4), max 300,
optional reset released at probe, restart through soft_rst); 0002 adds `prcm_rst` (reset-simple at 0x4a00001c,
deassert = set bit, watchdog on line 3). Mainline's sun20i map wrote 0xb at [7:4] (= bit 4 + "5 seconds" here) with
PRCM bit 3 clear: no reset (iter3). Proven iter4: arm, feed, magic-close stop, reset 12-16 s after a close without
`V`. Mode register live: 0x40 at boot, 0x211 armed 16 s, 0x0 after the magic close. UNVERIFIED: PRCM bit 3 reset vs
gate, the other bits of 0x1c, mode bit 4, behaviour at 300 s.

Policy (owner, final): no armed hardware watchdog; recovery is soft (OCBM heartbeat, stack restart, USB
re-enumeration, a persistent RAM log). `/etc/watchdog.conf` `WDT_MODE=off`, `WDT_TIMEOUT=16`; HANDLE_BOOT_ENABLED
off; NOWAYOUT off; init checks MODE every boot and stops a running timer through open + magic close. `WDT_MODE=guard`
or `wdt-test on [T]` arms it for a dev session (wdt-ctl guard feeds every second); a feeder dying without `V` reboots
~16 s later. Soft recovery primitive `usb-renum [DELAY]`: unbind, +1 s rebind, until "configured" (2-4 s); usb0's
address and udhcpd survive. Supervisor design (OCBM's job): on N missed keepalives write the reason to /dev/pmsg0,
restart the stack, `usb-renum`, back off exponentially; never open /dev/watchdog. FEL + xfel recovers a kernel that
does not come up.

`usb-mode ocbm` test (iter16): 3 s delay, unbind, rebind with ffs.ocbm +2.05 s, "configured" +1.0 s, ffs-desc
"descriptors accepted (1 interface FF/F0, bulk IN + bulk OUT)"; config string "ocbm", MaxPower 2, bmAttributes 0x80;
FunctionFS mounted as `ocbm` on /dev/ffs-ocbm; usb0 down, telnet gone; idle ~90 s "configured"; `usb-mode ncm` back
5.1 s after the command; devmem 0x420000a0 = 0 throughout.

#### 2.8.4 USB performance

musb PIO, one interrupt per 512-byte packet (iter4: 1,018,877 interrupts for ~430 MB). The stock vendor UDC runs
controller DMA and double-buffers its bulk pair (ep1 bulk single 512 B at 0x200/0x400, ep2 bulk double 1024 B at
0x600/0xa00, ep3-5 interrupt single 512 B up to 0x1400); mainline has neither.

| Image / NCM window (`tx_timeout_us`) | board -> host | host -> board | ping avg |
|---|---|---|---|
| 5-endpoint single-buffered (iter1-6), 300 us | 22.4 (idle 0 %, 341 B/irq) | 50.9 (idle ~52 %, 470 B/irq) | 0.98 ms |
| same, 1000 / 2000 / 5000 / 10000 / 20000 us | 33.8 / 38.0 / 40.0 / 39.9 / 39.9 | | 2.67 ms at 2000, 5.66 ms at 5000 |
| double-buffered table, 300 / 2000 / 5000 us | 22.6 / 43.4 / 45.3 | 65.4 (idle 62 %) | |
| iter7 default (DPB + 2000 us) | 43.6 / 43.5 (1000 us 38.8) | 66.7 / 78.6 (idle 76-80 %) | 2.68 ms |
| iter14 default | 42.1-42.6 (462 B/irq, idle 0 %) | 81.9-82.8 host side; board 59-60 (479 B/irq, idle 25 %) | |
| iter21 re-measure (2026-10-28) | 42/42/42 (462 B/irq, idle 0 %) | 67.0/77.0/67.5 host side (477-479 B/irq, idle 21-31 %) | 4 MiB transfer sha256 equal |

Defaults since iter7: DPB table (0007) and 2000 us window (`NCM_TX_TIMEOUT_US` via
`/sys/module/usb_f_ncm/parameters/tx_timeout_us`, 0008; +1.7 ms latency; no effect on FFS). Inert: `NCM_MSS=8000`
(macOS keeps MTU 1500), `NCM_QMULT=20`, `TXQLEN`, TCP buffers, HZ/preemption. Why IN is slow: f_ncm flushes an NTB
`tx_timeout_us` after its first datagram; at 300 us each NTB carries one datagram. OUT receives full 16 KB NTBs. IN
limit ~45 Mbit/s at 100 % CPU; per packet IN ~180 us, OUT ~21 us.

| trace-usb run | direction | musb irq/s | handler avg / max us | us/KB | B/irq |
|---|---|---|---|---|---|
| iter12 / 13 / 14, usb-perf tx 150 | board->host | 9052 / 8875 / 9088 | 23.1 / 23.1 / 23.2; max 120 / 103 / 102 | 48.5 | 487 |
| iter12 | host->board | 16048 | 40.6 / 214 | 82.8 | 502 |

0014: IN -1.1 us/irq, -2.3 us/KB (-4.5 %); OUT noise. The IN cost is the per-NTB software path (softirq, TCP copy +
checksum, skb alloc/free, `ncm_wrap_ntb` memcpy, qdisc, u_ether stop/wake); u_ether has no SG/TSO/csum/NAPI/GRO.
OCBM over FunctionFS (2026-11-30, kernel with 0016, unpaced host): echo 512 B-64 KiB with 0 mismatches at 25-27
Mbit/s; sink 15.7 Mbit/s. Controller DMA (1.10) is the only path to a non-CPU-bound link (~30x fewer musb interrupts).

#### 2.8.5 pstore / ramoops

192 KiB at 0x80f90000-0x80fc0000 (below OpenSBI's no-map region): console 64 KiB, pmsg 64 KiB (/dev/pmsg0), two 32
KiB dmesg records; PSTORE_RAM/CONSOLE/PMSG, no compression (+~24 KB Image incl. Reed-Solomon). A watchdog reset keeps
the region (boot0 and U-Boot leave it alone); `reboot -f` kept pmsg but not the console record (iter5); a power cycle
is not a proven path. `pstore.kmsg_bytes` 10 KiB default.

rv32 has no uncached page attribute (`pgprot_noncached()` touches `_PAGE_MTMASK` bits that are zero without
Svpbmt/T-Head PMA), so every mem-type was a cached vmap and a reset dropped dirty lines (iter11: three 0xFF runs,
64 + 128 + 128 B). 0013 maps `mem-type = <1>` zones through the PA bit-32 alias the vendor OpenSBI maps uncached (f-io
0009 path; vmap_pfn; not DT-only because `phys_addr_t` is 32-bit on rv32). Cost +104 B text, +128 B rodata; boot line
"ramoops: unbuffered zones mapped through the uncached DRAM alias". Measured (iter12, 3 sysrq-c crashes under
`wdt-test on 16`): 0 runs of 0xFF; the dmesg record stops before "end Kernel panic", which console-ramoops-0 has.

#### 2.8.6 CPU clock

Linux has no PLL_CPU model, no cpufreq. U-Boot's rate reader (0x212da-0x21378, table 0x3f2cc): AON +0x588 source
[26:24] (0 dcxo, 1 PLL +0x040, 4 PLL +0x000, 5 fixed 1024 MHz, 6/7 fixed 768 MHz), divider [4:0]+1; PLL +0x000 = dcxo x
(N+1) / P, N = [15:8], P = 4 if bit 3 else [3:2]+1; PLL +0x020 = dcxo x (N+1) x 2 / (M+1). boot0 writes +0x000 N = 47
P /2 (960 MHz), +0x588 source 4 /1, +0x584 source 6 /1, +0x500/+0x504 source 1 /4; the +0x040 PLL (N = 117) only if
not enabled (live N = 29, so not written). cpubench v2 (64 dependent `add`s per iteration): 911.6-922.5 MHz; taken
branch 4.8-4.9 cycles; L1 load-use 1.9-2.0 cycles. Stock cpufreq OPPs 360/480/600 MHz at 920/1000 mV. Ours runs
boot0's 960 MHz (60 % above the stock top OPP) at boot0's core voltage; every soak ran without a fault. A cpufreq step
needs the voltage path decoded first (AON +0x80, soc_pmu0); a wrong PLL value hangs the SoC (FEL only). Decision:
keep 960 MHz.

#### 2.8.7 musb OUT packets dropped on an idle endpoint (patches-ours/0016, resolved 2026-11-30)

`usb: musb: gadget: keep OUT packets when a request is queued`. `musb_ep_restart()` flushed the RX FIFO (twice) when a
request was queued on an idle OUT endpoint, dropping packets the host had sent while no FunctionFS read was queued.
Symptom: Android Auto TLS "bad record MAC" on the phone; the hosts had paced C2Air OUT writes (511-byte chunks, 20 ms
gaps) to 0.2 Mbit/s to avoid it. With 0016 the link runs unpaced (2.8.4 numbers). Host pacing is off by default in
ocbm-host, the macOS app and the Android app; `OCBM_C2AIR_PACE=1` restores it in ocbm-host and the macOS app.

### 2.9 Kernel config decisions (`config/c2air.cfg`)

| Decision | Why / cost |
|---|---|
| Native 8250 console, not SBI hvc | RX and interrupt-driven I/O; SBI console is output-only polling |
| `earlycon=uart8250,mmio32,...` without baud | keeps U-Boot's divisor |
| PREEMPT_LAZY | riscv 7.2 offers only LAZY, full PREEMPT and RT (NONE needs ARCH_NO_PREEMPT, VOLUNTARY !ARCH_HAS_PREEMPT_LAZY) |
| HZ 250 | crng jitter loop credits one bit per tick (1 s to ready vs 2.6 s at HZ 100) |
| LOG_BUF_SHIFT 15 | 32 KiB holds a loglevel-8 boot (31 KB); f-io's 17 cost 536 KiB |
| SLUB_TINY; no COMPACTION/CMA/SWAP/THP/PM/CPUFREQ/VMAP_STACK | 64 MiB, no CMA consumer |
| Trace events, no function tracer | riscv 7.2 needs `-fmin-function-alignment` (gcc >= 14) with C; no kprobes; idle cost two ring-buffer pages (`trace_buf_size=128k`) |
| KALLSYMS (functions) | readable oops/panic frames; changes `struct module` |
| BASE_SMALL | PID_MAX_DEFAULT 4096 (sysctl up to 32768); saved_cmdlines 256 -> 32 KiB |
| BT_LE kept | 25 KB raw / 7 KB gzip |
| No RD_* decompressors | initramfs uncompressed in the gz Image |
| BLOCK + MTD_BLOCK_RO + SQUASHFS (XZ only, single decompressor), no JFFS2 (baseline, 2026-11-30) | the CCPA's read-only squashfs root on mtdblock3; MMC_BLOCK and partition parsers stay off. iter19-22 ran without the block layer on a jffs2 root (iter19 savings: block layer 101,690 text, mtdblock 11,524, squashfs+xz 23,576) |
| Modules: bsp + fdrv, sunxi-mmc; MODULE_UNLOAD | bsp and fdrv define the same symbols: cannot be built in |
| MMC_SUNXI=m | radios-off is structural; no kernel_init wait; sunxi-mmc.ko 26,428 B in the rootfs, +38 exports, insmod + probe 0.37 s |
| BT over UART, SDIO_BT=n | only the baud (1.5M -> 500000) patched |
| cfg80211, no WEXT/mac80211; regulatory.db built in, unsigned | REQUIRE_SIGNED_REGDB off keeps X.509/PKCS7 out |
| USB gadget NCM + FFS only | ACM removed iter5 |
| INPUT + EVDEV + gpio-keys-polled | ~40 KB raw; polled: f-io pinctrl has no GPIO IRQ function |
| WATCHDOG_SYSFS; HANDLE_BOOT_ENABLED off; NOWAYOUT off | 2.8.3 |
| CONSOLE_LOGLEVEL_DEFAULT 7 | synchronous 115200 console costs ~0.4 s before "Run /init"; product: `quiet loglevel=4` |
| EFI off; no MMC block, eMMC pwrseq, partition parsers | no firmware/block device |
| LD_DEAD_CODE_DATA_ELIMINATION | same initcalls/drivers/exports; "experimental": second to revert |
| RISCV_EFFICIENT_UNALIGNED_ACCESS | live "1.85x (fast)" misaligned access; drops a ~25 ms probe; first to revert on an unaligned oops |
| INET_TABLE_PERTURB_ORDER 10 | 4 KiB instead of 256 KiB at boot |
| No APLIC/IMSIC, SRAM controller, sun4i timer (0009) | V821 has a PLIC and the RISC-V timer |
| No spi-nor vendor tables (0010) | XT25F128F is in none; SFDP either way |
| No COREDUMP, namespaces, AIO, FHANDLE, memfd_secret, cachestat, kstack randomization, SBI v0.1, SBI earlycon, D1 LDO, DEBUG_MISC/MEMORY_INIT | no user |
| TRIM_UNUSED_KSYMS | 249 exports kept (bsp 77, fdrv 207, sunxi-mmc 46 imports); an out-of-tree module needs CONFIG_UNUSED_KSYMS_WHITELIST |
| AIC debugfs off; CRYPTO_HW off; no RFKILL; BT_DEBUGFS off | nothing reads them; rfkill would be a second state machine beside the real power switch (hostapd's rfkill line is harmless) |
| Kept although unused | ERRATA_THEAD (12 B), RESET_SUNXI (0 B after DCE), SCSI_MOD/MTD_CFI/NLS selects |

Intended dmesg lines: `usb_phy_generic...: dummy supplies not allowed for exclusive requests (id=vbus)`; `gpiochip:
Static allocation of GPIO base is deprecated`; `clk: Not disabling unused clocks`; `Kernel memory protection not
selected by kernel config` (the four `<4>` boot lines); musb regdump "Error unknown readw offset" only when reading
regdump; `<7>aicbsp` teardown lines once per bsp unload.

Size change log (each change measured alone against a bit-exact rebuild of the previous iteration; B):

| Iter | Change | text | payload | resident | Decision |
|---|---|---|---|---|---|
| 9 | EFI off | -54,554 | -40,960 | -30,424 | kept |
| 9 | KALLSYMS off | -5,890 | -280,576 | -505,376 | reverted iter11 |
| 9 | RISCV_EFFICIENT_UNALIGNED_ACCESS | -15,934 | -12,288 | -15,272 | kept |
| 9 | LD_DEAD_CODE_DATA_ELIMINATION | -63,232 | -55,296 | -100,748 | kept |
| 9 | INET_TABLE_PERTURB_ORDER 10 | 0 | 0 | -258,048 allocated | kept |
| 9 | 0009 (-44,983 text), 0010 (-8,888), 0011 + CMODE_NONE (-10,832; -393,216 vmalloc), block trims (-22,237), 12 small trims (-19,451), COREDUMP (-10,596) | | each -10,240 to -36,864 | each -17,060 to -71,000 | kept |
| 9 | cumulative | -251,903 | -462,848 | -788,064 | |
| 10 | TRIM_UNUSED_KSYMS | -419,741 | -215,588 (gz) | -443,544 | kept |
| 10 | 0012 pin table; AIC debugfs off | 0 | -833 (gz) | -4,352 | kept (fdrv.ko -53,712) |
| 11 | KALLSYMS (functions) | +5,070 | +233,472 | +410,428 | kept |
| 11 | trace events only | +382,031 | +282,624 | +850,892 | kept |
| 11 | BASE_SMALL | -4,392 | -4,096 | -9,000 | kept |
| 12 | 0015: seven trace classes off | -218,370 | -172,032 | -614,180 | kept |
| 12 | 0013 / 0014 | +104 / +104 | 0 | | kept |
| 13 | AIC SDK 0509 + patches | +194 | +10,240 | +4,268 | kept |
| 14 | MMC_SUNXI=m | -3,578 | 0 | -13,048 | kept |
| 19 | 4-MTD map, BLOCK/MTD_BLOCK/SQUASHFS/XZ off | -136,790 | -112,952 | -171,932 | kept |

Rejected or measured only: -O2 (text +823,204, 434,637 over the slot); DEBUG_FS off (payload -38,912; clk_summary,
gpio and regdump are live checks); BT_LE off (payload ~-12 KB; owner keeps it); lz4 packing (payload +258,048, U-Boot
lz4 unproven, ~3.6 MB frame now over the slot); lzma (-530 KB, +200-300 ms inflate); JUMP_LABEL (+2,048 to +4,096);
FRAME_POINTER (text +312,144); RISCV_ISA_C=n (text +1,347,652); FUNCTION_TRACER without C (414,157 over the slot).

Trace event classes (0015): with a class off, its TRACE_SYSTEMs expand to the !TRACEPOINTS_ENABLED stubs plus
one-byte weak placeholders; all on = vmlinux byte-identical to upstream. Never listed: mmap_lock, rseq, module, sched
(build failures or a jump into data; fdrv imports `__tracepoint_sched_set_state_tp`). Cost per class (tracepoints;
payload): CFG80211 204, -53,248; MM 70, -26,624; DMA 31, -10,240; NET_PROTO 50, -22,528; FS 82, -26,624; DRIVERS 84,
-22,528; KERNEL 28, -8,192; all seven 549, -172,032 (resident -614,180). Kept: irq 7, musb 23, gadget 26, net 16,
napi 2, skb 3, sched 41, timer 16, workqueue 4, initcall 3, mmap_lock 3, rseq 2, module 5, raw_syscalls 2, other 2 =
155 tracepoints, 132 events.

7.2.13 bump (iter21): 7.2.11 had 285 commits; the decisive one for this build is 958034078c5f (RV32
`load_unaligned_zeropad()` fixup used an 8-byte mask on a 4-byte load; RV32 + EFFICIENT_UNALIGNED_ACCESS +
DCACHE_WORD_ACCESS all set here); plus Bluetooth UAF/race fixes (hci_sync, hci_sock, SCO, RFCOMM, MGMT, ISO), ipv4
checksum_start, UDP/RAW exceptions, nexthop races, af_packet, riscv ptrace info leak, workqueue, xarray, mremap.
7.2.12 + 7.2.13: 42 commits touch a compiled file, minor (workqueue, tcp getsockopt UAF, futex, exit, fsnotify,
eventfs, tracing filter, netlink, pipe, gpiolib, sched). Nothing touches sunxi, musb, jffs2, spi-nor/spif, ncm/ffs,
mmc-sunxi, watchdog, 8250, cfg80211 core or crypto. Patch series: 0 rejects, offsets/fuzz identical to 7.2.10.
Build vs iter20: config identical, 957 objects (95 differ), modules differ only in .modinfo/build-id, 249 exports;
extable.o has `andi -4` / `andi 3` where iter20 had `-8` / `7`.

### 2.10 Flashing and FEL recovery

On the baseline (the CCPA's procedures, `baseline/README.md` §5), over NCM with ssh/scp and the bench key (2.1):

| Part | Command | Notes |
|---|---|---|
| kernel (mtd2) | recovery `flash-kernel [--if-changed] <image\|host:port> <sha256>` (board `recovery/flash-kernel`), or from the rootfs `flashcp` + read-back | recovery runs from this partition: an interrupted write needs FEL. Same image for every unit (no per-unit staging) |
| rootfs (mtd3) | recovery `flash-rootfs [--if-changed] <image\|host:port> <sha256>` | repairable: the bootstate mark keeps the next boot in recovery until a verified write clears it |
| OCBM overlay | scp, `ocbm-overlay write <img> <sha256>`, reboot | the complete set (Rule #1) |

No USB stick path (`RECOVERY_USB=0`). UART fallback: `baseline/common/tools/uart_xmodem_send.py` into the recovery's
`rx` (~10 KB/s, `--check` verifies the sha256).

Conversion of this unit (2026-11-30, from its iteration-21 4-MTD system): in-system full backup (kept privately,
outside the repo); boot.img written to the old `boot` MTD with `flashcp` + read-back; reboot into the new recovery (no
squashfs yet); rootfs transferred over UART XMODEM (the fresh persist archive had no key, and plain `nc` truncates on
macOS); `flash-rootfs`; rootfs boot (NCM, ssh with the built-in key); scp the overlay, `ocbm-overlay write`, reboot
into OCBM. Later the 0016 kernel was written from the rootfs with `flashcp` + read-back. Since then the bench key is
also in the recovery initramfs.

Research-era notes still valid on macOS: bind every host connection to the C2Air's interface (`nc -b <if>`, `ping -b
<if>`; stale address: `sudo ipconfig set <if> DHCP`); `nc -w 5` exits at stdin EOF with the socket unflushed (C60):
use a sender that does `sendall` + `shutdown` and compare sha256 on both sides. `flashcp -v <file> <mtd>` (this
argument order); send its output to a file, never into `head`/`tail`.

Over FEL (1f3a:efe8):

```
# software FEL from a running kernel (no button needed)
devmem 0x4A000208 32 0x5AA5A55A; sync; reboot -f
xfel write32 0x4A000208 0                      # clear the flag, else FEL again on the next reset
# write + readback-cmp; never touch uboot (0x000000..0x060000) or env (0xEA0000..0xEB0000)
xfel spinor write 0x060000 boot.img
xfel spinor read 0x060000 0x310000 /tmp/rb && cmp /tmp/rb boot.img
xfel spinor write 0x370000 rootfs.img
xfel spinor read 0x370000 <image size> /tmp/rb2 && cmp /tmp/rb2 rootfs.img
```

- Exit FEL by full power removal (~10 s). `xfel reset`, a USB replug and a watchdog soft reset from FEL (`xfel
  write32 0x4a00001c 8; xfel write32 0x4a001008 0x16aa0001`) do not reliably leave FEL (the soft reset booted once,
  then twice returned to FEL silently).
- Hardware FEL: hidden button held at power-on (owner's press). The whole NOR is rewritable over USB, so a bad flash
  on the C2Air is recoverable. FEL is the last resort: the recovery paths above come first.
- Restore points: the 2026-11-30 pre-conversion full backup (private); in the archive: the iter21 pair; the iter20
  pair; the stock-based 8-MTD full-chip image (`xfel spinor write 0` of it; only with the owner); the pre-iter19
  full-chip readback. The archive's mtd2 backup before iter21 held no local changes.
- Recovery proven on iter20 (research image): R1 (root marker renamed -> ro rescue, mtd2 unchanged, back to rw); R2
  (mtd2 erased -> rescue with NCM, FEL reflash with cmp readback, normal rw boot, persistence); R1 FEL variant (boot
  slot erased over FEL, readback all 0xFF, iter20 boot.img restored with cmp, power cycle, booted). mtd0/mtd3 md5
  unchanged throughout. The U-Boot response to an empty boot slot was never observed.
- UART push on the research rescue (no NCM): only at 115200, in chunks with a per-chunk acknowledgement and byte count
  (raw `base64 -d` cannot be ended: ^D does not work in raw mode). macOS termios cannot set 921600 (no B921600;
  tcsetattr rejects 923077) and the FTDI dongle receives nothing above ~600 kbaud. macOS resets the serial port to
  9600 when `cat` opens it: set the baud after the open (C62). The 2026-10-28 recovery pushed boot.img as base64 in
  1409 acknowledged chunks (911 s), sha256 a59ea480... = SHA256SUMS, flashcp to mtd1, readback equal.
- Any further USB-DMA test goes over NCM only (2.11 C2).
- Host side: another OCBM box shared the host with the same VID:PID 0x0525:0xa4a1 and bcdDevice 0x0702 (10.10.10.x);
  NCM moved to 10.0.0.1/24 (C63); tell the boxes apart by locationID / product name and bind every connection.

Live check reference of the research images (iteration 21; the Root / MTD map, NCM, USB-mode, build-id and radio-*
rows describe that image, not the baseline):

| Block | Command | Pass |
|---|---|---|
| Build id | `uname -v; cat /etc/c2air-version; cat /mnt/root/c2air-test/version` | same id in all three; a mixed pair gives "Unknown symbol" or radio-up exit 2 |
| Boot time | UART stamps; `dmesg \| grep -c -E 'sunxi-mmc\|mmc0'` before any radio-up | 2.1 timeline; 0 mmc lines |
| Tools step | the tools line's /proc/stat bracket | user+sys 0.37-0.38 of 0.39 s, idle 0, iowait <= 0.02, forks 8, intr 1,190-1,250 (iter18; iter19 adds ~0.1 s idle, C66) |
| RAM | `head -3 /proc/meminfo; dmesg \| grep Memory:`; `meminfo-diff`, `fincore` | 2.1 RAM; run-to-run spread 130-200 kB; gap > ~300 kB: check vmallocinfo, slabinfo |
| Kernel facts | `cat /proc/sys/kernel/pid_max`; kallsyms line count; tracing buffer_size_kb/events; available_events count | 4096; 23,481; "7 (expanded: 128)"; 132 events, none of kmem\|cfg80211\|tcp\|clk\|writeback\|dma\|task\|rdev |
| Radios off | /init "radio: PD11=.. PD17=.." line; `radio-status`; `devmem 0x420000a0 32` | 0/0, "state: off", no modules |
| radio-up bt cold | `radio-down both; radio-up bt; radio-status; iw dev wlan0 scan` | rc 0, ~4.2 s, HCI_Reset try 1, "bt-only", scan "Network is down (-100)"; exit 3 = no BT patch loaded |
| radio-up wifi / both | `radio-up wifi`; `iw dev`; `dmesg \| grep -i 'unknown symbol'` | 3.65-3.94 s / 3.87 s; wlan0 managed, txpower 18 dBm; both: hci0, "AIC8820" |
| radio-down | `radio-down bt`; `cat /proc/modules; devmem 0x420000a0 32` | modules gone, PD11=0 PD17=0, `<3>/<4>` 0/0, 0.17-0.30 s |
| Detach paths | `bt-test detach`; `bt-attach -d /dev/ttyS1 -t 2`; SIGTERM; SIGKILL; count `Opcode 0x0c03` | +0 for the first three (`-t 2` 2.06 s wall); SIGKILL +1 "-4" |
| Driver lines | `dmesg \| grep -E 'firmware version\|bt patch version\|bt uart_\|SDIO clock\|regulatory domain'`; `/sys/kernel/debug/mmc0/ios` | btmode 5, 500000, flowctrl 1, lpm 0, tx_pwr 28463; ios 50000000 / actual 48000000 Hz, 4-bit, 3.3 V |
| MAC / BD | `cat /sys/class/net/wlan0/address; hcitool dev; radio-id all` around cycles and reboots | stable, locally administered unicast, wlan0 != BT, src=sid |
| MAC override | `echo wifi_mac=<WIFI_MAC> > /mnt/logo/radio.conf; radio-reset both; radio-id`; remove, reset | wifi_src=conf:wifi_mac, then sid again |
| AP 2.4 / 5 GHz | /tmp/hostapd.conf (interface=wlan0, driver=nl80211, ssid, hw_mode=g, channel=6, wpa=2, WPA-PSK, CCMP, passphrase, ctrl_interface=/tmp/hostapd_ctrl; no `country_code=00`), `hostapd -B`, `hostapd_cli status`; then channel=36 hw_mode=a ieee80211ac=1 | state=ENABLED freq=2437 then 5180; `iw reg get` country 00 self-managed; "Could not configure driver mode" = wlan0 must be down first |
| btmon / btmgmt | `timeout 10 btmon -t` around radio-up bt; `btmgmt info`; `btmgmt power off/on` | Reset Success, Read BD ADDR decoded, version 13, manufacturer 2875, le + secure-conn |
| optional-fw0123 | `AIC_FW=/tmp/fw0123 radio-up both` | 0123 versions, no ext1 requested, wlan0 + hci0 |
| MFi | `i2cdetect -y 1`; `mfi-id` (i2ctransfer, 600 us hold on NACK) | 0x10 and 0x11; error 0x00 (0x02 after byte reads is an i2cget artefact) |
| Button | `btn-test 4 5`; `btn-test 8 40` + presses; raw `dd if=/dev/input/event0 bs=16 count=4 \| hexdump -C` | timeout rc 1 with no press; per press EV_KEY BTN_0 code 256 value 1/0 + EV_SYN |
| LED / SPI PIO | `ledset red@1; ledset off; ledset green@1` x10; `echo LED_COUNT=1 >> /etc/led.conf` | LEDs follow; no "timeout transferring", "nobody cared"; no dma IRQ |
| uart0 RX | `uart-test`; `/proc/tty/driver/serial_8250` | echo, rx moves |
| Pins | `pinmux-functions`, `pinmux-pins` | gpio_in, gpio_out, sdc1, spi1, spif, twi1, uart1; PC16, PD11, PD17 GPIO |
| NOR | `cat /sys/bus/spi/devices/spi2.0/spi-nor/{jedec_id,partname}` | `0b4018`, `spi-nor-generic` |
| pstore | `dmesg \| grep -A1 'ramoops: using'` | "ramoops: using 0x30000@0x80f90000, ecc: 0" + the unbuffered line |
| Panic in pstore | `wdt-test on 16`; marker to /dev/pmsg0; `echo c > /proc/sysrq-trigger`; after reset `showlog`, count 0xFF runs | "sysrq triggered crash", 14 frames, 0 runs, NCM back <= 14 s. Never sysrq-c without the watchdog armed |
| Root / MTD map | `cat /proc/mtd`; `grep mtd:rootfs /proc/mounts`; `dd if=/dev/mtd2 bs=65536 count=179 \| sha256sum` at ~60 s and ~10 min; write a file, `reboot -f` | mtd0 uboot 00060000, mtd1 boot 00310000, mtd2 rootfs 00b30000, mtd3 env 00010000; `jffs2 rw`; sha256 unchanged at idle (wear rule); file persists |
| NCM / DHCP | host lease, route; unit `ifconfig usb0; cat /etc/udhcpd.conf; pidof udhcpd` | lease 10.0.0.100/24 (server 10.0.0.1, lease 3600, no router/dns); one udhcpd; first Request answered 2-3.5 s late (C48) |
| USB modes | `usb-mode`; `usb-test`; `usb-mode ocbm\|ncm`; host `ioreg -p IOUSB -l -w0` | "RESULT: PASS, ocbm mode: host configured, FFS endpoints assigned"; ncm "usb0 mtu 1500 qmult 5 max_segment_size 1514 tx_timeout_us 2000" |
| net-down / net-up | `net-down; net-up; pidof udhcpd` | one udhcpd with a new pid, new usb0 HWaddr |
| Soft recovery | `usb-renum 3` | "RESULT: PASS", configured 2-4 s after rebind |
| Watchdog | `devmem 0x4a001018 32`; `wdt-test status`; `wdt-test on 16 / off / feed 30 / reset` | 0x40 DISARMED; armed 0x211; reset in ~16 s |
| Throughput | `usb-perf tx 64` / `rx 64` + host receiver/sender (archive tool), 3 runs; `trace-usb 10` | 42.1-42.6 / 81.9-82.8 Mbit/s; IN avg 23.2 us/irq |
| Clocks / CPU | `grep -E 'uart\|spc\|twi1\|dma' clk_summary`; `cpubench` | bus-uart0/1 under apb-spc 192000000; 911.6-922.5 MHz |
| Console rate / heartbeat | `stty -F /dev/console 921600`; uptime > 2 min; `reboot -f` | clean text; no "awbase abnormal"; SRST restarts |
| Fault scan | `dmesg \| grep -i -E 'unknown symbol\|unaligned\|misaligned\|access fault\|\boops\b\|bug\|segfault\|unhandled'`; `dmesg -r \| grep -c '^<4>'` | nothing; four `<4>` lines. Unaligned: revert RISCV_EFFICIENT_UNALIGNED_ACCESS first |
| Optional images | DMA image + `ledset` x5, `grep dma /proc/interrupts`; trace-boot image + `trace-boot`; legacy image A/B | DMA +1 irq per ledset, no "nobody cared"; flash the default back after each |

### 2.11 Open issues

Ids are stable and shared with the work items (5); closed numbers are not reused.

| id | Issue | Status |
|---|---|---|
| C2, C3 | USB controller DMA (1.10). V1 (iter22 optional-usbdma, build 92434bfcd4fc, `patches-ours-usbdma`, `USBDMA=1`) registered a musb dma_controller: the NCM link never came up (6-byte OUT stuck in ep1, RxCSR 0x0007, DMA counters 0); no transfer completed. A UART push of V2 at a raised baud left the console unusable until a power cycle; iter21 restored over the UART at 115200. V2 (89d3875ce6c5; both knobs off at boot, mapping refused while off) built, NOT flashed. Required by the owner; parked; next test over NCM only | OPEN |
| C4 | function tracer: riscv 7.2 DYNAMIC_FTRACE needs gcc >= 14 with C; no-C build 414,157 B over the slot | parked (events suffice) |
| C68 | `mount -o move /dev /mnt/root/dev` with the rescue BusyBox is a non-recursive bind (no /dev/pts; initramfs /dev left mounted); works for /dev/console | OPEN, low; product init mounts its own devtmpfs/devpts |
| C6 | board->host 42.1-43.2 (iter12-14) vs 43.5-43.8 (iter10): within variance | no action |
| C50 | IN/OUT asymmetry is per-NTB software cost and one packet per interrupt; not fixable below controller DMA | attributed |
| C14 | no TRNG driver can be grounded (moving counter, no random output, control unknown); jitter loop stays | OPEN |
| C20 | UNVERIFIED list: MFi 3.0 SCL maximum; uart1 pin order; USB FIFO RAM beyond 0x1400; PRCM 0x1c bit 3 reset vs gate; watchdog mode bit 4 and 300 s; 3.3 V rail; PD17 alone resets BT; B/C LEDs; FEL pin; awbase SBI id | verify when a design needs it |
| C27 | firmware licence: no statement in either set | decided: firmware included, terms in NOTICE.md; keep 0509 |
| C31, C46 | tools step 0.38-0.39 s, ~0.2 s CPU-bound above the idle cost 0.12-0.17 s (install 0.06 + 401-name loop 0.09 + rm+ln 0.02); ~3,000 intr/s, 8 forks; candidates LED SPI and console interrupts, `ncm_net` forks | parked |
| C66 | iter19 tools stamp +0.18 s vs iter18 with a 0.14 s mount: ~0.1 s idle inside the step (inferred: jffs2 page-in as interrupt-driven waits) | not chased (owner) |
| C39 | /init stamps run 0.065-0.074 s behind printk (cause UNVERIFIED) | add ~0.07 s before comparing |
| C40 | BusyBox ash as PID 1: an interrupted `wait` leaves the next `read` hanging | rule: no signal-bounded waits in /init |
| C41, C42, C48, C49 | cosmetic: usb-mode lists configfs attribute files; a late UDC can start two telnetd (second fails to bind); udhcpd answers the first Request 2-3.5 s late; pstore may hold only console-ramoops-0 | low priority |
| C47 | usb-perf ARP host detection not run on the device | run with the next flash |
| C51 | stock U-Boot console muted by the FDT, not env | understood; unmute patch skipped (console not needed, checksum risk) |

Resolved (cause -> fix):

- C69: Android Auto TLS "bad record MAC" over the OCBM link; hosts paced OUT writes to 0.2 Mbit/s -> musb RX FIFO
  flush in `musb_ep_restart()` on an idle OUT endpoint dropped host packets; patches-ours/0016 (2.8.7), pacing off
  (2026-11-30).
- C29: UART1 CPR/UCV read 0 (UART0 too), MCR=0x0B, AFCE 0: software flow control in the 8250 core; HCI at 500000
  works.
- C54: PC16 double claim, spi1 DMA warning, "supply not found" -> button without pinctrl state + `GPIO_PULL_UP`;
  0005; fixed `regulator-vcc3v3`.
- C55: DMA IRQ storm -> 0004; DMA off by default since iter3.
- C56: `gp` fault in freestanding tools -> crt0 sets gp first.
- C57: watchdog never reset -> 0006 V821 map + 0002 PRCM release.
- C52: env/env-redund are read-only in the DT by design; writes only over FEL after a readback backup.
- C53: the RTC_GPR(2) flag persists -> `xfel write32 0x4A000208 0`; only a full power removal reliably exits FEL.
- C58: 0xFF runs in pstore after a reset -> 0013 uncached alias.
- C59: host lost every USB device under load average 36 (host indexing daemons): not a board fault.
- C22: Run /init 0.921 s from a built-in sunxi-mmc probe racing `async_synchronize_full()` -> MMC_SUNXI=m (-0.34 s);
  tool links in 4 execs (HOST MAC 2.899 -> 1.486 s).
- C60: macOS `nc` truncation -> socket sender with `sendall` + `shutdown`, sha256 on both sides.
- C61: trace classes mmap_lock, rseq, module, sched cannot be compiled out -> never listed.
- C21: cold `radio-up bt` exit 3 -> the fdrv init loads the BT firmware; radio-up loads bsp + fdrv for every set.
- C24: "Opcode 0x0c03 failed" on close -> HCIDEVDOWN before every close.
- C25, C26: 3 `sdio_err` lines per bsp unload; no SDIO clock line -> aic 0010, aic 0007.
- C30: `aicbsp_platform_power_off()` empty, `mmc_hw_reset()` cannot leave the chip off -> sunxi-mmc rmmod is the
  power switch; no rfkill.
- C32: idle MemFree gap = reclaimable page cache (648 kB), no leak.
- C33: `radio-status` stale-pid reporting -> holder state outside the hci0 test.
- C36, C37: tools outside the build id -> packed and hashed by build.sh.
- C38: "bound after 0 x 100 ms" is correct (insmod returns after the async probe).
- C63: same host address on two host interfaces reached the other box -> NCM 10.0.0.1/24, bind every connection.
- C35: MAC override verified (applied to wlan0 and hci0, invalid values rejected, survives reboot); env-over-radio.conf
  precedence not tested (env empty, env writes forbidden).
- C34, C64: rv32 `struct input_event` is 16 B (btn-test decoded 24 B; `hexdump` reads 15 B -> EINVAL) -> `dd bs=16`.
- C43: after a `MODE=ocbm` boot a later `usb-mode ncm` had no udhcpd.conf -> `ncm_net` in /etc/ncm.sh is the one
  copy; udhcpd restarted, not start-if-absent.
- C44: usb-perf parsed the binary udhcpd.leases as text -> usb0 neighbour from /proc/net/arp.
- C62: macOS resets the port to 9600 on `cat` -> set the baud after the open.
- C65: f-io and vendor-GCC BusyBox SIGILL under qemu-riscv32 -> plain-rv32gc zig builds for QEMU only (1.36.1 rescue
  config for the initramfs role, 1.38.0 defconfig for the test rootfs).
- C67: iter19 root stayed read-only: f-io's rescue BusyBox (no FEATURE_MOUNT_FLAGS) turned `mount -o remount,rw
  /mnt/root` into data "relatime" -> "jffs2: Unknown parameter 'relatime'". Fix (iter20): `mount -t jffs2 -o
  remount,rw mtd:rootfs /mnt/root` (two arguments: no mount table read); `-o ro,noatime` rejected (noatime unknown
  too). Verified on the unit (iter20, iter21). Console use: always the two-argument form. Gate: the init-order
  harness runs f-io's rescue config and checks "Unknown parameter".

## 3. Userspace decisions (product rootfs)

State: superseded 2026-11-30 by the baseline structure (2.1-2.4: squashfs rootfs, OCBM overlay, shared recovery and
rootfs scripts). Kept as the research-era design record (2026-10-28, for the jffs2 product root); where it differs from
section 2, section 2 is current. Package sizes below are squashfs-xz estimates ("xz-est"); jffs2 is ~1.3x of them.

### 3.1 Constraints

| # | Constraint |
|---|---|
| G1 | Boots and sits idle: radios unpowered (PD11=PD17=0, no modules, no hci0/wlan0) until OCBM commands them |
| G2 | Radio set per session: BT only / Wi-Fi only / both, commanded by OCBM |
| G3 | USB: one function at a time. NCM = maintenance, `ffs.ocbm` (FunctionFS) = product link |
| G4 | OCBM does keepalive; soft recovery = restart stack + `usb-renum`; `WDT_MODE=off`; nothing opens /dev/watchdog |
| G5 | Persistent RAM log: pstore 192 KiB at 0x80f90000, `showlog` |
| G6 | Wear rule (2.1): mtd2 jffs2, 179 x 64 KiB blocks, 7 GC reserve; configuration, pairing state and software only |
| G7 | Latest vendor radio firmware: SDK 0509 set |
| G8 | Stable MAC/BD: SID-derived or `radio.conf` override |
| G9 | No telnet/rescue shell in the product (test images only) |
| G10 | `quiet loglevel=4` in the product image only; BT_LE, DMA_SHARED_BUFFER, pid_max 4096, Wi-Fi power delays kept |
| G11 | BusyBox + test tools; BT/WLAN debug tools as space allows |
| G12 | dropbear only as decided (D3) |
| G13 | Kernel slot: boot.img <= 3,211,264 B; spare 436,050 (iter21) |
| G14 | Rootfs slot 0x370000..0xEA0000 = 0xB30000 = 11,730,944 B; jffs2 only (no block layer, squashfs, OVERLAY_FS); image = the slot (`--pad`); usable for writes = whole clean blocks minus the 7-block reserve |
| G15 | Rootfs pairs with its kernel; always flashed as a pair |
| G16 | Userland rv32imafdc, ilp32d hard float, static musl; Rust needs `--cfg libc_unstable_musl_v1_2_3` (time64) |
| G17 | No battery RTC: boots at the epoch; nothing at boot depends on wall time; time from OCBM CT_SETTIME |
| G18 | RAM: MemFree ~54.9-56.3 MB idle with the test rootfs; radio session -2 to -3.6 MB (1.7); pid_max 4096 |

### 3.2 Layout, mounts, writability

Partitions: 2.2. Root = the jffs2 on mtd2, mounted ro by the initramfs, remounted rw because it carries the marker,
entered by `switch_root`. No overlay.

| Mount point | Type | Notes |
|---|---|---|
| / | jffs2 `mtd:rootfs`, rw, relatime | writable under the wear rule |
| /dev | devtmpfs handed over (bind today, C68) | /dev/pmsg0, /dev/spidev1.0, /dev/i2c-1, /dev/ttyS1, /dev/input/event0, /dev/watchdog |
| /proc, /sys, /sys/kernel/config, /sys/fs/pstore | not moved by switch_root: the product /init mounts them again | |
| /tmp | tmpfs, `size=` cap (8 MB proposed, UNVERIFIED), mode 1777 | all runtime state: radio.state/log, usb-mode.log, hostapd.conf, udhcpd.conf, leases, daemon logs |
| /var, /run | symlinks to /tmp/var, /tmp/run | /var/lib/misc created by /init |
| /mnt/logo | directory of the root | `radio.conf` (radio-id reads it as a plain file) |
| debugfs, tracefs | debug builds only | |

| Path in the root | Target | Why |
|---|---|---|
| /etc/udhcpd.conf | /tmp/udhcpd.conf | `ncm_net` writes it |
| /etc/hostapd.conf | /tmp/hostapd.conf | generated per session; 0x5703 must describe the same file |
| /etc/mtab | /proc/mounts | |
| /etc/serial_number | /tmp/serial_number (written at boot from the stable radio id; format UNVERIFIED) | ocbmd reads it |
| /etc/carplay/ (bt_link_keys), /etc/carplay_peers.bin | real files (D7) | ocbmd writes BT link keys and AirPlay peers at pairing; a bond on tmpfs is lost at reboot while the phone keeps its half ("Pairing Unsuccessful") |
| /etc/wifi/hostapd.conf, /etc/wifi/udhcpd-cp.conf | real files (templates, W9) | the AP-up script copies them |

Directories the build creates empty: /dev /proc /sys /tmp /run /var /mnt/logo /etc /root. mtimes: build.sh sets every
mtime to epoch 0 before mkfs.jffs2 (`touch -h -d @0`), the same as the boot clock (a later build date would make the
epoch clock older than the files).

Initramfs handoff (2.2) and what moves: the product initramfs keeps f-io's BusyBox (312,908; mounts, switch_root,
fallback), a trimmed init-lite (W1) and ledset (3,074) + led.conf (LED before the switch). Moved to the rootfs (one
copy, so a script fix becomes a rootfs-only change): radio-*, bt-attach (7,908), wdt-ctl (4,704), usb-mode,
usb-renum, net-up/down, ncm.sh, the .conf files, showlog. Debug tier only: wdt-test, usb-perf/-prof/-test,
trace-usb/-boot, uart-test, bt-test, wifi-test, btn-test, mfi-id, selftest, cpubench, ffs-desc, logsave. Removed from
the product initramfs: telnetd start, NCM bring-up, UART RX probe, console shell loop. iter18 initramfs = 435,305 B =
BusyBox 312,908 + init 16,538 + sbin 78,567 + etc 7,503 + four binaries 19,752; movable ~105,822 B raw (effect on the
gz payload not measured). The dev/test boot.img keeps today's initramfs; both profiles read one script tree (W3).

### 3.3 Product boot sequence

| # | Stage | What happens | Status |
|---|---|---|---|
| 0 | U-Boot, kernel | `quiet loglevel=4` in CONFIG_CMDLINE (product only, ~-0.4 s); radios off structurally | decided |
| 1 | init-lite | mount proc/sys/devtmpfs/configfs/pstore; log PD11/PD17; mount MTD `rootfs` ro; marker check; LED `green@1`; window per D12 (0 s); hand over /dev; `exec switch_root /mnt/root /init` | as today up to the switch |
| 2 | rootfs /init (W4) | mount proc, sysfs, configfs, pstore, /tmp; /tmp/var, /tmp/run; `ifconfig lo up`; entropy kick `dd if=/dev/random` in the background; read /etc/*.conf; watchdog check (MODE EN=1 -> `wdt-ctl disable`); write /tmp/serial_number; `exec /sbin/init` | not written |
| 3 | BusyBox init (PID 1) | `/etc/inittab`: `::sysinit:` gadget prepare per MODE, `::respawn:` `c2air-supervise`, `::ctrlaltdel:` reboot, `::shutdown:` sync. PID 1 is `init`, not an ash loop (C40). The vendor-GCC BusyBox has INIT + FEATURE_USE_INITTAB; never run as PID 1 on the unit yet | UNVERIFIED |
| 4 | gadget | MODE from /etc/usb.conf: `ocbm` = `ffs.ocbm` only, functionfs on /dev/ffs-ocbm, descriptor writer (ocbmd or `ffs-desc`), UDC bound after ep1/ep2 exist; `ncm` = ncm.usb0, udhcpd, no telnetd | FFS enumeration proven with the stand-in; with a real ocbmd UNVERIFIED |
| 5 | idle | LED `green@1`; radios off; processes init, supervise, ocbmd; nothing listens on a non-loopback address except what ocbmd binds | target |

The current MODE=ocbm boot path is wrong for the product: net-up creates the NCM gadget and `ncm_net` starts udhcpd
and telnetd before `usb-mode ocbm 1` switches: a 1-3 s telnet window on every boot. W5 creates the gadget directly in
the requested mode with an `NCM_TELNET=1` gate, off in the product.

Not started in the product: radios/AIC modules/sunxi-mmc (until `radio-up`; `RADIO_BOOT=off` is the only honoured
value); telnetd or any network shell; NCM unless MODE=ncm or `usb-mode ncm`; hostapd, AP udhcpd, bt-attach (per
session); the hardware watchdog; UART RX probe and console loop (dev only); debugfs/tracefs; logsave or any flash log
writer; dropbear outside MODE=ncm (D3); any button action (`/dev/input/event0` stays a plain event).

LED states: boot and idle `green@1` (`LED_BOOT` in /etc/led.conf, set before the switch); further states belong to
OCBM through `ledset`; a fault indication (`red@1` when the supervisor gives up) is a proposal for the owner.

### 3.4 OCBM launch and supervision

| Item | Spec |
|---|---|
| Binary | the complete OCBM set (`baseline/common/shared/ocbm-set`), static, stripped, riscv32gc musl, hard float; the supervisor starts ocbmd |
| Transport | ocbmd today opens `/dev/usb_accessory` (f_accessory, Android-only); this kernel has none: ocbmd needs an FFS backend on /dev/ffs-ocbm (ep0 descriptors as ffs-desc writes them, ep1 0x81 IN / ep2 0x01 OUT, ENABLE/DISABLE events instead of POLLHUP) (W7). The UDC binds only after the descriptors are written (usb-mode sleeps 1 s for it) |
| Supervisor | `/sbin/c2air-supervise` (W4), respawned by init: exports the env, starts ocbmd, writes one line to /dev/pmsg0 per exit, backs off 1, 2, 4 .. 30 s (reset after 60 s up), calls `usb-renum` once after N = 5 (proposed) fast failures, never opens /dev/watchdog, never reboots |
| Hang detection | ocbmd touches /tmp/ocbmd.alive each tick, supervisor kills -9 on a stale mtime (ocbmd writes /tmp/host_present but no liveness beat yet: W7) |
| Host keepalive | ocbmd `HEARTBEAT_GRACE` 10 s declares a subscribed host gone; recovery from there = `usb-renum` and/or `radio-reset` |
| Env | `PEERSTORE_PATH`, `CARPLAY_STATE_DIR`, `CARPLAY_HOSTAPD_CONF=/tmp/hostapd.conf`, `BOX_HOSTAPD_CONF`, `CARPLAY_HCI_BACKEND=native` (values UNVERIFIED); the C `bt-attach` is the attach, not the Rust btattach |
| Logs | size-bounded: `syslogd -C<KB>` + `logread` or a capped pipe; only lifecycle lines (start, exit, restart, renum, radio result) to /dev/pmsg0 (64 KiB ring) |
| Not reused | the stock-port blackbox/stack scripts (write to UDISK every 5 s: wear rule, UDISK gone); the AP-up script's libnl-tiny gate (hostapd 2.11 is static, W9) |

### 3.5 Radio command contract (OCBM calls these)

| Command | Meaning | Exit codes |
|---|---|---|
| `radio-up wifi\|bt\|both` | power chip, load sunxi-mmc + bsp + fdrv, wlan0 up for wifi/both, bt-attach for bt/both; adds to /tmp/radio.state | 0 ok; 1 usage; 2 host/power/card; 3 modules/firmware; 4 wlan0; 5 BT attach. A failing step leaves earlier ones up |
| `radio-down wifi\|bt\|both` | subtracts; when nothing is wanted rmmod fdrv, bsp, sunxi_mmc | 0; 1; 2 host would not unload; 3 module would not unload or hci0 stayed |
| `radio-reset [set]` | radio-down both + radio-up set (default the wanted set, else both) | radio-down's, then radio-up's |
| `radio-status` | read-only report; state off, wifi, bt-only, both, powered nothing up | always 0: parse the "== state:" line |
| `radio-id [wifi\|bt\|all]` | MAC/BD per 1.7 | 0; 1 usage; 3 no identity |
| `bt-attach` | called by radio-up | 3 no HCI_Reset reply, 4 BD refused, 5 ldisc/HCIDEVUP |

Gaps (W6): radio-up is additive (`radio-up wifi` with bt up yields both): proposal `radio-set off|wifi|bt|both`
(exact, idempotent). radio-up/-down read-modify-write /tmp/radio.state with no lock: `flock /tmp/radio.lock` in all
four scripts (BusyBox FLOCK built in). radio-up's health check degrades without `hcitool` and exits 0 either way.

Mode switching: `usb-mode` prints the composition and UDC state; `usb-mode ncm|ocbm [DELAY]` is detached (unbind, swap,
rebind; `RESULT: PASS|FAIL` in /tmp/usb-mode.log; exits 0 at once); `usb-renum [DELAY]` (its text still says "telnet
is back": make mode-aware, W5; behaviour with a live FFS ocbmd UNVERIFIED); `net-up`/`net-down` create/remove the
gadget; boot MODE from /etc/usb.conf. ocbmd's `MGMT_ENTER_NCM` writes /script/ncm_only and reboots (CCPA code path);
on this board it becomes a runtime `usb-mode ncm` (D14).

### 3.6 Packages and sizes

Method: per-file squashfs `-comp xz -b 64K -no-xattrs -noappend -all-root`, `unsquashfs -s` size minus the 253 B
empty baseline; tier images with `-mkfs-time 0 -all-time 0`. Rebuilding the test image this way gave 3.21 MB vs the
real 3,187,566 B (0.7 % off). The OCBM rows are a size estimate of four daemons from stale 2026-08-17
builds, not an install scope: OCBM installs as the complete set (`baseline/common/shared/ocbm-set`); re-measure the
whole set before the budget gate.

| Product core | Raw | xz-est |
|---|---|---|
| BusyBox 1.37.0 (vendor GCC 10.4.0, 401 applets; static symlinks in the image save ~0.06 s of `--install`) | 951,964 | 660,520 |
| aic8800_fdrv.ko / aic8800_bsp.ko / sunxi-mmc.ko | 786,924 / 161,492 / 26,428 | 178,136 / 45,148 / 7,662 |
| fmacfw_8800d80_h_u02.bin / fw_patch_8800d80_u02.bin | 338,056 / 32,768 | 213,548 / 22,622 |
| fw_patch ext0 / ext1 | 15,024 / 2,748 | 10,194 / 1,122 |
| fw_adid / fw_patch_table / aic_userconfig | 1,708 / 1,464 / 2,724 | 566 / 874 / 586 |
| hostapd 2.11 (static, WPA2-PSK) | 673,440 | 350,580 |
| bt-attach | 7,908 | 4,730 |
| radio-up / -down / -status / -id / -reset | 9,054 / 5,021 / 5,298 / 5,750 / 1,381 | 3,706 / 2,250 / 2,290 / 2,438 / 882 |
| usb-mode, usb-renum, net-up, net-down, ledset, showlog | 4,029 / 2,326 / 2,347 / 351 / 3,074 / 1,324 | 1,866 / 1,314 / 1,290 / 286 / 1,478 / 854 |
| wdt-ctl; /etc files | 4,704; ~7,500 | |
| core image (measured) | | 1,527,608 fs |
| ocbmd / iap2d / airplayd / carplay-wireless (stale) | 407,188 / 523,748 / 1,158,220 / 508,708 | 219,624 / 280,480 / 628,048 / 263,068 (1,391,348) |
| field diagnostics: iw / hcitool / btmon / btmgmt / tcpdump / hostapd_cli | 541,404 / 202,016 / 452,196 / 157,932 / 1,137,488 / 76,548 | tier 1,187,284 |

Debug tier (`TIER=debug`): flashcp 95,336, flash_erase 95,328, mtdinfo 99,420, boot-bench 4,749, meminfo-diff 4,601,
fincore 2,200, test scripts 37,017, ffs-desc + cpubench 7,140; total 345,791 raw, 203,348 xz-est.

Dropped for the product: fmacfwbt_8800d80_h_u02.bin (330,092; not referenced by name in either module), u04 patch and
table (4,800 / 416; chip is U02), aic_powerlimit (3,688; unreferenced) - all UNVERIFIED until the W11 A/B; hciattach
(42,056; replaced by bt-attach); mtd_debug (91,220); logsave (wear-rule exception, debug only); /c2air-test copies
and PROVENANCE.md; wpa_supplicant/wpa_cli. Total 479,602 raw, 294,400 xz-est.

| Image (squashfs-era content measure) | squashfs fs | Free in slot |
|---|---|---|
| test rootfs (iter18) | 3,187,566 | 8,540,160 |
| A: product without OCBM | 2,715,144 | 9,015,296 |
| B: A + four OCBM daemons (stale estimate) | 4,106,492 | 7,622,656 (65.0 %) |
| C: B + debug tier | 4,309,840 | 7,417,856 |
| everything incl. dropped | 4,604,240 | 7,122,944 |

jffs2 for the same content: iter19 test image 4,115,677 B of nodes (1.29x), 116 clean blocks -> 6,976 KiB free for
writes; tiers A 3,584,872, B 5,339,196, C 5,588,532 B (1.30-1.32x; B ~5.7 MiB free). Codec sweep on B (moot now): xz
128K -2.3 %, 256K -3.7 %, zstd-19 +7.3 %. RAM of the new stack on this kernel is not measured.

### 3.7 Security posture

| Area | Posture |
|---|---|
| Network services | none on a non-loopback address except what ocbmd opens (its A/V listeners bind 127.0.0.1; others UNVERIFIED); no telnetd; dropbear key-only in MODE=ncm (D3) |
| Root over USB | ocbmd CH_CONSOLE = root PTY; CH_FILE writes any absolute path as root with host-chosen content and mode (setuid masked; only ".." and "/" prefix checked); with a writable root it can replace any file persistently. Whether HELLO authenticates the host is UNVERIFIED (D11) |
| Writable surface | the root (wear rule) and capped /tmp; uboot and env read-only in the DT |
| MFi / identity | /dev/i2c-1 used by ocbmd only; carplay.key erased with UDISK (archive copies only); SID never printed |
| Update | C2Air: FEL/xfel or in-system flashcp; CCPA: Carlinkit-accepted update, then the recovery-capable boot installs the rootfs (D6); no update daemon |
| Applets | telnetd, ftpd, httpd, tftpd, `nc -l` exist in BusyBox but nothing starts them (D15) |
| Hardware | FEL by button or RTC flag needs physical or root access |

### 3.8 Verification plan

Build time (W2): image exactly 11,730,944 B with a cleanmarker in every block (`jffs2check.py`); warn if free clean
blocks minus the reserve < 1,048,576 B; per-tier sizes; image version id == kernel `uname -v` id; /init executable and
/etc/c2air-release present; no `telnetd` string in /init, inittab, rc, supervise, ncm.sh (outside the debug tier), no
`.log`, no dropped firmware; prebuilt `sha256sum -c`; `sh -n` on every script; the 3.2 symlink table present.

QEMU (extends `init-order.py`; the vendor-GCC BusyBox SIGILLs under qemu, so the root uses the zig 1.38 BusyBox, whose
`awk` has a segfault history: awk scripts stay in the radio fixture): product-ocbm (switch_root, PID 1 init, no
telnetd/udhcpd/usb0 at any time, `ffs.ocbm` only, stub ocbmd writes descriptors before the UDC binds, root `jffs2 rw`,
MTD md5 unchanged, /tmp capped); product-ncm (no telnetd unless `NCM_TELNET=1`); supervise (backoff 1, 2, 4 s, pmsg
line per exit, `usb-renum` after N, no /dev/watchdog); radio fixture from the new paths (143 checks); idle (PD11/PD17
= 0, no modules, `RADIO_BOOT` ignored); negative (no marker: stays in the initramfs, no network).

On the unit: pair ids match; idle PD11=0 PD17=0, `/proc/modules` empty, `devmem 0x420000a0` = 0, watchdog "disarmed
(MODE 0x40)"; no LISTEN on 0.0.0.0/:: except documented and no :23 at any time (host port scan during the first 10 s
of both modes); MODE=ocbm shows one FF/F0 interface; first OCBM exchange (HELLO/subscribe) once W7 exists; `usb-mode
ncm` and back; `usb-renum` with a live ocbmd; radio timings as 2.1 with `<3>/<4>` 0/0; kill -9 ocbmd gives a pmsg
line; `reboot -f` + `showlog`; pstore content under `loglevel=4` vs a dev image (D8); mtd2 sha256 identical at 1 and
10 min idle; `selftest` (uboot, GPT, env md5, 4-MTD map); 30 min idle soak then radio sessions, MemFree vs baseline,
process count << 4096; boot time to first host enumeration; product boot.img with the test rootfs (no marker): no
network, UART per D12.

### 3.9 Decisions D1-D16

| ID | Question | Decision (date) | Rationale / evidence |
|---|---|---|---|
| D1 | rootfs compression | no squashfs: jffs2 zlib per 4 KiB node (mkfs `-m size`, rtime where smaller), runtime writes uncompressed (2026-10-20) | compressed writes cost +11 KB text and a 390 KiB workspace |
| D2 | squashfs block size | moot (2026-10-20) | jffs2: 64 KiB erase blocks, 4 KiB nodes |
| D3 | dropbear / NCM maintenance | ship dropbear key-only as the NCM maintenance login, MODE=ncm only, no telnet in the product (2026-10-28) | without a login, NCM maintenance would be FEL only; dropbear 355,144 B raw (zig build) |
| D4 | debug tools in the product | ship whatever assists OCBM testing: iw, hcitool, btmon, btmgmt, tcpdump, hostapd_cli, plus process/trace tools; the recovery boot carries only what it needs to mount and flash (2026-10-28) | diagnostics tier 1,187,284 xz-est fits |
| D5 | writable areas | the root is writable, no overlay; per-boot/per-session files stay tmpfs symlinks (2026-10-20) | wear rule; OVERLAY_FS off |
| D6 | ocbmd delivery/update | staged: (1) finalize and back up the baseline; (2) install the complete OCBM set manually over NCM and test until all functionality is verified; (3) the cleaned-up OCBM baseline becomes the final image, delivered through the f-io/LIVI update mechanism: a Carlinkit firmware accepts the update, then the recovery-capable boot installs the rootfs image (2026-10-28) | the recovery-boot method exists for the CCPA (no FEL; mtds uboot, kernel, rootfs); the C2Air is the reference unit |
| D7 | writable /etc, bond stores | /etc on the root; radio.conf (/mnt/logo), usb.conf, BT link keys and AirPlay peers persist (written at pairing); runtime state in tmpfs (2026-10-20) | no re-pairing after a reboot; bonds are tiny and rare writes |
| D8 | `quiet loglevel=4` | test images verbose; production detailed events, not verbose; confirm pstore content after W12 (2026-10-28) | console-ramoops is console-filtered, dmesg panic dumps are not (UNVERIFIED) |
| D9 | default MODE | OCBM installed -> boot default ocbm; not installed -> ncm; ncm stays the maintenance mode via `usb-mode ncm` (2026-10-28) | |
| D10 | USB identity | OCBM 1314:2d00 (host-app support); 1314:1520 is the stock Carlinkit identifier and is NOT used for NCM (avoids confusion; the macOS app kicks a stock re-enumerate on it); NCM 1314:2d10, product string "OCBM NCM maintenance"; SID-derived serial (2026-10-28). Not implemented; the baseline (2026-11-30) keeps the OCBM identity 1f3a:ace2 (board.env) | 0x0525:0xa4a1 collided with another box on the host (C63) |
| D11 | CH_CONSOLE / CH_FILE in the product ocbmd | keep for now (the host app uses them); root over USB: revisit before any production release (2026-10-28) | |
| D12 | initramfs behaviour when the rootfs is not ours | UART shell only (physical access), Enter window 0 s in the product (2026-10-28) | recovery is FEL either way; the window costs 2 s per boot |
| D13 | firmware trim and licence | measure which files the D80 driver requests (W11), then drop unreferenced blobs (-211,762 xz-est); firmware included, terms in NOTICE.md (2026-10-28) | |
| D14 | `MGMT_ENTER_NCM` | runtime `usb-mode ncm`; a reboot reverts to the default; a trigger file may select otherwise (name and location to be fixed in the rootfs) (2026-10-28). Proposal, not decided: persistent file, `usb-mode ncm --persist` writes it | a reboot is a known-good revert |
| D15 | BusyBox | compile from source with the needed applets (vendor GCC) (2026-10-28) | trimmed zig table 406 -> 376 applets saved 89,432 raw |
| D16 | separate product boot.img | recommended yes, NOT confirmed by the owner | `quiet` is CMDLINE_FORCE and the no-telnet rule must hold on the failure path: both need a different boot.img |

### 3.10 Toolchain and OCBM-stack requirements

Static riscv32 musl, stripped; signatures verified for BusyBox, Dropbear, libpcap, tcpdump, libnl, iw, bluez (keys not
fingerprint-checked); host headers linux 6.16.12 (7.x header compatibility UNVERIFIED). Shipped tools and their build
record: `baseline/riscv-v821b/userspace/prebuilt-rv32/PROVENANCE.md` (binaries in the archive).

| Item | Bytes | Status |
|---|---|---|
| BusyBox 1.38.0 zig defconfig (406 applets) | 1,270,912 | QEMU only; shipped is 1.37.0 vendor GCC 951,964 |
| BusyBox hush only / trimmed (376) | 1,214,640 / 1,181,480 | planning |
| dropbear (ed25519 + chacha20, no password auth, no PQ kex) / dropbearkey / dropbearmulti | 355,144 / 282,280 / 407,712 | D3; PQ kex costs ~35 KB |
| tcpdump 4.99.7 + libpcap 1.11.0 | 1,137,488 | shipped, never run on hardware |
| iw 6.17 + libnl 3.12.0 | 541,404 | shipped |
| hcitool (bluez 5.87) | 202,016 | shipped |
| btmon / btmgmt (bluez 5.43, glib-free) | 452,196 / 157,932 | shipped |
| strace | not buildable (no riscv32 upstream) | |

BusyBox defconfig fails only on tc.c (TCA_CBQ_MAX) and hwclock.c (SYS_settimeofday): both disabled.

From the OCBM set (`baseline/common/shared/ocbm-set`; ocbmd in `box/ocbmd/`):

- Host-visible OCBM identity: 1f3a:ace2 (board.env; host apps key on it), interface class 0xFF sub 0xF0, 2 bulk
  endpoints (hosts walk endpoints).
- The set's Rust daemons (ocbmd, iap2d, carplayd, airplayd, ...): `riscv32gc-unknown-linux-musl`, static.
  Tier 3 target: `rustup run nightly cargo build -p <crate> --release --target riscv32gc-unknown-linux-musl -Z
  build-std=std,panic_abort` with `rust-src`; linker zig >= 0.16 (0.13 cannot build the rv32 musl CRT); prefer the
  vendor GCC for C. Assert ilp32d (a soft-float binary loads, then traps). No 64-bit atomics on rv32:
  `portable-atomic`.
- time64: without `--cfg libc_unstable_musl_v1_2_3` (target-scoped rustflags, needs libc >= 0.2.189) `time_t` is 4
  B where the kernel wants 8: carplay-wireless SIGSEGV at start, `thread::sleep` EINVAL, CT_SETTIME rejected,
  `SO_RCVTIMEO` mis-sized. Check: 0 `deprecated type alias` warnings on riscv32. `libc::timeval { .. }` literals
  stop compiling: `zeroed()` + field assignment.
- carplayd builds with its default features (wireless AAC-ELD mic uplink) against the riscv32 libfdk-aac from
  `tools/build_fdk_aac_riscv32.sh`; `./build.sh --target riscv32` builds the complete set.
- MFi: /dev/i2c-1 @0x11. Bluetooth: hci0 over /dev/ttyS1 500000 H4 RTS/CTS, `CARPLAY_HCI_BACKEND=native`, no BlueZ
  daemons.
- Wireless AP: hostapd + BusyBox udhcpd on wlan0, subnet MUST be 192.168.43.0/24 (carplayd classifies peers by it;
  the vendor 192.168.50.x makes airplayd classify the phone as wired); `hostapd -B` before the config file; hostapd
  2.11 rejects `noscan`; `CARPLAY_HOSTAPD_CONF` must point at the generated file (else 0x5703 describes an AP that
  does not exist); 5 GHz ch36 reaches AP-ENABLED.
- Process killing: `pkill -x carplay-wireless` never matches (comm is 15 chars); `pkill -f` kills the invoking shell;
  use a path-based kill that skips $$/$PPID.
- Gadget lesson (stock port): an accessory function next to ffs.adb dropped the box off the bus; AOA needs a
  single-function gadget; ocbmd must run before the switch and tolerate POLLHUP until CONFIGURED.
- Prior art, not proof for this board: the stock-firmware port (kernel 5.4.220, ADB, f_accessory, 2026-08) reached
  HELLO_ACK caps=0x3f, CH_MFI certificate over /dev/i2c-1, CH_CONSOLE, wireless CarPlay up to AirPlay pair-verify and
  OCBM SUBSCRIBE/PRESENT; the ocbmd-airplayd RTSP seam (127.0.0.1:9106) stayed unresolved, possibly a symptom of the
  hard resets (1.10). Its failsafes: CH_CONSOLE `printf 'sync; /sbin/reboot -f\n' | ocbm-host console <vid> <pid>`,
  unplug/replug; the stock `[watchdogd]` kept feeding after userspace closed the device.

## 4. Iteration history

Iterations 0-22 are the research images (2026-10-18 to 2026-10-28; iter19-22 on the 4-MTD map with a writable jffs2
root, built by the research-repo build); "baseline" is the current structure (2.1). Payload/spare and resident in B;
RAM = MemTotal / MemFree / MemAvailable kB at the rescue shell, radios off; USB = board->host / host->board Mbit/s.

| iter | build id | change | payload (spare) | resident | measured |
|---|---|---|---|---|---|
| 0 | `fio` | f-io v9.4.0 profile rebuilt | 3,166,470 | | booted this unit with NCM and the SDIO card |
| 1-7 | 3822fbe42e08, 40087b9c8a38, 9a218aee63b2, 0457d063717b, e03e575d4d7b, 14ddf2965221, 384048d0dfab | 1 8250 console with RX, our DT and map, NCM rescue; 2 spi1 via sun6i-dma; 3 DMA off, button fix, sun20i wdt map; 4 V821 wdt map + PRCM; 5 ACM removed, wdt disarmed policy, pstore, usb-renum, usb-mode; 6 NTB window 0008, DPB FIFO image; 7 DPB + 2000 us defaults | iter1 spare 71,687; iter6 38,451 | | iter1 init 0.985 s, RAM 59,652 / 55,008, crng 2.198 s; iter2 DMA IRQ storm; iter3 Wi-Fi up 12.1 s, BT reply, MFi 3.0; iter4 wdt works, USB 20.7-20.9 / 49.1-49.3; iter5 pstore survives wdt reset, usb-renum 2-4 s; cpubench v1 |
| 8 | 77d278b0fccf | cpubench v2 | 3,174,861 (36,403) | 4,934,556 | register sweep; unaligned 1.85x; Run /init 0.929, HOST MAC 2.812 |
| 9 | 615c6f9aee17 | size/RAM pass (EFI, KALLSYMS off, DCE, unaligned, perturb 10, 0009-0011) | 2,712,013 (499,251) | 4,146,492 | RAM 60,220 / 55,396 / 54,224; USB 44.4 / 77.8; 922.4 MHz |
| 10 | b042840c7596 | TRIM_UNUSED_KSYMS, pin table 135, AIC debugfs off, SKIP_FIO | 2,494,925 (716,339) | 3,698,532 | RAM 60,656 / 55,856-55,884; USB 43.5-43.8 / 67.2-78.5 |
| 11 | ae7a144651d7 | KALLSYMS back, tracefs + events, BASE_SMALL | 3,043,789 (167,475) | 5,033,612 | RAM 59,348 / 54,236-54,268; Run /init 0.673; USB 40.5-42.2 / 64.9-76.5 |
| 12 | 9a9d9d70a0b0 | ramoops uncached (0013), 7 trace classes out (0015), musb trim (0014) | 2,871,782 (339,482) | 4,419,640 | RAM 59,948 / 55,004; 132 events; pstore 0 runs of 0xFF; USB 42.8-43.2 / 68.1-81.2 |
| 13 | ab6406cfb8cc | AIC SDK 0509 + firmware; radios off (unbind), radio-* scripts, bt-attach, SID MACs, btmon/btmgmt/hostapd | 2,882,022 (329,242) | 4,423,908 | radio-up wifi 3.98 s; hostapd 2.4 + 5 GHz; FAIL cold radio-up bt (C21) |
| 14 | 8f753965f657 | sunxi-mmc module = power switch; radio state model; HCIDEVDOWN before close; /init stamps, 4-exec tool links | 2,882,022 (329,242) | 4,410,860 | Run /init 0.580, HOST MAC 1.486; cold radio-up bt 4.22 s; all PASS |
| 15 | (kernel = 14) | rootfs-only: boot-bench, meminfo-diff, fincore | = | = | tools step 0.17 s cold; C32, C33 |
| 16 | 9c8bafba718a | /init reorder; tools packed and hashed by build.sh | 2,884,070 (327,194) | 4,414,956 | rootfs 0.59, HOST MAC 0.72, crng 2.02; usb-mode ocbm round trip PASS |
| 17 | f9610eed743b | NCM 10.0.0.1/24, pool 10.0.0.100-199; `ncm_net` (C43); usb-perf ARP host | 2,884,070 (327,194) | 4,410,860 | host lease 10.0.0.100 unprompted; first TCP/23 6.27 s |
| 18 | 17fbd9a43e17 | btn-test 16-B records (C34) | 2,886,118 (325,146) | 4,410,860 | two presses decoded; radio fixture 143 / 0 |
| 19 | 9ada53bdbe6a | 4-MTD map, tail erased over FEL; jffs2 rw root; no block layer/squashfs/xz | 2,773,166 (438,098) | 4,238,928 | root read-only every boot (C67); jffs2 mount 0.14 s; MemFree +1.5 MB vs iter18 |
| 20 | 8484a5dfa71c | C67 two-argument remount; harness runs the rescue BusyBox config | 2,775,214 (436,050) | 4,238,928 | boot.img only; root rw; recovery R1/R2 and watchdog checks PASS |
| 21 | 8adb6d8d7557 | linux 7.2.10 -> 7.2.13 | 2,775,214 (436,050) | 4,248,792 | flashed as a pair 2026-10-28, all checks PASS |
| 22 | 92434bfcd4fc (V1), 89d3875ce6c5 (V2) | optional USB controller DMA | | | V1: NCM never came up, unit restored to iter21; V2 not flashed |
| baseline (2026-11-30, clean rebuild 2026-12-01) | 8ce7cf86e833, f8d638fe91ce | CCPA baseline structure (6-MTD map, squashfs rootfs + OCBM overlay, shared recovery), linux 7.2.15, musb 0016; the complete OCBM set | 3,162,430 (48,834) | | OCBM overlay MANIFEST 21/21; wireless CarPlay and wireless Android Auto (macOS host app); echo 25-27 Mbit/s unpaced |

Optional images (not run unless stated): iter12 usbpath-off 2f96eda926bb, pstore-cached 5a820d2b4408, notrace
2fbcaf21e588 (payload 2,728,422, own rootfs), boottrace 73c367de4819, dma e0fd21b32683 (Image 4,906,228, DTB 8,769),
legacy 4d6232d39e53; iter13 optional-fw0123 (run) and optional-tools (wpa_supplicant, wpa_cli); iter14
optional-boottrace 557da1b26503 (`trace_event=initcall:*`); not rebuilt since iter16 (old 10.10.10.x subnet).

## 5. Open work items

Kernel and board (ids shared with 2.11):

1. Cosmetic leftovers from the shared scripts (2.1): hostname `ccpa-baseline`, the rcS line printing the CCPA USB
   ids, recovery banner wording, Wi-Fi SSID prefix `ccpa-`.
2. D11 (CH_CONSOLE / CH_FILE, root over USB): revisit before any production release.
3. (closed 2026-11-30: musb OUT packet loss, C69, 2.8.7)
4. USB controller DMA V2 test, over NCM only (C2, C3).
5. C47 usb-perf ARP host detection on the device (with the next flash).
6. Slot and RAM levers (item 5; 48,834 B spare with the recovery initramfs): optional-notrace if symbols are wanted
   without profiling; DEBUG_FS only if the live checks stop needing it.
7. AIC8800 (item 9): no SDK newer than 0509; a newer drop means rebasing the 10 patches + f-io 0001/0003.
8. Owner decisions from the trims (item 13): keep BT_LE; keep DMA_SHARED_BUFFER (dropping patches the production
   endpoint path for 16.5 KB); `quiet loglevel=4` in the product image only; keep the f-io Wi-Fi power delays (0.3 s
   of every radio-up); AIC module content trim deferred until the rootfs says what it uses; keep pid_max 4096.
9. Skipped with reasons: U-Boot unmute (item 11, checksum risk); lz4 packing (item 12, 50-85 ms, unproven); bank-L
   pinctrl (item 15: `devmem 0x42000540` should show mux 3 at bits 19:16/23:20 if the layout matches); THS/GPADC
   (item 16, no maps or calibration, no thermal protection as in f-io); ISA extensions beyond rv32imafdc (item 17);
   zig builds of iw/hcitool/tcpdump until the vendor-GCC setup is scripted (item 18); CPU at 960 MHz (item 19).
10. `pstore.kmsg_bytes` (item 23) if a longer dmesg tail is wanted; upstream AICSemi btaic v5 / wifi-aic series (item
    28, check patchwork occasionally); optional-boottrace rebuild only if needed (item 45).
11. Open issues still listed in 2.11: C68, C14, C20, C31, C39-C42, C48, C49, C66.
12. Publication: the research history tracks GPL images; nothing is published without the corresponding source
    (NOTICE.md).

Product rootfs work items (research-era plan, superseded by the baseline 2026-11-30; kept as the record):

| # | Item | Scope |
|---|---|---|
| W1 | Product boot profile `PRODUCT=1` in build.sh: `quiet loglevel=4`, init-lite initramfs (BusyBox, init-lite, ledset, led.conf, version), no telnet/NCM/RX probe; own build id; spare check; D12, D16 | build.sh, initramfs |
| W2 | build.sh `rootfs` step: tier manifest, symlink table, empty dirs, `TIER=debug`, the 3.8 build checks; image `rootfs-product.img` | build.sh, userspace |
| W3 | One script tree: move sbin/etc from initramfs/ to the rootfs overlay, the dev initramfs copies from it; hash both into the build ids | W1, W2 |
| W4 | Product /init, /etc/inittab, rc, `c2air-supervise`; mounts, env, tmpfs cap, serial_number | rootfs |
| W5 | `usb-gadget` creating ocbm or ncm directly, `NCM_TELNET` gate in ncm.sh, per-mode VID/PID/strings/serial (D10), mode-aware usb-renum text | initramfs -> rootfs |
| W6 | `radio-set` + `flock` in radio-up/-down/-reset; health check without hcitool | rootfs |
| W7 | ocbmd FFS backend, liveness beat, env paths, `MGMT_ENTER_NCM` for this board (D14) | ocbmd |
| W8 | `c2air-conf` helper: atomic write on the root (temp file + rename + sync), allowed-file list (D7) | rootfs |
| W9 | AP seam: ship /etc/wifi/{hostapd,udhcpd-cp}.conf (192.168.43.0/24), drop the AP script's libnl-tiny gate and UDISK/`LD_LIBRARY_PATH` assumptions, decide who installs it | ocbm tools + rootfs |
| W10 | Retire the stock-port UDISK log writers; lifecycle lines to pmsg; bounded log sink | ocbm tools + rootfs |
| W11 | Firmware A/B on the unit: product set vs full set (fmacfwbt, u04, powerlimit) (D13) | unit |
| W12 | pstore check under `loglevel=4` (D8) | unit |
| W13 | BusyBox product config on the vendor GCC (drop telnetd/ftpd/httpd/tftpd/nc server/su/login), applet smoke on hardware (D15) | optional |
| W14 | QEMU scenarios of 3.8 + a `rootfs-qemu` variant | qemu-smoke |
| W15 | Flash/update recipe for the product pair (software FEL + xfel, readback) | docs |
| W16 | Run the 3.8 unit checks and record the results | unit |
