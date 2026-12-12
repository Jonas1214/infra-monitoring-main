# © Broadcom. All Rights Reserved.
# The term "Broadcom" refers to Broadcom Inc. and/or its subsidiaries.
# SPDX-License-Identifier: MPL-2.0

# boot_command = [
#     "e<down><down><down><end>",
#     " autoinstall ds=nocloud;",
#     "<F10>"
# ]
boot_command = [
    "<wait>c<wait>",
    "linux /casper/vmlinuz --- autoinstall ds=\"nocloud-net;seedfrom=http://{{.HTTPIP}}:{{.HTTPPort}}/\"",
    "<enter><wait>",
    "initrd /casper/initrd",
    "<enter><wait>",
    "boot<enter>"
]
vm_name      = "application-host"
iso_url      = "https://releases.ubuntu.com/24.04/ubuntu-24.04.3-live-server-amd64.iso"
iso_checksum = "file:https://releases.ubuntu.com/24.04/SHA256SUMS"

http_dir = "pkrvars/application-host/http"
data_directory = "data/application-host"

vm_guest_os_language        = "en"
vm_guest_os_country         = "AT"
vm_guest_os_mirror_hostname = "archive.at.ubuntu.com"

disk_size = 40960 
cpus = 2
memory = 4096

build_username = "packer"
build_password = "CHANGE_ME"
build_password_hash = "CHANGE_ME"  # SHA-512 crypt hash of build_password, e.g. mkpasswd -m sha-512

vmx_data = {
  # "serial0.present": "TRUE",
  # "serial0.fileType": "file",
  # "serial0.fileName": "C:\\Users\\PetRuc00\\Projects\\packer-playground\\packer-plugin-vmware\\example\\iso\\serial.log"

  # # Example: Forward host port 2222 to guest port 22
  # "nat.portForwarding0.protocol" = "tcp"
  # "nat.portForwarding0.hostPort" = "2222"
  # "nat.portForwarding0.guestPort" = "22"
  # # "nat.portForwarding0.guestIP" = "192.168.x.x" # Optional if DHCP
}
