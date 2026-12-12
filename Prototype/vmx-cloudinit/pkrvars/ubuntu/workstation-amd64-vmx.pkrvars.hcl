# © Broadcom. All Rights Reserved.
# The term "Broadcom" refers to Broadcom Inc. and/or its subsidiaries.
# SPDX-License-Identifier: MPL-2.0

# VMware Workstation Pro - Clone from VMX

source_path = "../iso-autoinstall/builds/ubuntu-amd64/ubuntu-amd64.vmx"
vm_name     = "ubuntu-amd64-cloudinit"

# boot_command = [
#     "e<wait>",
#     "ds=\"nocloud-net;seedfrom=http://{{.HTTPIP}}:{{.HTTPPort}}/\"",
#     "<enter><wait>"
# ]

http_dir = "pkrvars/ubuntu/http"

ssh_username = "packer"
ssh_password = "CHANGE_ME"

vmx_data = {
  displayName = "ubuntu-amd64-cloudinit"
}
