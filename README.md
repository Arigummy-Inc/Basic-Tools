# Basic-Tools
Basic tools for bibas and bobas.

## Installation

Ubuntu/Debian, x86_64 or ARM64. Run as a regular user with sudo access and curl installed.

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Arigummy-Inc/Basic-Tools/main/install.sh)"
```

The installer installs APT dependencies (including `f3`, `pv`, filesystem and partition tools), configures probe-rs USB access, and downloads the tools to `~/Tools`. It does not modify PATH or shell startup files. Log out and back in after installation to activate the `plugdev` group.

```text
~/Tools/
├── stm-looder.sh
├── rpi-tool.sh
├── orange-tool.sh
├── Bin/
│   └── probe-rs
└── Firmware/
```

`Bin/` contains executable tools; `Firmware/` is for user-provided MCU firmware and SBC disk images. Existing files in `Bin/` are not moved automatically; move your firmware and images to `Firmware/` manually.

## Usage

```bash
cd ~/Tools
./stm-looder.sh --help
./rpi-tool.sh --help
./orange-tool.sh --help
```

Use `--list` to identify removable disks before flashing. SD-card flashing, memory checks and STM32 readout-protection changes can destroy existing data. Verify the target carefully and back up important data first.

Re-running the installer updates the installed tools.
