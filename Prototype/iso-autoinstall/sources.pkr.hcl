# © Broadcom. All Rights Reserved.
# The term "Broadcom" refers to Broadcom Inc. and/or its subsidiaries.
# SPDX-License-Identifier: MPL-2.0

locals {
  data_directory = var.data_directory == null ? "data" : var.data_directory
  output_dir     = var.output_directory == null ? "builds/${var.vm_name}" : var.output_directory
}

source "vmware-iso" "ubuntu" {
  vm_name              = var.vm_name
  headless             = var.headless
  version              = var.version
  guest_os_type        = var.guest_os_type
  cpus                 = var.cpus
  memory               = var.memory
  network_adapter_type = var.network_adapter_type
  cdrom_adapter_type   = var.cdrom_adapter_type
  disk_adapter_type    = var.disk_adapter_type
  disk_size            = var.disk_size
  firmware             = var.firmware
  vmx_data             = var.vmx_data
  http_content = {
    "/user-data" = templatefile("${var.http_dir}/user-data.pkrtpl.hcl", {
      username = var.build_username
      password = var.build_password_hash
    })
    "/meta-data" = templatefile("${var.http_dir}/meta-data.pkrtpl.hcl", {
    })
  }
  iso_checksum     = var.iso_checksum
  iso_url          = var.iso_url
  boot_wait        = var.boot_wait
  boot_command     = var.boot_command
  ssh_username     = var.build_username
  ssh_password     = var.build_password
  ssh_timeout      = var.ssh_timeout
  output_directory = local.output_dir
  shutdown_command = "echo '${var.build_password}' | sudo -S -E shutdown -P now"
}
