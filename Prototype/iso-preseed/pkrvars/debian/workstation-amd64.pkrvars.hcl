# © Broadcom. All Rights Reserved.
# The term "Broadcom" refers to Broadcom Inc. and/or its subsidiaries.
# SPDX-License-Identifier: MPL-2.0

boot_command = ["<wait><esc><wait>auto preseed/url=http://{{ .HTTPIP }}:{{ .HTTPPort }}/preseed.cfg netcfg/get_hostname={{ .Name }}<enter>"]
vm_name      = "debian-amd64"
iso_url      = "https://cdimage.debian.org/debian-cd/current/amd64/iso-cd/debian-13.3.0-amd64-netinst.iso"
iso_checksum = "file:https://cdimage.debian.org/debian-cd/current/amd64/iso-cd/SHA256SUMS"

vm_guest_os_language        = "en"
vm_guest_os_country         = "AT"
vm_guest_os_mirror_hostname = "http.at.debian.org"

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
