# NixOS Secure Boot

Follow this guide to set up Secure Boot on a NixOS machine using the [Limine]
bootloader and [sbctl] Secure Boot key manager.


## How this works

With Secure Boot enabled, the UEFI firmware only executes EFI binaries signed
by a trusted key pair. We generate our own key pairs
(`/var/lib/sbctl/keys/{PK,KEK,db}`), clear all vendor-default keys, and enroll
only our public keys as the root of trust. Removing vendor keys shrinks the
attack surface, so the firmware only loads bootloaders we have explicitly
signed.

Whenever we run `nixos-rebuild switch`, NixOS adds a new generation to the
Limine config (`/boot/limine/limine.conf`) with BLAKE2b content hashes on the
kernel, initrd, and wallpaper, along with `editor_enabled: no` and
`hash_mismatch_panic: yes`:

```bash
$ sudo cat /boot/limine/limine.conf
timeout: 2
editor_enabled: no
hash_mismatch_panic: yes
graphics: yes
default_entry: 1
# ... cosmetic options
wallpaper: boot():/limine/wallpapers/store-jkw7mb6kyc4p226h1yw3pbv3rwwlk93v-sand_dunes_cropped.jpeg#c126d0a72dc97197c84847f99ef1c95c4e037a317dd647baf0700886c59b1e6a6e21e01989c15805f000c6d039660ac864f5faa0ae55c7d6f5eecc204a650788

# NixOS boot entries start here
/NixOS
comment: Generation 64, NixOS Axolotl 27.05pre1137158.f13cc2263db2 (Linux 7.3.8), built on 2026-12-12 15:24:40
protocol: linux
kernel_path: boot():/limine/kernels/krz5xw5370r32w4cd1v1hm3wrqg079j1-linux-7.3.8-bzImage#3fa1637b29c2ca70949509852e84522f9213492220ecdbd6c7b17bc7c590c7b3532517bc616f04b3cc083f4d946a82c8fd285694e9aaf310e42df80092335703
cmdline: init=/nix/store/hhak4zgnrb5pwysy8rv39shxx3y03yn6-nixos-system-phlipdesk-27.05pre1137158.f13cc2263db2/init root=fstab loglevel=4 lsm=landlock,yama,bpf
module_path: boot():/limine/kernels/r6mggiv5n353f17lwl5hckln0adpvjsc-initrd-linux-7.3.8-initrd#6a07becd92a23bd9da78bbc18f4873e2d1c687a3c3b4e4335e4b777d0f7b333ee71848e478c2a5765fc1ec5cde17d63c6cc0fdd3e16e040d022cb18f850d8fad
/+NixOS generations
//Generation 64
# ...
# NixOS boot entries end here
```

The switch script then embeds the BLAKE2b hash of `/boot/limine/limine.conf`
directly into the Limine EFI binary (`/boot/EFI/limine/BOOTX64.EFI`) with
`limine enroll-config /boot/EFI/limine/BOOTX64.EFI <config-hash>`, and signs
the updated binary with `sbctl sign /boot/EFI/limine/BOOTX64.EFI`.

On reboot, the full chain of trust is verified step by step:

1. UEFI firmware verifies the signature on `BOOTX64.EFI` against our enrolled
   keys.
2. Limine verifies `/boot/limine/limine.conf` against the BLAKE2b hash embedded
   in `BOOTX64.EFI`.
3. Limine verifies the kernel and initrd against the BLAKE2b hashes in
   `limine.conf` and panics on any mismatch.


## Back up initial state

Before we get started, let's back up the existing enrolled keys from the UEFI
firmware:

```bash
$ nix-shell -p sbctl

$ sbctl status
Installed:      ✗ sbctl is not installed
Setup Mode:     ✓ Disabled
Secure Boot:    ✗ Disabled
Vendor Keys:    microsoft builtin-db builtin-db builtin-db builtin-db builtin-KEK builtin-KEK builtin-PK

$ sbctl list-enrolled-keys
PK:
  ASUSTeK MotherBoard PK Certificate
KEK:
  ASUSTeK MotherBoard KEK Certificate
  Microsoft Corporation Third Party Marketplace Root
  Canonical Ltd. Master Certificate Authority
  Microsoft RSA Devices Root CA 2021
DB:
  ASUSTeK MotherBoard SW Key Certificate
  ASUSTeK Notebook SW Key Certificate
  Microsoft Corporation Third Party Marketplace Root
  Microsoft Root Certificate Authority 2010
  Canonical Ltd. Master Certificate Authority
  Microsoft RSA Devices Root CA 2021
  Microsoft RSA Devices Root CA 2021

# `--disable-landlock` was needed as a workaround at the time and may no longer
# be required.
$ sbctl export-enrolled-keys --disable-landlock --format=esl --dir ~/bak/sbctl-enrolled-keys
```


