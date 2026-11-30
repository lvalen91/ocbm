# Carlink for macOS
Carlink - CPC200-CCPA App for macOS
Personal app used for CCPA testing. Fork and use as you want; it is updated only as the maintainer's needs change.

With a box running the full OCBM stack, the app supports wired and wireless CarPlay and Android Auto. AirPlay mirroring
is in the separate [AirPlayTestHost](AirPlayTestHost/README.md). Hardware requirements:
[support and requirements](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#projection-support-and-hardware-requirements).

- Build: open `carlink_macOS.xcodeproj` in Xcode (Swift).
- App design and behaviour: [docs/host/00_MACOS_HOST_APP.md](../../docs/host/00_MACOS_HOST_APP.md).

![Main window - CarPlay rendering](screenshots/mainUI-CP.png)
![Main window - Android Auto rendering](screenshots/mainUI-AA.png)
*(No Settings ▸ Adapter tab screenshot: it displays the unit's Bluetooth/Wi-Fi MACs and serial number. The Settings window's tabs are Vehicle, Adapter and Diagnostics.)*