## Create and enroll keys

Reboot into the system BIOS menu. Under `Boot/Secure Boot/Key Management`,
select "Clear Secure Boot keys" to remove all enrolled public keys and put the
firmware into Setup Mode so `sbctl` can enroll our own keys.

After booting back into NixOS, enter `nix-shell -p sbctl` if `sbctl` is not yet
installed, then create and enroll the keys:

```bash
# Setup Mode should now be enabled
$ sbctl status
Installed:      ✗ sbctl is not installed
Setup Mode:     ✗ Enabled
Secure Boot:    ✗ Disabled
Vendor Keys:    none

# Generate our new Secure Boot owner keys
$ sudo sbctl create-keys
Created Owner UUID a25cef84-1bfa-4793-be37-e72e23e4df27
Secure boot keys created!

$ ls -T /var/lib/sbctl
/var/lib/sbctl
├── GUID
└── keys
    ├── db
    │   ├── db.key
    │   └── db.pem
    ├── KEK
    │   ├── KEK.key
    │   └── KEK.pem
    └── PK
        ├── PK.key
        └── PK.pem

# Our TPM2 has no event log, so check for PCI Option ROMs that might require
# trusting the Microsoft CA:
$ fd ^rom$ /sys/devices --exec bash -c 'echo "{}: $(lspci -s "$(basename "$(dirname {})")")"'
/sys/devices/pci0000:00/0000:00:01.0/0000:01:00.0/rom: 01:00.0 VGA compatible controller: NVIDIA Corporation GP102 [GeForce GTX 1080 Ti] (rev a1)

# Enroll our new keys. On phlipdesk, the GTX 1080 Ti Option ROM works without
# the Microsoft CA, so we enroll without `--microsoft`. On other hardware with
# signed Option ROMs, pass `--microsoft` or `--tpm-eventlog`.
$ sudo sbctl enroll-keys --yes-this-might-brick-my-machine
[sudo: authenticate] Password:
Enrolling keys to EFI variables... ✓
Enrolled keys to the EFI variables!
```


## Enable Secure Boot

Enable Limine with Secure Boot and install `sbctl` in our NixOS config:

```nix
{ pkgs, ... }:
{
  boot.loader = {
    limine = {
      enable = true;
      enableNg = true;
      efiSupport = true;
      secureBoot.enable = true;
    };
    efi.canTouchEfiVariables = true;
  };

  environment.systemPackages = [ pkgs.sbctl ];
}
```

```bash
# Switch to the new config. Enrollment and signing happen automatically.
$ nixos-rebuild switch
# ...
Config file BLAKE2B successfully enrolled.
signing limine...
✓ Signed /boot/efi/limine/BOOTX64.EFI
# ...

# Verify that Limine is signed. Limine checks kernels against `limine.conf`
# hashes, so unsigned kernels here are expected. Any leftover `systemd-boot` or
# fallback `BOOTX64.EFI` binaries are unused.
$ sudo sbctl verify
Verifying file database and EFI images in /boot...
✗ /boot/EFI/BOOT/BOOTX64.EFI is not signed
✓ /boot/EFI/limine/BOOTX64.EFI is signed
✗ /boot/EFI/systemd/systemd-bootx64.efi is not signed
✗ /boot/limine/kernels/3p11vvfafdf3zs40wxwfs7zmj6liccg4-linux-6.17.9-bzImage is not signed
✗ /boot/limine/kernels/4yl7akp43x29szfc6lvlwd0ybfg2qkc7-linux-6.18.2-bzImage is not signed
# ...
```

Reboot into the BIOS menu and enable Secure Boot:

- Change `Boot/Secure Boot/OS Type` from "Other" to "Windows UEFI".
- Disable `Boot/CSM (Compatibility Support Module)`.
- Set a BIOS password so an attacker cannot disable Secure Boot.

Once back in NixOS, confirm Secure Boot is active:

```bash
$ sudo sbctl status
Installed:      ✓ sbctl is installed
Owner GUID:     a25cef84-1bfa-4793-be37-e72e23e4df27
Setup Mode:     ✓ Disabled
Secure Boot:    ✓ Enabled
Vendor Keys:    none
```

[Limine]: https://codeberg.org/Limine/Limine
[sbctl]: https://github.com/Foxboron/sbctl
